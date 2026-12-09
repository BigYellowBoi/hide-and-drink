-- Fix something: hidden cards' drinks stay hidden, and the host can remove a player.
--
-- 1. Fix something no longer reveals a hidden card (bug 1 of the audit).
--
-- Cancel a drink / Done without a photo on a drink the seekers can't see (a hiders-only
-- drink_due: the cast cost of a card only the hiders know about) put the card's name in
-- the public `override` summary and a public `drink_resolved`. Such a fix is now private:
-- a hider (or hider host) does it, a seeker host can only ask; the public summary says
-- only that a hiders' drink was sorted out, the label goes in the hiders' override_detail,
-- and drink_resolved goes to the hiders.
--
-- 2. New kind remove_player (host, public, also between rounds): the lobby's remove_player
-- for a game already under way, e.g. the old record of someone who lost their session and
-- rejoined. Refuses the host (cannot_remove_host) and, during a round, the last player on a
-- team (last_on_team). Public player_removed as in the lobby; undo restores the row.
--
-- _host_override_core is the host_override of 20261213090000_host_overrides.sql (renamed
-- in 20261215090000_undo_both_teams.sql and not redefined since), with only the
-- cancel_drink/waive_proof branch changed.

create or replace function public._override_is_private(p_game_id uuid, p_kind text, p_params jsonb)
returns boolean
language sql
stable
set search_path = ''
as $$
  select case
    when p_kind in ('set_bar', 'give_card', 'remove_card', 'draw_cards', 'reshuffle') then true
    when p_kind = 'move_player' then p_params ->> 'team' = 'hiders'
    when p_kind in ('cancel_drink', 'waive_proof') then exists (
      select 1 from public.events e
       where e.game_id = p_game_id and e.type in ('drink_due', 'proof_due')
         and e.payload ->> 'proof_id' = p_params ->> 'proof_id' and e.visibility = 'hiders')
    when p_kind = 'undo' then coalesce((select o.private from public.game_overrides o
                                         where o.game_id = p_game_id and o.id::text = p_params ->> 'override_id'), false)
    else false
  end;
$$;

create or replace function public._host_override_core(
  p_game_id uuid,
  p_kind text,
  p_params jsonb,
  p_reason text,
  p_client_action_id uuid,
  p_last_seen_seq bigint,
  p_request_id uuid default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := public._require_user();
  v_prev jsonb := public._previous_result(p_client_action_id, v_uid);
  v_game public.games;
  v_me public.players;
  v_is_host boolean;
  v_is_hider boolean;
  v_req public.override_requests;
  v_kind text;
  v_params jsonb;
  v_reason text;
  v_private boolean;
  v_oid uuid := gen_random_uuid();
  v_summary text;
  v_detail text;
  v_seq bigint;
  -- per-kind
  v_q public.questions;
  v_qt public.question_types;
  v_option jsonb;
  v_e public.card_effects;
  v_d public.drink_proofs;
  v_v public.curse_vetoes;
  v_p public.players;
  v_gc public.game_cards;
  v_inst uuid;
  v_id uuid;
  v_text text;
  v_team text;
  v_cost text;
  v_n integer;
  v_pick integer;
  v_was_pending boolean;
  v_late boolean;
  v_reward jsonb;
  v_mult numeric := 1;
  v_draw integer;
  v_qparams jsonb;
  v_bar public.hider_bars;
  v_vid text;
  v_vname text;
  v_vgeom extensions.geometry;
  v_venue public.game_venues;
  v_target public.game_overrides;
  v_bans jsonb;
begin
  if v_prev is not null then
    return v_prev;
  end if;

  v_game := public._lock_game(p_game_id);
  select * into v_me from public.players where game_id = p_game_id and user_id = v_uid;
  if not found then
    raise exception 'not_a_player' using errcode = 'P0001';
  end if;
  v_is_host := v_game.host_id = v_uid;
  v_is_hider := v_me.team = 'hiders';

  if p_request_id is not null then
    select * into v_req from public.override_requests where id = p_request_id and game_id = p_game_id for update;
    if not found or v_req.resolved_at is not null then
      raise exception 'request_not_open' using errcode = 'P0001';
    end if;
    if p_kind = 'decline' then
      if not (v_is_hider or v_req.requested_by = v_uid) then
        raise exception 'hiders_only' using errcode = 'P0001';
      end if;
      perform public._require_fresh(p_game_id, v_uid, p_last_seen_seq);
      update public.override_requests set resolved_at = now(), resolution = 'declined' where id = v_req.id;
      v_seq := public._append_event(p_game_id, 'override_declined', jsonb_build_object(
        'request_id', v_req.id, 'kind', v_req.kind, 'by', v_uid));
      return public._record_result(p_client_action_id, v_uid, p_game_id,
        jsonb_build_object('game_id', p_game_id, 'seq', v_seq));
    end if;
    if not v_is_hider then
      raise exception 'hiders_only' using errcode = 'P0001';
    end if;
    v_kind := v_req.kind;
    v_params := coalesce(p_params, v_req.params);
    v_reason := v_req.reason;
  else
    v_kind := p_kind;
    v_params := coalesce(p_params, '{}'::jsonb);
    v_reason := btrim(coalesce(p_reason, ''));
    if char_length(v_reason) not between 1 and 120 then
      raise exception 'invalid_reason' using errcode = 'P0001';
    end if;
  end if;

  if v_kind is null or v_kind not in (
    'cancel_penalty', 'add_penalty', 'cancel_drink', 'waive_proof', 'timer', 'freeze',
    'set_answer', 'void_answer', 'reopen_question', 'ask_question', 'lift_ban', 'set_blocking',
    'clear_effect', 'reinstate_effect', 'cancel_veto', 'set_hand_limit', 'cancel_move',
    'move_player', 'remove_player', 'set_host', 'set_bar', 'give_card', 'remove_card', 'draw_cards', 'reshuffle', 'undo'
  ) then
    raise exception 'unknown_override' using errcode = 'P0001';
  end if;
  if jsonb_typeof(v_params) <> 'object' then
    raise exception 'invalid_override' using errcode = 'P0001';
  end if;
  if v_game.status = 'ended' then
    raise exception 'game_ended' using errcode = 'P0001';
  end if;
  if v_game.status not in ('hiding', 'seeking') and v_kind not in ('set_host', 'remove_player') then
    raise exception 'round_not_running' using errcode = 'P0001';
  end if;
  perform public._require_fresh(p_game_id, v_uid, p_last_seen_seq);

  v_private := public._override_is_private(p_game_id, v_kind, v_params);
  if p_request_id is null then
    if v_private and not v_is_hider then
      if not v_is_host then
        raise exception 'host_only' using errcode = 'P0001';
      end if;
      -- A seeker host never handles hider-only data: a hider does it (or says no).
      insert into public.override_requests (game_id, round, kind, params, reason, requested_by)
      values (p_game_id, v_game.round, v_kind,
              case when v_kind in ('move_player', 'undo') then v_params else '{}'::jsonb end,
              v_reason, v_uid)
      returning * into v_req;
      v_seq := public._append_event(p_game_id, 'override_requested', jsonb_build_object(
        'request_id', v_req.id, 'kind', v_kind, 'reason', v_reason, 'by', v_uid, 'params', v_req.params));
      return public._record_result(p_client_action_id, v_uid, p_game_id,
        jsonb_build_object('game_id', p_game_id, 'seq', v_seq, 'request_id', v_req.id, 'pending', true));
    elsif not v_private and not v_is_host then
      raise exception 'host_only' using errcode = 'P0001';
    end if;
  end if;

  insert into public.game_overrides (id, game_id, round, kind, params, reason, private, by_user, request_id)
  values (v_oid, p_game_id, v_game.round, v_kind, v_params, v_reason, v_private, v_uid, p_request_id);
  perform set_config('hd.override_id', v_oid::text, true);

  case v_kind
    -- ------------------------------------------------------------- penalties and drinks
    when 'cancel_penalty' then
      select * into v_q from public.questions
       where id = public._param_uuid(v_params, 'question_id') and game_id = p_game_id for update;
      if not found then
        raise exception 'question_not_found' using errcode = 'P0001';
      end if;
      if v_q.penalised_at is null or v_q.penalty_cancelled then
        raise exception 'no_penalty' using errcode = 'P0001';
      end if;
      update public.questions set penalty_cancelled = true where id = v_q.id;
      update public.drink_proofs set resolution = 'cancelled', proved_at = now(), proved_by = v_uid
       where question_id = v_q.id and proved_at is null
      returning * into v_d;
      perform public._append_event(p_game_id, 'penalty_cancelled', jsonb_build_object(
        'round', v_q.round, 'question_id', v_q.id, 'proof_id', v_d.id));
      if v_d.id is not null then
        perform public._append_event(p_game_id, 'drink_resolved', jsonb_build_object(
          'round', v_d.round, 'proof_id', v_d.id, 'team', v_d.team, 'resolution', 'cancelled'));
      end if;
      v_summary := format('Cancelled the missed-deadline shot (%s question)', v_q.type);

    when 'add_penalty' then
      v_team := v_params ->> 'team';
      v_cost := coalesce(v_params ->> 'cost', 'shot');
      v_text := coalesce(nullif(btrim(v_params ->> 'label'), ''), 'Penalty');
      if v_team not in ('hiders', 'seekers') or v_cost not in ('drink', 'shot') or char_length(v_text) > 80 then
        raise exception 'invalid_override' using errcode = 'P0001', detail = 'team, cost, label';
      end if;
      v_id := public._drink_due(v_game, v_team::public.team, v_cost, v_text);
      perform public._append_event(p_game_id, 'penalty_added', jsonb_build_object(
        'round', v_game.round, 'team', v_team, 'cost', v_cost, 'label', v_text, 'proof_id', v_id));
      v_summary := format('Added a %s for the %s: %s', v_cost, v_team, v_text);

    when 'cancel_drink', 'waive_proof' then
      select * into v_d from public.drink_proofs
       where id = public._param_uuid(v_params, 'proof_id') and game_id = p_game_id for update;
      if not found then
        raise exception 'proof_not_found' using errcode = 'P0001';
      end if;
      if v_d.proved_at is not null then
        raise exception 'proof_not_pending' using errcode = 'P0001';
      end if;
      update public.drink_proofs
         set resolution = case v_kind when 'cancel_drink' then 'cancelled' else 'waived' end,
             proved_at = now(), proved_by = v_uid
       where id = v_d.id;
      -- As private as the drink itself: a hidden card's cast cost stays with the hiders.
      perform public._append_event(p_game_id, 'drink_resolved', jsonb_build_object(
        'round', v_d.round, 'proof_id', v_d.id, 'team', v_d.team,
        'resolution', case v_kind when 'cancel_drink' then 'cancelled' else 'waived' end),
        (case when v_private then 'hiders' else 'all' end)::public.event_visibility);
      v_summary := case v_kind when 'cancel_drink' then 'Cancelled: ' else 'Marked done without a photo: ' end
        || v_d.label;
      if v_private then
        v_detail := v_summary;
        v_summary := case v_kind when 'cancel_drink' then 'Cancelled a hiders'' drink'
                     else 'Marked a hiders'' drink done without a photo' end;
      end if;

    -- ------------------------------------------------------------- timers and freeze
    when 'timer' then
      v_summary := public._override_timer(v_game, v_params);
      v_summary := upper(left(v_summary, 1)) || substr(v_summary, 2);
    when 'freeze' then
      if v_params ? 'frozen' and jsonb_typeof(v_params -> 'frozen') not in ('boolean', 'null') then
        raise exception 'invalid_override' using errcode = 'P0001', detail = 'frozen';
      end if;
      update public.games
         set freeze_forced = (v_params ->> 'frozen')::boolean, freeze_forced_round = round
       where id = p_game_id
      returning * into v_game;
      perform public._update_freeze(v_game);
      perform public._append_event(p_game_id, 'freeze_forced', jsonb_build_object(
        'round', v_game.round, 'forced', v_params -> 'frozen'));
      v_summary := case (v_params ->> 'frozen')::boolean
        when true then 'Forced the hider''s freeze alert on'
        when false then 'Forced the hider''s freeze alert off'
        else 'Freeze alert back to automatic' end;

    -- ------------------------------------------------------------- questions
    when 'set_answer' then
      select * into v_q from public.questions
       where id = public._param_uuid(v_params, 'question_id') and game_id = p_game_id for update;
      if not found then
        raise exception 'question_not_found' using errcode = 'P0001';
      end if;
      v_text := btrim(coalesce(v_params ->> 'answer', ''));
      if char_length(v_text) not between 1 and 500 then
        raise exception 'invalid_answer' using errcode = 'P0001';
      end if;
      v_was_pending := v_q.answered_at is null;
      v_late := case when v_was_pending then now() > v_q.deadline_at else coalesce(v_q.late, false) end;
      update public.questions
         set answer = v_text, closed_by = null, late = v_late,
             answered_by = coalesce(answered_by, v_uid), answered_at = coalesce(answered_at, now())
       where id = v_q.id
      returning * into v_q;
      if v_was_pending and coalesce(v_params ->> 'draw', 'true') <> 'false' and v_q.round = v_game.round then
        select e.payload -> 'reward' into v_reward from public.events e
         where e.game_id = p_game_id and e.type = 'question_asked' and e.payload ->> 'question_id' = v_q.id::text
         order by e.seq desc limit 1;
        select coalesce(exp(sum(ln(reward_multiplier))), 1) into v_mult from public.card_modifiers
         where game_id = p_game_id and round = v_game.round and used_at is null;
        update public.card_modifiers set used_question_id = v_q.id, used_at = now()
         where game_id = p_game_id and round = v_game.round and used_at is null;
        if jsonb_typeof(v_reward -> 'draw') = 'number' then
          v_draw := round((v_reward ->> 'draw')::numeric * v_mult)::integer;
          v_pick := round(coalesce((v_reward ->> 'pick')::numeric, 1) * v_mult)::integer;
        end if;
      end if;
      perform public._append_event(p_game_id, 'question_answered', jsonb_build_object(
        'question_id', v_q.id, 'type', v_q.type, 'answer', v_text, 'answered_by', v_q.answered_by,
        'answered_at', v_q.answered_at, 'late', v_late, 'by_override', true)
        || case when v_mult <> 1 then jsonb_build_object('reward_multiplier', round(v_mult, 3),
                  'reward', jsonb_build_object('draw', v_draw, 'pick', v_pick)) else '{}'::jsonb end);
      if v_draw is not null then
        perform public._draw_reward(v_game, v_q.id, v_draw, v_pick);
      end if;
      v_summary := format('%s the %s answer by hand: %s',
        case when v_was_pending then 'Entered' else 'Changed' end, v_q.type, left(v_text, 60));

    when 'void_answer' then
      select * into v_q from public.questions
       where id = public._param_uuid(v_params, 'question_id') and game_id = p_game_id for update;
      if not found then
        raise exception 'question_not_found' using errcode = 'P0001';
      end if;
      if v_q.closed_by = 'void' then
        raise exception 'already_void' using errcode = 'P0001';
      end if;
      update public.questions
         set answer = null, closed_by = 'void', answered_at = coalesce(answered_at, now()),
             late = coalesce(late, false)
       where id = v_q.id;
      perform public._append_event(p_game_id, 'question_voided', jsonb_build_object(
        'round', v_q.round, 'question_id', v_q.id));
      v_summary := format('Voided the %s question (no answer, no shading)', v_q.type);

    when 'reopen_question' then
      select * into v_q from public.questions
       where id = public._param_uuid(v_params, 'question_id') and game_id = p_game_id for update;
      if not found then
        raise exception 'question_not_found' using errcode = 'P0001';
      end if;
      if exists (select 1 from public.questions where game_id = p_game_id and answered_at is null) then
        raise exception 'question_pending' using errcode = 'P0001';
      end if;
      select * into v_qt from public.question_types where city = v_game.city and type = v_q.type;
      v_n := coalesce(nullif(floor(public._cfg_num(v_params, '{deadline_s}', 0)), 0)::integer,
                      public._answer_deadline_s(v_game.config, v_q.type, coalesce(v_qt.extra, '{}'::jsonb)));
      if v_n not between 1 and 86400 then
        raise exception 'invalid_override' using errcode = 'P0001', detail = 'deadline_s';
      end if;
      update public.questions
         set answer = null, answered_by = null, answered_at = null, late = null, closed_by = null,
             penalised_at = null, penalty_cancelled = false, deadline_at = now() + make_interval(secs => v_n)
       where id = v_q.id
      returning * into v_q;
      perform public._append_event(p_game_id, 'question_reopened', jsonb_build_object(
        'round', v_q.round, 'question_id', v_q.id, 'deadline_at', v_q.deadline_at, 'deadline_s', v_n));
      v_summary := format('Reopened the %s question (%s min to answer)', v_q.type, round(v_n / 60.0, 1));

    when 'ask_question' then
      if exists (select 1 from public.questions where game_id = p_game_id and answered_at is null) then
        raise exception 'question_pending' using errcode = 'P0001';
      end if;
      select * into v_qt from public.question_types where city = v_game.city and type = v_params ->> 'type';
      if not found then
        raise exception 'question_type_not_found' using errcode = 'P0001';
      end if;
      select o into v_option from jsonb_array_elements(v_qt.options) o where o ->> 'id' = v_params ->> 'option_id';
      if v_option is null then
        raise exception 'option_not_found' using errcode = 'P0001';
      end if;
      -- Skips blocks, bans, the hiding period and a pending move. If the app can't work out
      -- the question's map data, it goes out without it (answered and shaded by hand).
      begin
        v_qparams := public._question_params(v_game, v_qt.type, v_option, v_qt.extra,
          coalesce(v_params -> 'params', '{}'::jsonb));
      exception when sqlstate 'P0001' then
        v_qparams := jsonb_strip_nulls(jsonb_build_object(
          'label', v_option ->> 'label', 'distance_m', v_option -> 'distance_m', 'manual', true));
      end;
      perform public._insert_question(v_game, v_qt, v_option ->> 'id', v_qparams, v_uid,
        jsonb_build_object('by_override', true));
      v_summary := format('Asked a %s question (%s), skipping the app''s checks', v_qt.type,
        coalesce(v_option ->> 'label', v_option ->> 'id'));

    when 'lift_ban' then
      delete from public.question_bans
       where game_id = p_game_id and round = v_game.round
         and type = v_params ->> 'type' and option_id = v_params ->> 'option_id';
      if not found then
        raise exception 'ban_not_found' using errcode = 'P0001';
      end if;
      perform public._append_event(p_game_id, 'ban_lifted', jsonb_build_object(
        'round', v_game.round, 'type', v_params ->> 'type', 'option_id', v_params ->> 'option_id'));
      v_summary := format('Lifted the ban on %s %s', v_params ->> 'type', v_params ->> 'option_id');

    -- ------------------------------------------------------------- cards and effects
    when 'set_blocking' then
      v_e := public._lock_effect(v_game, public._param_uuid(v_params, 'effect_id'));
      if jsonb_typeof(v_params -> 'blocks') <> 'boolean' then
        raise exception 'invalid_override' using errcode = 'P0001', detail = 'blocks';
      end if;
      update public.card_effects set blocks_questions = (v_params ->> 'blocks')::boolean where id = v_e.id;
      perform public._append_event(p_game_id, 'effect_changed', jsonb_build_object(
        'round', v_game.round, 'effect_id', v_e.id, 'blocks_questions', (v_params ->> 'blocks')::boolean));
      v_summary := format('%s: %s', (select name from public.game_cards where game_id = p_game_id
                                       and round = v_game.round and card_id = v_e.card_id),
        case when (v_params ->> 'blocks')::boolean then 'blocks questions again' else 'no longer blocks questions' end);

    when 'clear_effect' then
      v_e := public._lock_effect(v_game, public._param_uuid(v_params, 'effect_id'));
      if v_e.status in ('cleared', 'vetoed') then
        raise exception 'effect_not_active' using errcode = 'P0001';
      end if;
      update public.card_effects set status = 'cleared', cleared_at = now() where id = v_e.id;
      for v_d in
        update public.drink_proofs set resolution = 'waived', proved_at = now(), proved_by = v_uid
         where effect_id = v_e.id and proved_at is null
        returning *
      loop
        perform public._append_event(p_game_id, 'drink_resolved', jsonb_build_object(
          'round', v_d.round, 'proof_id', v_d.id, 'team', v_d.team, 'resolution', 'waived'));
      end loop;
      perform public._append_event(p_game_id, 'effect_cleared', jsonb_build_object(
        'round', v_game.round, 'effect_id', v_e.id, 'by_override', true));
      v_summary := format('Cleared %s', (select name from public.game_cards where game_id = p_game_id
                                           and round = v_game.round and card_id = v_e.card_id));

    when 'reinstate_effect' then
      v_e := public._lock_effect(v_game, public._param_uuid(v_params, 'effect_id'));
      if v_e.status = 'active' and (v_e.behaviour <> 'timed' or v_e.ends_at > now()) then
        raise exception 'effect_active' using errcode = 'P0001';
      end if;
      select * into v_gc from public.game_cards where game_id = p_game_id and round = v_game.round and card_id = v_e.card_id;
      if v_e.behaviour = 'timed' then
        v_n := coalesce(nullif(floor(public._cfg_num(v_params, '{seconds}', 0)), 0),
                        public._cfg_num(v_gc.params, '{duration_s}', 600))::integer;
        if v_n not between 1 and 86400 then
          raise exception 'invalid_override' using errcode = 'P0001', detail = 'seconds';
        end if;
      end if;
      update public.card_effects
         set status = 'active', cleared_at = null, clear_requested_by = null,
             ends_at = case when behaviour = 'timed' then now() + make_interval(secs => v_n) end,
             followup_ends_at = null
       where id = v_e.id
      returning * into v_e;
      perform public._append_event(p_game_id, 'effect_reinstated', jsonb_build_object(
        'round', v_game.round, 'effect_id', v_e.id, 'ends_at', public._iso(v_e.ends_at), 'duration_s', v_n));
      v_summary := format('Put %s back in force', v_gc.name);

    when 'cancel_veto' then
      select * into v_v from public.curse_vetoes
       where instance_id = public._param_uuid(v_params, 'instance_id') and game_id = p_game_id
         and round = v_game.round for update;
      if not found then
        raise exception 'veto_not_found' using errcode = 'P0001';
      end if;
      delete from public.curse_vetoes where id = v_v.id;
      delete from public.timer_pauses where game_id = p_game_id and timer = 'veto_lock' and target_id = v_v.instance_id::text;
      update public.card_effects set status = 'active', cleared_at = null
       where instance_id = v_v.instance_id and status = 'vetoed'
      returning * into v_e;
      -- Bans the curse placed come back (from its card_played event).
      select e.payload -> 'bans' into v_bans from public.events e
       where e.game_id = p_game_id and e.type = 'card_played' and e.payload ->> 'instance_id' = v_v.instance_id::text
       order by e.seq desc limit 1;
      insert into public.question_bans (game_id, round, type, option_id, instance_id)
      select p_game_id, v_game.round, b ->> 'type', b ->> 'option_id', v_v.instance_id
        from jsonb_array_elements(coalesce(v_bans, '[]'::jsonb)) b
      on conflict do nothing;
      select g.* into v_gc from public.game_cards g join public.card_instances i on i.card_id = g.card_id
       and i.game_id = g.game_id and i.round = g.round where i.id = v_v.instance_id;
      update public.drink_proofs set resolution = 'cancelled', proved_at = now(), proved_by = v_uid
       where game_id = p_game_id and team = 'seekers' and proved_at is null
         and created_at = v_v.vetoed_at and label = 'Veto: ' || v_gc.name
      returning * into v_d;
      perform public._append_event(p_game_id, 'veto_cancelled', jsonb_build_object(
        'round', v_game.round, 'instance_id', v_v.instance_id, 'effect_id', v_e.id,
        'bans', coalesce(v_bans, '[]'::jsonb)));
      if v_d.id is not null then
        perform public._append_event(p_game_id, 'drink_resolved', jsonb_build_object(
          'round', v_d.round, 'proof_id', v_d.id, 'team', v_d.team, 'resolution', 'cancelled'));
      end if;
      v_summary := format('Cancelled the veto of %s (lock and veto drink cancelled)', v_gc.name);

    when 'set_hand_limit' then
      v_n := floor(public._cfg_num(v_params, '{limit}', 0))::integer;
      if v_n not between 1 and 30 then
        raise exception 'invalid_override' using errcode = 'P0001', detail = 'limit';
      end if;
      update public.games set config = jsonb_set(config, '{hand_limit}', to_jsonb(v_n)) where id = p_game_id;
      perform public._append_event(p_game_id, 'hand_limit_changed', jsonb_build_object(
        'round', v_game.round, 'hand_limit', v_n));
      v_summary := format('Hand limit set to %s', v_n);

    when 'cancel_move' then
      update public.hider_bars set move_pending = false
       where game_id = p_game_id and round = v_game.round and move_pending;
      if not found then
        raise exception 'not_moving' using errcode = 'P0001';
      end if;
      perform public._append_event(p_game_id, 'move_cancelled', jsonb_build_object('round', v_game.round));
      v_summary := 'Cancelled the hider''s move: they stay at their bar and questions can be asked';

    -- ------------------------------------------------------------- players
    when 'move_player' then
      select * into v_p from public.players
       where game_id = p_game_id and user_id = public._param_uuid(v_params, 'user_id') for update;
      if not found then
        raise exception 'player_not_found' using errcode = 'P0001';
      end if;
      if v_params ->> 'team' not in ('hiders', 'seekers') then
        raise exception 'invalid_override' using errcode = 'P0001', detail = 'team';
      end if;
      if v_p.team::text = v_params ->> 'team' then
        raise exception 'same_team' using errcode = 'P0001';
      end if;
      update public.players set team = (v_params ->> 'team')::public.team
       where game_id = p_game_id and user_id = v_p.user_id;
      if v_params ->> 'team' = 'hiders' then
        delete from public.seeker_positions where game_id = p_game_id and user_id = v_p.user_id;
      end if;
      perform public._append_event(p_game_id, 'team_changed', jsonb_build_object(
        'user_id', v_p.user_id, 'team', v_params ->> 'team', 'by', v_uid));
      perform public._update_freeze(v_game);
      v_summary := format('Moved %s to the %s', v_p.name, v_params ->> 'team');

    when 'remove_player' then
      -- A stale record (lost session, then rejoined on a new phone) or someone who went
      -- home. Their rounds keep their name in the scores; deleting the row revokes their
      -- access at once (RLS and the Realtime topics go through is_player). Undo puts it back.
      select * into v_p from public.players
       where game_id = p_game_id and user_id = public._param_uuid(v_params, 'user_id') for update;
      if not found then
        raise exception 'player_not_found' using errcode = 'P0001';
      end if;
      if v_p.user_id = v_game.host_id then
        raise exception 'cannot_remove_host' using errcode = 'P0001';
      end if;
      if v_game.status in ('hiding', 'seeking') and v_p.team is not null and not exists (
        select 1 from public.players o
         where o.game_id = p_game_id and o.team = v_p.team and o.user_id <> v_p.user_id) then
        raise exception 'last_on_team' using errcode = 'P0001';
      end if;
      delete from public.players where game_id = p_game_id and user_id = v_p.user_id;
      delete from public.seeker_positions where game_id = p_game_id and user_id = v_p.user_id;
      perform public._append_event(p_game_id, 'player_removed', jsonb_build_object(
        'user_id', v_p.user_id, 'name', v_p.name, 'by', v_uid));
      if v_game.status in ('hiding', 'seeking') then
        perform public._update_freeze(v_game);
      end if;
      v_summary := format('Removed %s from the game', v_p.name);

    when 'set_host' then
      select * into v_p from public.players
       where game_id = p_game_id and user_id = public._param_uuid(v_params, 'user_id');
      if not found then
        raise exception 'player_not_found' using errcode = 'P0001';
      end if;
      if v_p.user_id = v_game.host_id then
        raise exception 'already_host' using errcode = 'P0001';
      end if;
      update public.games set host_id = v_p.user_id where id = p_game_id;
      update public.players set is_host = (user_id = v_p.user_id) where game_id = p_game_id;
      perform public._append_event(p_game_id, 'host_changed', jsonb_build_object('user_id', v_p.user_id, 'by', v_uid));
      v_summary := format('%s is now the host', v_p.name);

    -- ------------------------------------------------------------- hider-only
    when 'set_bar' then
      if v_params ? 'venue_id' then
        select b.feature_id, b.name, b.geom into v_vid, v_vname, v_vgeom
          from public._valid_bars(v_game) b where b.feature_id = v_params ->> 'venue_id';
        if v_vid is null then
          -- Any venue the app knows, even one it refuses (hidden, outside the area, unlisted).
          select f.feature_id, f.name, f.geom into v_vid, v_vname, v_vgeom from public.map_features f
           where f.city = v_game.city and f.layer = 'venues' and f.feature_id = v_params ->> 'venue_id';
        end if;
        if v_vid is null then
          select g.feature_id, g.name, g.geom into v_vid, v_vname, v_vgeom from public.game_venues g
           where g.game_id = p_game_id and g.feature_id = v_params ->> 'venue_id';
        end if;
        if v_vid is null then
          raise exception 'venue_not_found' using errcode = 'P0001';
        end if;
      else
        v_vname := btrim(coalesce(v_params ->> 'name', ''));
        if char_length(v_vname) not between 1 and 60
           or jsonb_typeof(v_params -> 'lng') <> 'number' or jsonb_typeof(v_params -> 'lat') <> 'number'
           or (v_params ->> 'lng')::float8 not between -180 and 180
           or (v_params ->> 'lat')::float8 not between -90 and 90 then
          raise exception 'invalid_override' using errcode = 'P0001', detail = 'venue_id or name, lng, lat';
        end if;
        -- A bar the app doesn't list: added for this round only, hider-only until it ends.
        insert into public.game_venues (game_id, feature_id, name, geom, round, added_by)
        values (p_game_id, 'custom:' || gen_random_uuid()::text, v_vname,
                extensions.st_setsrid(extensions.st_makepoint((v_params ->> 'lng')::float8, (v_params ->> 'lat')::float8), 4326),
                v_game.round, v_uid)
        returning * into v_venue;
        perform public._append_event(p_game_id, 'venue_added', jsonb_build_object('venue', public._venue_json(v_venue)), 'hiders');
        v_vid := v_venue.feature_id;
        v_vgeom := v_venue.geom;
      end if;

      select * into v_bar from public.hider_bars where game_id = p_game_id and round = v_game.round for update;
      if found then
        update public.hider_bars
           set venue_id = v_vid, venue_name = v_vname, geom = v_vgeom, chosen_by = v_uid, chosen_at = now(),
               move_pending = false
         where game_id = p_game_id and round = v_game.round;
      else
        insert into public.hider_bars (game_id, round, venue_id, venue_name, geom, chosen_by)
        values (p_game_id, v_game.round, v_vid, v_vname, v_vgeom, v_uid);
      end if;
      perform public._append_event(p_game_id, 'bar_chosen', jsonb_build_object(
        'round', v_game.round, 'venue_id', v_vid, 'name', v_vname,
        'lng', round(extensions.st_x(v_vgeom)::numeric, 6), 'lat', round(extensions.st_y(v_vgeom)::numeric, 6),
        'radius_m', public._cfg_num(v_game.config, '{hiding_zone,bar_radius_m}', 100),
        'late', false, 'moved', coalesce(v_bar.move_pending, false), 'by_override', true), 'hiders');
      if v_bar.move_pending then
        perform public._append_event(p_game_id, 'hider_moved', jsonb_build_object('round', v_game.round, 'at', now()));
      end if;
      perform public._update_freeze(v_game);
      v_summary := 'Changed the hider''s bar';
      v_detail := format('Bar set to %s', v_vname);

    when 'give_card' then
      select * into v_gc from public.game_cards
       where game_id = p_game_id and round = v_game.round and card_id = v_params ->> 'card_id';
      if not found then
        -- Not in this round's deck: snapshot it from the library (0 copies in the deck).
        insert into public.game_cards (game_id, round, card_id, name, category_id, category_name, category_colour,
                                       behaviour, body, params, cast_cost, can_veto, copies, sort)
        select p_game_id, v_game.round, c.id, c.name, c.category_id, cat.name, cat.colour, c.behaviour, c.body,
               c.params, c.cast_cost, c.can_veto, 0,
               coalesce((select max(sort) + 1 from public.game_cards where game_id = p_game_id and round = v_game.round), 1)
          from public.cards c join public.categories cat on cat.id = c.category_id
         where c.id = v_params ->> 'card_id'
        returning * into v_gc;
        if v_gc.card_id is null then
          raise exception 'card_not_found' using errcode = 'P0001';
        end if;
      end if;
      insert into public.card_instances (game_id, round, card_id, pile_pos, location)
      values (p_game_id, v_game.round, v_gc.card_id,
              coalesce((select max(pile_pos) + 1 from public.card_instances where game_id = p_game_id and round = v_game.round), 1),
              'hand')
      returning id into v_inst;
      perform public._append_event(p_game_id, 'card_given', jsonb_build_object(
        'round', v_game.round, 'instance_id', v_inst, 'card', public._card_json(v_gc)), 'hiders');
      v_summary := 'Changed the hider''s hand';
      v_detail := format('Gave the hider %s', v_gc.name);

    when 'remove_card' then
      update public.card_instances set location = 'discarded'
       where id = public._param_uuid(v_params, 'instance_id') and game_id = p_game_id
         and round = v_game.round and location = 'hand'
      returning id into v_inst;
      if v_inst is null then
        raise exception 'card_not_in_hand' using errcode = 'P0001';
      end if;
      perform public._append_event(p_game_id, 'card_removed', jsonb_build_object(
        'round', v_game.round, 'instance_id', v_inst), 'hiders');
      v_summary := 'Changed the hider''s hand';
      v_detail := format('Removed %s from the hand', (select g.name from public.card_instances i
        join public.game_cards g on g.game_id = i.game_id and g.round = i.round and g.card_id = i.card_id where i.id = v_inst));

    when 'draw_cards' then
      v_n := floor(public._cfg_num(v_params, '{count}', 1))::integer;
      v_pick := floor(public._cfg_num(v_params, '{pick}', v_n))::integer;
      if v_n not between 1 and 10 or v_pick not between 1 and v_n then
        raise exception 'invalid_override' using errcode = 'P0001', detail = 'count, pick';
      end if;
      if public._draw_reward(v_game, null, v_n, v_pick) is null then
        raise exception 'deck_empty' using errcode = 'P0001';
      end if;
      v_summary := 'The hider drew cards';
      v_detail := format('Drew %s, keep %s', v_n, v_pick);

    when 'reshuffle' then
      with r as (
        select id, row_number() over (order by random()) as n from public.card_instances
         where game_id = p_game_id and round = v_game.round and location in ('pile', 'discarded')
      )
      update public.card_instances i
         set location = 'pile', draw_id = null,
             pile_pos = (select max(pile_pos) from public.card_instances
                          where game_id = p_game_id and round = v_game.round) + r.n
        from r where i.id = r.id;
      select count(*) into v_n from public.card_instances
       where game_id = p_game_id and round = v_game.round and location = 'pile';
      perform public._append_event(p_game_id, 'deck_reshuffled', jsonb_build_object(
        'round', v_game.round, 'pile_left', v_n), 'hiders');
      v_summary := 'Reshuffled the discards into the draw pile';
      v_detail := format('Draw pile now %s cards', v_n);

    -- ------------------------------------------------------------- undo
    when 'undo' then
      select * into v_target from public.game_overrides
       where id = public._param_uuid(v_params, 'override_id') and game_id = p_game_id for update;
      if not found then
        raise exception 'override_not_found' using errcode = 'P0001';
      end if;
      if v_target.undone_by is not null then
        raise exception 'already_undone' using errcode = 'P0001';
      end if;
      perform public._undo_override(v_target.id);
      update public.game_overrides set undone_by = v_oid where id = v_target.id;
      if v_target.kind = 'undo' then
        -- Undoing an undo puts the original back.
        update public.game_overrides set undone_by = null
         where id = public._param_uuid(v_target.params, 'override_id');
      end if;
      perform public._append_event(p_game_id, 'override_undone', jsonb_build_object('target_id', v_target.id));
      v_summary := 'Undid: ' || coalesce(v_target.summary, v_target.kind);
  end case;

  perform set_config('hd.override_id', '', true);
  -- The round may have moved on (an ended countdown starts seeking, a deadline turns overdue).
  perform public._settle_timers(p_game_id);

  update public.game_overrides set summary = v_summary where id = v_oid;
  if p_request_id is not null then
    update public.override_requests set resolved_at = now(), resolution = 'approved', override_id = v_oid
     where id = p_request_id;
  end if;

  v_seq := public._append_event(p_game_id, 'override', jsonb_build_object(
    'override_id', v_oid,
    'kind', v_kind,
    'reason', v_reason,
    'by', v_uid,
    'summary', v_summary,
    'private', v_private,
    'request_id', p_request_id,
    'target_id', case when v_kind = 'undo' then v_params ->> 'override_id' end,
    -- Public, non-private details only (ids the timeline links to).
    'params', case when v_private then '{}'::jsonb else v_params end));
  if v_detail is not null then
    v_seq := public._append_event(p_game_id, 'override_detail', jsonb_build_object(
      'override_id', v_oid, 'summary', v_detail), 'hiders');
  end if;

  return public._record_result(p_client_action_id, v_uid, p_game_id,
    jsonb_build_object('game_id', p_game_id, 'seq', v_seq, 'override_id', v_oid));
end;
$$;

revoke execute on function public._override_is_private(uuid, text, jsonb) from public, anon, authenticated;
revoke execute on function public._host_override_core(uuid, text, jsonb, text, uuid, bigint, uuid)
  from public, anon, authenticated;

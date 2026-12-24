-- Bug fixing run. Each function below is its latest definition with only these changes:
--
-- _host_override_core
--   * add_penalty, move_player, set_blocking, set_bar refuse missing params (a missing team
--     passed `not in` as null: move_player then put the player on no team at all).
--   * set_answer says whether it dealt the reward (`drew`), so phones know if waiting
--     modifiers were spent. An edit spends none.
--   * reopen_question: this round's questions only; drops the old answer's manual shading and
--     a leftover pause of its deadline (the reopened countdown could not be changed).
--   * reinstate_effect: drops leftover pauses the same way.
--   * cancel_veto: a curse vetoed while it waited for the seekers' answer goes back to
--     waiting, instead of running for ever.
--   * give_card works for a library card that isn't in the deck (its copy count broke a check).
--   * move_player refuses to take the last hider off the hiders (`last_on_team`).
-- _undo_override, _override_undo_request (new helper _undo_clashes)
--   * undo also refuses when something else has touched the same rows since, even if they read
--     the same again (hand limit 6 -> 3 -> 8 -> 3), and fixes from an earlier round. The server
--     went back but the phones kept the later change, so the two disagreed.
--   * an undo that clashes with something added since says undo_conflict, not a database error.
-- _override_undo_vote
--   * undoing the undo of an undo marks the first fix as undone again, all the way down.
--   * tells phones the pile count (`pile_counted`, hiders only) and the hand limit as they now are.
-- play_card
--   * a repeated send gets the same `seq` back as the first, with its follow-up events counted.
-- _override_timer
--   * hiding `end` after seeking began is refused (it restarted the hide clock from now), and
--     taking away more hiding time than is left starts seeking now, not in the past.
--   * no timer changes on a curse still waiting for the seekers' answer.
-- ask_question
--   * a timed curse stops blocking questions when its time is up.
-- veto_curse
--   * a veto lock (or extra lock per veto) set to 0 means 0, not the 10 min default.
-- New: requests still open when a round stops (undo votes, a seeker host's asks) close with
-- it, like questions and drinks. They stayed on screen, with the teams swapped.

-- Like _cfg_num, but 0 is a value of its own.
create function public._cfg_num0(p_config jsonb, p_path text[], p_default numeric)
returns numeric
language sql
immutable
set search_path = ''
as $$
  select case when jsonb_typeof(p_config #> p_path) = 'number' and (p_config #>> p_path)::numeric >= 0
              then (p_config #>> p_path)::numeric else p_default end;
$$;
revoke execute on function public._cfg_num0(jsonb, text[], numeric) from public, anon, authenticated;

alter table public.override_requests drop constraint override_requests_resolution_check;
alter table public.override_requests add constraint override_requests_resolution_check
  check (resolution in ('approved', 'declined', 'round_over'));

create function public._close_round_requests()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_ids jsonb;
begin
  with r as (
    update public.override_requests set resolved_at = now(), resolution = 'round_over'
     where game_id = old.id and resolved_at is null
    returning id, created_at
  )
  select jsonb_agg(r.id order by r.created_at) into v_ids from r;
  if v_ids is not null then
    perform public._append_event(old.id, 'requests_closed',
      jsonb_build_object('round', old.round, 'request_ids', v_ids, 'reason', 'round_over'), 'all', null);
  end if;
  return null;
end;
$$;
revoke execute on function public._close_round_requests() from public, anon, authenticated;

create trigger games_close_round_requests
after update of status, round on public.games
for each row
when (old.status in ('hiding', 'seeking')
      and (new.status not in ('hiding', 'seeking') or new.round is distinct from old.round))
execute function public._close_round_requests();

-- Whether undoing an override would go wrong: it belongs to an earlier round (a score change
-- aside), or something since has changed the same values or acted on the same rows. Phones undo
-- by leaving the override's events out, which only matches the server if nothing built on them.
create function public._undo_clashes(p_override_id uuid)
returns boolean
language sql
stable
set search_path = ''
as $$
  with recursive o as (
    select go.*, g.round as now_round,
           (select max(e.seq) from public.events e
             where e.game_id = go.game_id and e.payload ->> 'override_id' = go.id::text) as last_seq
      from public.game_overrides go join public.games g on g.id = go.game_id
     where go.id = p_override_id
  ),
  -- What it is about in the end: an undo, or the undo of an undo, is about the fix it started from.
  chain as (
    select id, kind, params from public.game_overrides where id = p_override_id
    union all
    select t.id, t.kind, t.params from chain h join public.game_overrides t
      on h.kind = 'undo' and t.id::text = h.params ->> 'override_id'
  )
  select exists (select 1 from o where o.round is distinct from o.now_round and o.kind <> 'adjust_score')
      -- A later fix, still in force, changed the same value. (An undo and what it undid cancel out.)
      or exists (
        select 1 from o
          join public.override_changes c on c.override_id = o.id and c.op = 'update'
          join public.override_changes l on l.tbl = c.tbl and l.pk = c.pk and l.id > c.id and l.override_id <> c.override_id
          join public.game_overrides lo on lo.id = l.override_id and lo.undone_by is null and lo.kind <> 'undo'
         where l.op <> 'update' or exists (
           select 1 from jsonb_object_keys(c.after) k
            where c.before -> k is distinct from c.after -> k and l.before -> k is distinct from l.after -> k))
      -- A later fix of the same kind that changed nothing (hand limit 8 when it was 8 already).
      or exists (
        select 1 from o join public.game_overrides lo on lo.game_id = o.game_id
           and lo.id <> o.id and lo.undone_by is null and lo.kind <> 'undo'
           and lo.kind = (select h.kind from chain h where h.kind <> 'undo' limit 1)
         where not exists (select 1 from public.override_changes l where l.override_id = lo.id)
           and exists (select 1 from public.events e
                        where e.game_id = o.game_id and e.seq > o.last_seq and e.payload ->> 'override_id' = lo.id::text))
      -- A later move in the game was about one of these rows (a question, a curse, a card).
      or exists (
        select 1 from o
          join public.override_changes c on c.override_id = o.id and c.pk ? 'id' and c.tbl <> 'games'
          join public.events e on e.game_id = o.game_id and e.seq > o.last_seq
           and not e.payload ? 'override_id' and e.type not like 'override%'
           and strpos(e.payload::text, c.pk ->> 'id') > 0);
$$;
revoke execute on function public._undo_clashes(uuid) from public, anon, authenticated;


CREATE OR REPLACE FUNCTION public._override_is_private(p_game_id uuid, p_kind text, p_params jsonb)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select case
    when p_kind in ('set_bar', 'give_card', 'remove_card', 'draw_cards', 'reshuffle') then true
    when p_kind = 'move_player' then coalesce(p_params ->> 'team', '') = 'hiders'
    when p_kind in ('cancel_drink', 'waive_proof') then exists (
      select 1 from public.events e
       where e.game_id = p_game_id and e.type in ('drink_due', 'proof_due')
         and e.payload ->> 'proof_id' = p_params ->> 'proof_id' and e.visibility = 'hiders')
    when p_kind = 'undo' then coalesce((select o.private from public.game_overrides o
                                         where o.game_id = p_game_id and o.id::text = p_params ->> 'override_id'), false)
    else false
  end;
$function$;

CREATE OR REPLACE FUNCTION public._host_override_core(p_game_id uuid, p_kind text, p_params jsonb, p_reason text, p_client_action_id uuid, p_last_seen_seq bigint, p_request_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
  v_drew boolean;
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
      if coalesce(v_team, '') not in ('hiders', 'seekers') or v_cost not in ('drink', 'shot') or char_length(v_text) > 80 then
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
      v_drew := v_was_pending and coalesce(v_params ->> 'draw', 'true') <> 'false' and v_q.round = v_game.round;
      v_late := case when v_was_pending then now() > v_q.deadline_at else coalesce(v_q.late, false) end;
      update public.questions
         set answer = v_text, closed_by = null, late = v_late,
             answered_by = coalesce(answered_by, v_uid), answered_at = coalesce(answered_at, now())
       where id = v_q.id
      returning * into v_q;
      if v_drew then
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
        'answered_at', v_q.answered_at, 'late', v_late, 'by_override', true,
        -- false: an edit (or draw off), so waiting modifiers weren't spent.
        'drew', v_drew)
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
       where id = public._param_uuid(v_params, 'question_id') and game_id = p_game_id and round = v_game.round for update;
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
             penalised_at = null, penalty_cancelled = false, manual_shading = null, deadline_at = now() + make_interval(secs => v_n)
       where id = v_q.id
      returning * into v_q;
      -- A deadline paused before it was answered must not hold the new one.
      delete from public.timer_pauses where game_id = p_game_id and timer = 'answer' and target_id = v_q.id::text;
      perform public._append_event(p_game_id, 'question_reopened', jsonb_build_object(
        'round', v_q.round, 'question_id', v_q.id, 'deadline_at', v_q.deadline_at, 'deadline_s', v_n));
      v_summary := format('Reopened the %s question (%s min to answer)', v_q.type, trim_scale(round(v_n / 60.0, 1)));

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
      if jsonb_typeof(v_params -> 'blocks') is distinct from 'boolean' then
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
      -- A timer paused before it was cleared must not hold the new one.
      delete from public.timer_pauses
       where game_id = p_game_id and timer in ('effect', 'followup') and target_id = v_e.id::text;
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
      -- A curse still waiting for the seekers' answer (seeker_confirm) goes back to waiting.
      update public.card_effects ce
         set cleared_at = null,
             status = case when coalesce((select g.params ->> 'seeker_confirm' from public.game_cards g
                                           where g.game_id = ce.game_id and g.round = ce.round and g.card_id = ce.card_id), '') not in ('', 'false')
                            and not exists (select 1 from public.events e
                                             where e.game_id = ce.game_id and e.type in ('curse_checked', 'effect_reinstated')
                                               and e.payload ->> 'effect_id' = ce.id::text)
                           then 'awaiting_seekers' else 'active' end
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
        'effect_status', v_e.status, 'bans', coalesce(v_bans, '[]'::jsonb)));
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
      if coalesce(v_params ->> 'team', '') not in ('hiders', 'seekers') then
        raise exception 'invalid_override' using errcode = 'P0001', detail = 'team';
      end if;
      if v_p.team::text = v_params ->> 'team' then
        raise exception 'same_team' using errcode = 'P0001';
      end if;
      -- With no hider left nobody could answer, or agree to anyone joining the hiders.
      if v_p.team = 'hiders' and not exists (
        select 1 from public.players o
         where o.game_id = p_game_id and o.team = 'hiders' and o.user_id <> v_p.user_id) then
        raise exception 'last_on_team' using errcode = 'P0001';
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
           or jsonb_typeof(v_params -> 'lng') is distinct from 'number'
           or jsonb_typeof(v_params -> 'lat') is distinct from 'number'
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
               c.params, c.cast_cost, c.can_veto, 1,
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
      v_detail := format('Draw pile now %s card%s', v_n, case when v_n = 1 then '' else 's' end);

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
$function$;

CREATE OR REPLACE FUNCTION public._undo_override(p_override_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare
  c public.override_changes;
  v_keys text;
  v_where text;
  v_cur jsonb;
  v_cols text;
  k text;
begin
  if public._undo_clashes(p_override_id) then
    raise exception 'undo_conflict' using errcode = 'P0001';
  end if;
  for c in select * from public.override_changes where override_id = p_override_id order by id desc loop
    select string_agg(format('%I', key), ', ') into v_keys from jsonb_object_keys(c.pk) key;
    v_where := format('(%s) = (select %s from jsonb_populate_record(null::public.%I, $1))', v_keys, v_keys, c.tbl);
    execute format('select to_jsonb(t) from public.%I t where %s', c.tbl, v_where) into v_cur using c.pk;
    if c.tbl = 'games' then
      v_cur := v_cur - 'last_seq' - 'updated_at';
    end if;

    if c.op = 'insert' then
      if v_cur is null or v_cur <> c.after then
        raise exception 'undo_conflict' using errcode = 'P0001', detail = c.tbl;
      end if;
      execute format('delete from public.%I where %s', c.tbl, v_where) using c.pk;
    elsif c.op = 'delete' then
      if v_cur is not null then
        raise exception 'undo_conflict' using errcode = 'P0001', detail = c.tbl;
      end if;
      execute format('insert into public.%I select * from jsonb_populate_record(null::public.%I, $1)', c.tbl, c.tbl)
        using c.before;
    else
      v_cols := null;
      for k in select key from jsonb_object_keys(c.after) key loop
        if c.before -> k is distinct from c.after -> k then
          if v_cur is null or v_cur -> k is distinct from c.after -> k then
            raise exception 'undo_conflict' using errcode = 'P0001', detail = c.tbl || '.' || k;
          end if;
          v_cols := concat_ws(', ', v_cols, format('%I', k));
        end if;
      end loop;
      if v_cols is not null then
        execute format('update public.%I set (%s) = (select %s from jsonb_populate_record(null::public.%I, $2)) where %s',
          c.tbl, v_cols, v_cols, c.tbl, v_where) using c.pk, c.before;
      end if;
    end if;
  end loop;
exception when unique_violation or foreign_key_violation or check_violation then
  -- Something added since took the place of what would come back.
  raise exception 'undo_conflict' using errcode = 'P0001';
end;
$function$;

CREATE OR REPLACE FUNCTION public._override_undo_request(p_game_id uuid, p_params jsonb, p_reason text, p_client_action_id uuid, p_last_seen_seq bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare
  v_uid uuid := public._require_user();
  v_prev jsonb := public._previous_result(p_client_action_id, v_uid);
  v_game public.games;
  v_me public.players;
  v_reason text := btrim(coalesce(p_reason, ''));
  v_target public.game_overrides;
  v_req public.override_requests;
  v_seq bigint;
begin
  if v_prev is not null then
    return v_prev;
  end if;

  v_game := public._lock_game(p_game_id);
  select * into v_me from public.players where game_id = p_game_id and user_id = v_uid;
  if not found or v_me.team is null then
    raise exception 'not_a_player' using errcode = 'P0001';
  end if;
  if v_game.status = 'ended' then
    raise exception 'game_ended' using errcode = 'P0001';
  end if;
  if v_game.status not in ('hiding', 'seeking') then
    raise exception 'round_not_running' using errcode = 'P0001';
  end if;
  if char_length(v_reason) not between 1 and 120 then
    raise exception 'invalid_reason' using errcode = 'P0001';
  end if;
  perform public._require_fresh(p_game_id, v_uid, p_last_seen_seq);

  select * into v_target from public.game_overrides
   where id = public._param_uuid(coalesce(p_params, '{}'::jsonb), 'override_id') and game_id = p_game_id;
  if not found then
    raise exception 'override_not_found' using errcode = 'P0001';
  end if;
  if v_target.undone_by is not null then
    raise exception 'already_undone' using errcode = 'P0001';
  end if;
  -- Say so now, not after the other team has agreed.
  if public._undo_clashes(v_target.id) then
    raise exception 'undo_conflict' using errcode = 'P0001';
  end if;
  if exists (select 1 from public.override_requests
              where game_id = p_game_id and kind = 'undo' and resolved_at is null
                and params ->> 'override_id' = v_target.id::text) then
    raise exception 'undo_already_requested' using errcode = 'P0001';
  end if;

  insert into public.override_requests (game_id, round, kind, params, reason, requested_by, confirmed_hiders, confirmed_seekers)
  values (p_game_id, v_game.round, 'undo', jsonb_build_object('override_id', v_target.id), v_reason, v_uid,
          case when v_me.team = 'hiders' then v_uid end, case when v_me.team = 'seekers' then v_uid end)
  returning * into v_req;

  v_seq := public._append_event(p_game_id, 'override_requested', jsonb_build_object(
    'request_id', v_req.id, 'kind', 'undo', 'reason', v_reason, 'by', v_uid, 'team', v_me.team,
    'params', v_req.params, 'summary', 'Undo: ' || coalesce(v_target.summary, v_target.kind)));

  return public._record_result(p_client_action_id, v_uid, p_game_id,
    jsonb_build_object('game_id', p_game_id, 'seq', v_seq, 'request_id', v_req.id, 'pending', true));
end;
$function$;

CREATE OR REPLACE FUNCTION public._override_undo_vote(p_game_id uuid, p_request_id uuid, p_kind text, p_client_action_id uuid, p_last_seen_seq bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare
  v_uid uuid := public._require_user();
  v_prev jsonb := public._previous_result(p_client_action_id, v_uid);
  v_game public.games;
  v_me public.players;
  v_req public.override_requests;
  v_target public.game_overrides;
  v_oid uuid := gen_random_uuid();
  v_back public.game_overrides;
  v_under public.game_overrides;
  v_depth integer := 0;
  v_summary text;
  v_seq bigint;
begin
  if v_prev is not null then
    return v_prev;
  end if;

  v_game := public._lock_game(p_game_id);
  select * into v_me from public.players where game_id = p_game_id and user_id = v_uid;
  if not found or v_me.team is null then
    raise exception 'not_a_player' using errcode = 'P0001';
  end if;
  select * into v_req from public.override_requests
   where id = p_request_id and game_id = p_game_id and kind = 'undo' for update;
  if not found or v_req.resolved_at is not null then
    raise exception 'request_not_open' using errcode = 'P0001';
  end if;
  if p_kind not in ('confirm', 'decline') then
    raise exception 'invalid_override' using errcode = 'P0001', detail = 'confirm or decline';
  end if;
  if v_game.status not in ('hiding', 'seeking') then
    raise exception 'round_not_running' using errcode = 'P0001';
  end if;
  perform public._require_fresh(p_game_id, v_uid, p_last_seen_seq);

  if p_kind = 'decline' then
    update public.override_requests set resolved_at = now(), resolution = 'declined' where id = v_req.id;
    v_seq := public._append_event(p_game_id, 'override_declined', jsonb_build_object(
      'request_id', v_req.id, 'kind', 'undo', 'by', v_uid, 'team', v_me.team));
    return public._record_result(p_client_action_id, v_uid, p_game_id,
      jsonb_build_object('game_id', p_game_id, 'seq', v_seq));
  end if;

  if (v_me.team = 'hiders' and v_req.confirmed_hiders is not null)
     or (v_me.team = 'seekers' and v_req.confirmed_seekers is not null) then
    raise exception 'already_confirmed' using errcode = 'P0001';
  end if;
  update public.override_requests
     set confirmed_hiders = case when v_me.team = 'hiders' then v_uid else confirmed_hiders end,
         confirmed_seekers = case when v_me.team = 'seekers' then v_uid else confirmed_seekers end
   where id = v_req.id
  returning * into v_req;
  v_seq := public._append_event(p_game_id, 'override_confirmed', jsonb_build_object(
    'request_id', v_req.id, 'by', v_uid, 'team', v_me.team));

  if v_req.confirmed_hiders is null or v_req.confirmed_seekers is null then
    return public._record_result(p_client_action_id, v_uid, p_game_id,
      jsonb_build_object('game_id', p_game_id, 'seq', v_seq, 'pending', true));
  end if;

  -- Both teams agree: undo.
  select * into v_target from public.game_overrides
   where id = (v_req.params ->> 'override_id')::uuid and game_id = p_game_id for update;
  if not found then
    raise exception 'override_not_found' using errcode = 'P0001';
  end if;
  if v_target.undone_by is not null then
    raise exception 'already_undone' using errcode = 'P0001';
  end if;

  insert into public.game_overrides (id, game_id, round, kind, params, reason, private, by_user, request_id)
  values (v_oid, p_game_id, v_game.round, 'undo', v_req.params, v_req.reason, v_target.private, v_req.requested_by, v_req.id);
  perform set_config('hd.override_id', v_oid::text, true);
  perform public._undo_override(v_target.id);
  update public.game_overrides set undone_by = v_oid where id = v_target.id;
  -- Down the chain: undoing an undo brings its fix back; if that was an undo too, it counts
  -- again, so the fix under it is undone again, and so on.
  v_back := v_target;
  while v_back.kind = 'undo' loop
    select * into v_under from public.game_overrides where id = public._param_uuid(v_back.params, 'override_id');
    exit when not found;
    update public.game_overrides set undone_by = case when v_depth % 2 = 1 then v_back.id end where id = v_under.id;
    v_depth := v_depth + 1;
    v_back := v_under;
  end loop;
  perform public._append_event(p_game_id, 'override_undone', jsonb_build_object('target_id', v_target.id));
  -- Say what the limit is now: phones drop events, which goes wrong when a fix in between
  -- set the limit it already had.
  if v_back.kind = 'set_hand_limit' then
    perform public._append_event(p_game_id, 'hand_limit_changed', jsonb_build_object(
      'hand_limit', (select config -> 'hand_limit' from public.games where id = p_game_id)));
  end if;
  -- The phones' pile count comes from draws, some of which this may have dropped.
  if exists (select 1 from public.override_changes where override_id = v_target.id and tbl = 'card_instances') then
    perform public._append_event(p_game_id, 'pile_counted', jsonb_build_object(
      'round', v_game.round,
      'pile_left', (select count(*) from public.card_instances
                     where game_id = p_game_id and round = v_game.round and location = 'pile')), 'hiders');
  end if;
  perform set_config('hd.override_id', '', true);
  perform public._settle_timers(p_game_id);

  v_summary := 'Undid: ' || coalesce(v_target.summary, v_target.kind);
  update public.game_overrides set summary = v_summary where id = v_oid;
  update public.override_requests set resolved_at = now(), resolution = 'approved', override_id = v_oid where id = v_req.id;

  v_seq := public._append_event(p_game_id, 'override', jsonb_build_object(
    'override_id', v_oid,
    'kind', 'undo',
    'reason', v_req.reason,
    'by', v_req.requested_by,
    'summary', v_summary,
    'private', v_target.private,
    'request_id', v_req.id,
    'target_id', v_target.id,
    'confirmed_by', jsonb_build_object('hiders', v_req.confirmed_hiders, 'seekers', v_req.confirmed_seekers),
    'params', jsonb_build_object('override_id', v_target.id)));

  return public._record_result(p_client_action_id, v_uid, p_game_id,
    jsonb_build_object('game_id', p_game_id, 'seq', v_seq, 'override_id', v_oid));
end;
$function$;

CREATE OR REPLACE FUNCTION public.play_card(p_game_id uuid, p_instance_id uuid, p_client_action_id uuid, p_last_seen_seq bigint, p_choice jsonb DEFAULT NULL::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_uid uuid := public._require_user();
  v_media jsonb := case when jsonb_typeof(p_choice -> 'media') = 'object' then p_choice -> 'media' end;
  v_result jsonb;
  v_game public.games;
  v_proof uuid;
  v_card public.game_cards;
  v_fresh boolean;
  v_move boolean := false;
  v_duration integer;
  v_radius numeric;
  v_bar public.hider_bars;
  v_ids jsonb;
  v_effect uuid;
  v_qt public.question_types;
  v_option jsonb;
  v_bonus uuid[];
  v_minutes numeric;
  v_per numeric;
  v_amount integer;
  v_unit text;
  v_mult numeric;
  v_pending public.questions;
  v_mine public.question_mines;
begin
  v_fresh := public._previous_result(p_client_action_id, v_uid) is null;
  if v_fresh then
    select g.* into v_card from public.card_instances i
      join public.game_cards g on g.game_id = i.game_id and g.round = i.round and g.card_id = i.card_id
     where i.id = p_instance_id and i.game_id = p_game_id and i.location = 'hand';
    -- A Move with a period: checks the core doesn't make. Retries go straight to the core,
    -- which returns the first result.
    v_move := found and v_card.behaviour = 'powerup' and v_card.params ->> 'action' = 'move'
              and public._cfg_num(v_card.params, '{duration_s}', 0) >= 1;
    if v_move then
      v_game := public._lock_game(p_game_id);
      perform public._require_team(p_game_id, v_uid, 'hiders');
      -- Not settled here: new events before the core's freshness check would make it stale.
      if v_game.status = 'hiding'
         and now() < v_game.round_started_at + make_interval(secs => v_game.hiding_period_s) then
        raise exception 'not_seeking_yet' using errcode = 'P0001';
      end if;
      if exists (select 1 from public.hider_bars where game_id = p_game_id and round = v_game.round and frozen) then
        raise exception 'endgame' using errcode = 'P0001';
      end if;
    end if;
  end if;

  v_result := public._play_card_core(p_game_id, p_instance_id, p_client_action_id, p_last_seen_seq,
                                     case when p_choice is null then null else p_choice - 'media' end);
  if not v_fresh then
    return v_result;
  end if;
  select * into v_game from public.games where id = p_game_id;
  v_effect := (v_result ->> 'effect_id')::uuid;

  if v_move then
    v_duration := public._cfg_num(v_card.params, '{duration_s}', 0)::integer;
    v_radius := nullif(public._cfg_num(v_card.params, '{radius_m}', 0), 0);
    update public.hider_bars
       set move_from = geom, move_from_name = venue_name, move_radius_m = v_radius,
           move_ends_at = now() + make_interval(secs => v_duration)
     where game_id = p_game_id and round = v_game.round
    returning * into v_bar;
    -- The old bar goes to everyone: that's the card's price.
    perform public._append_event(p_game_id, 'move_started', jsonb_build_object(
      'round', v_game.round,
      'instance_id', p_instance_id,
      'from', jsonb_build_object(
        'name', v_bar.move_from_name,
        'lng', round(extensions.st_x(v_bar.move_from)::numeric, 6),
        'lat', round(extensions.st_y(v_bar.move_from)::numeric, 6)),
      'radius_m', v_radius,
      'duration_s', v_duration,
      'started_at', public._iso(now()),
      'ends_at', public._iso(v_bar.move_ends_at)));
    if v_card.params -> 'discard_hand' = 'true'::jsonb then
      with d as (
        update public.card_instances set location = 'discarded'
         where game_id = p_game_id and round = v_game.round and location = 'hand'
        returning id, card_id
      )
      select jsonb_agg(jsonb_build_object('instance_id', id, 'card_id', card_id)) into v_ids from d;
      if v_ids is not null then
        perform public._append_event(p_game_id, 'hand_discarded', jsonb_build_object(
          'round', v_game.round, 'instance_id', p_instance_id, 'cards', v_ids), 'hiders');
      end if;
    end if;
  end if;

  -- Minefield: the question the hiders mine, kept from the seekers.
  if v_card.params -> 'mine' = 'true'::jsonb and v_effect is not null then
    select * into v_qt from public.question_types where city = v_game.city and type = p_choice -> 'mine' ->> 'type';
    select o into v_option from jsonb_array_elements(v_qt.options) o where o ->> 'id' = p_choice -> 'mine' ->> 'option_id';
    if v_qt.type is null or v_option is null then
      raise exception 'invalid_choice' using errcode = 'P0001', detail = 'pick the question to mine';
    end if;
    if coalesce(v_option ->> 'reusable', 'false') <> 'true' and public._question_used(v_game, v_qt.type, v_option ->> 'id') then
      raise exception 'invalid_choice' using errcode = 'P0001', detail = 'that question was already asked';
    end if;
    if exists (select 1 from public.question_bans b
                where b.game_id = p_game_id and b.round = v_game.round
                  and b.type = v_qt.type and b.option_id = v_option ->> 'id') then
      raise exception 'invalid_choice' using errcode = 'P0001', detail = 'that question is banned, so it can''t be asked';
    end if;
    insert into public.question_mines (effect_id, game_id, round, type, option_id, label)
    values (v_effect, p_game_id, v_game.round, v_qt.type, v_option ->> 'id',
            coalesce(v_option ->> 'label', v_option ->> 'id'));
    perform public._append_event(p_game_id, 'mine_set', jsonb_build_object(
      'round', v_game.round, 'effect_id', v_effect, 'instance_id', p_instance_id,
      'type', v_qt.type, 'option_id', v_option ->> 'id',
      'label', coalesce(v_option ->> 'label', v_option ->> 'id')), 'hiders');
  end if;

  -- Randomize onto the mined question: asked all the same, so the mine goes off (as in
  -- ask_question). Before, the mine could then never go off and the curse never cleared.
  if v_card.params ->> 'action' = 'randomize' then
    select * into v_pending from public.questions
     where game_id = p_game_id and round = v_game.round and answered_at is null
     order by asked_at desc limit 1;
    if found then
      select m.* into v_mine from public.question_mines m
        join public.card_effects ce on ce.id = m.effect_id
       where m.game_id = p_game_id and m.round = v_game.round and m.type = v_pending.type
         and m.option_id = v_pending.option_id and m.triggered_at is null and ce.status = 'active'
       order by ce.played_at limit 1
      for update of m;
      if found then
        update public.questions set answered_at = now(), answered_by = null, closed_by = 'veto', late = false
         where id = v_pending.id;
        update public.question_mines set triggered_question_id = v_pending.id, triggered_at = now()
         where effect_id = v_mine.effect_id;
        update public.card_effects set blocks_questions = true where id = v_mine.effect_id;
        perform public._append_event(p_game_id, 'mine_triggered', jsonb_build_object(
          'round', v_game.round, 'effect_id', v_mine.effect_id, 'question_id', v_pending.id,
          'type', v_mine.type, 'option_id', v_mine.option_id, 'label', v_mine.label,
          'blocks_questions', true, 'randomized', true), 'all', null);
      end if;
    end if;
  end if;

  -- Time Bank: discard any number of time bonuses from the hand; the seekers drink for them.
  if jsonb_typeof(v_card.params -> 'bank_time_bonuses') = 'object' then
    v_bonus := public._uuid_list(coalesce(p_choice -> 'bonuses', '[]'::jsonb));
    if (select count(distinct b) from unnest(v_bonus) b) <> cardinality(v_bonus)
       or (select count(*) from public.card_instances i
             join public.game_cards g on g.game_id = i.game_id and g.round = i.round and g.card_id = i.card_id
            where i.game_id = p_game_id and i.round = v_game.round and i.location = 'hand'
              and i.id = any (v_bonus) and g.behaviour = 'time_bonus') <> cardinality(v_bonus) then
      raise exception 'invalid_choice' using errcode = 'P0001', detail = 'pick time bonus cards from your hand';
    end if;
    select coalesce(sum(public._cfg_num(g.params, '{minutes}', 0)), 0) into v_minutes
      from public.card_instances i
      join public.game_cards g on g.game_id = i.game_id and g.round = i.round and g.card_id = i.card_id
     where i.id = any (v_bonus);
    update public.card_instances set location = 'discarded' where id = any (v_bonus);
    v_per := greatest(1, public._cfg_num(v_card.params, '{bank_time_bonuses,minutes_per}', 4));
    v_amount := floor(v_minutes / v_per)::integer;
    v_unit := coalesce(nullif(btrim(v_card.params -> 'bank_time_bonuses' ->> 'unit'), ''), 'drink');
    insert into public.card_counts (instance_id, game_id, round, count, amount, set_by)
    values (p_instance_id, p_game_id, v_game.round, null, v_amount, v_uid);
    perform public._append_event(p_game_id, 'bonuses_banked', jsonb_build_object(
      'round', v_game.round, 'instance_id', p_instance_id, 'discarded', to_jsonb(v_bonus),
      'minutes', v_minutes, 'amount', v_amount), 'hiders');
    perform public._append_event(p_game_id, 'card_count_set', jsonb_build_object(
      'round', v_game.round, 'instance_id', p_instance_id, 'effect_id', null, 'count', null,
      'amount', v_amount, 'unit', v_unit, 'name', v_card.name));
    if v_amount > 0 then
      perform public._card_drink_due(v_game, 'seekers', case when v_unit = 'shot' then 'shot' else 'drink' end,
        format('%s: %s %s%s', v_card.name, v_amount, v_unit, case when v_amount = 1 then '' else 's' end), p_instance_id);
    end if;
  end if;

  -- Prosperous Home: the hiding zone grows for the round.
  if jsonb_typeof(v_card.params -> 'zone_radius_multiplier') = 'number' then
    v_mult := (v_card.params ->> 'zone_radius_multiplier')::numeric;
    if v_mult > 0 and v_mult <= 10 then
      insert into public.zone_boosts (instance_id, game_id, round, multiplier)
      values (p_instance_id, p_game_id, v_game.round, v_mult);
      perform public._update_freeze(v_game);
    end if;
  end if;

  v_result := v_result || jsonb_build_object('seq', (select last_seq from public.games where id = p_game_id));
  update public.processed_actions set result = v_result where client_action_id = p_client_action_id;
  if v_media is null then
    return v_result;
  end if;
  select * into v_game from public.games where id = p_game_id;

  -- The drink the hiders pay to cast it.
  if v_media ? 'cost' then
    select (e.payload ->> 'proof_id')::uuid into v_proof from public.events e
     where e.game_id = p_game_id and e.type = 'drink_due'
       and e.payload ->> 'instance_id' = p_instance_id::text and e.payload ->> 'team' = 'hiders'
     order by e.seq limit 1;
    if v_proof is not null then
      perform public._prove_with_cast_media(v_game, v_proof, p_instance_id, v_media ->> 'cost');
    end if;
  end if;
  -- The curse's first step (params.hider_proof).
  if v_media ? 'setup' then
    select d.id into v_proof from public.drink_proofs d
      join public.card_effects ce on ce.id = d.effect_id
     where ce.game_id = p_game_id and ce.instance_id = p_instance_id and d.kind = 'setup';
    if v_proof is not null then
      perform public._prove_with_cast_media(v_game, v_proof, p_instance_id, v_media ->> 'setup');
    end if;
  end if;

  v_result := v_result || jsonb_build_object('seq', (select last_seq from public.games where id = p_game_id));
  update public.processed_actions set result = v_result where client_action_id = p_client_action_id;
  return v_result;
end;
$function$;

CREATE OR REPLACE FUNCTION public._override_timer(p_game games, p_params jsonb)
 RETURNS text
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare
  v_timer text := p_params ->> 'timer';
  v_op text := p_params ->> 'op';
  v_s numeric := 0;
  v_target text := '';
  v_id uuid;
  v_end timestamptz;
  v_new timestamptz;
  v_pause public.timer_pauses;
  v_q public.questions;
  v_e public.card_effects;
  v_v public.curse_vetoes;
  v_status public.game_status := p_game.status;
  v_left numeric;
begin
  if coalesce(v_timer, '') not in ('hiding', 'answer', 'effect', 'followup', 'veto_lock')
     or coalesce(v_op, '') not in ('add', 'end', 'pause', 'resume') then
    raise exception 'invalid_override' using errcode = 'P0001', detail = 'timer, op';
  end if;
  if v_op = 'add' then
    if jsonb_typeof(p_params -> 'seconds') is distinct from 'number' or (p_params ->> 'seconds')::numeric = 0
       or abs((p_params ->> 'seconds')::numeric) > 86400 then
      raise exception 'invalid_override' using errcode = 'P0001', detail = 'seconds';
    end if;
    v_s := round((p_params ->> 'seconds')::numeric);
  end if;

  case v_timer
    when 'hiding' then
      v_end := p_game.round_started_at + make_interval(secs => p_game.hiding_period_s);
      -- Ending it again once seeking has begun would restart the hide clock from now.
      if v_op = 'end' and v_end <= now() then
        raise exception 'timer_not_running' using errcode = 'P0001';
      end if;
    when 'answer' then
      v_id := public._param_uuid(p_params, 'id');
      select * into v_q from public.questions where id = v_id and game_id = p_game.id for update;
      if not found then
        raise exception 'question_not_found' using errcode = 'P0001';
      end if;
      if v_q.answered_at is not null then
        raise exception 'question_not_pending' using errcode = 'P0001';
      end if;
      v_end := v_q.deadline_at;
    when 'effect', 'followup' then
      v_id := public._param_uuid(p_params, 'id');
      v_e := public._lock_effect(p_game, v_id);
      v_end := case v_timer when 'effect' then v_e.ends_at else v_e.followup_ends_at end;
      -- No countdown yet: a curse still waiting for the seekers' answer has none to change.
      if v_end is null or v_e.status = 'awaiting_seekers' then
        raise exception 'no_timer' using errcode = 'P0001';
      end if;
    when 'veto_lock' then
      v_id := public._param_uuid(p_params, 'id');
      select * into v_v from public.curse_vetoes
       where instance_id = v_id and game_id = p_game.id and round = p_game.round for update;
      if not found then
        raise exception 'veto_not_found' using errcode = 'P0001';
      end if;
      v_end := v_v.lock_ends_at;
  end case;
  if v_id is not null then
    v_target := v_id::text;
  end if;

  select * into v_pause from public.timer_pauses
   where game_id = p_game.id and timer = v_timer and target_id = v_target for update;

  case v_op
    when 'add' then
      if v_pause.game_id is not null then
        update public.timer_pauses set remaining_s = greatest(0, remaining_s + v_s)
         where game_id = p_game.id and timer = v_timer and target_id = v_target;
        v_new := 'infinity';
      else
        v_new := v_end + make_interval(secs => v_s::float8);
        -- Taking away more hiding time than is left starts seeking now, not in the past.
        if v_timer = 'hiding' and v_end > now() then
          v_new := greatest(v_new, now());
        end if;
      end if;
    when 'end' then
      delete from public.timer_pauses where game_id = p_game.id and timer = v_timer and target_id = v_target;
      v_new := now();
    when 'pause' then
      if v_pause.game_id is not null then
        raise exception 'timer_paused' using errcode = 'P0001';
      end if;
      if v_end <= now() then
        raise exception 'timer_not_running' using errcode = 'P0001';
      end if;
      insert into public.timer_pauses (game_id, timer, target_id, remaining_s)
      values (p_game.id, v_timer, v_target, extract(epoch from v_end - now()));
      v_new := 'infinity';
    when 'resume' then
      if v_pause.game_id is null then
        raise exception 'timer_not_paused' using errcode = 'P0001';
      end if;
      delete from public.timer_pauses where game_id = p_game.id and timer = v_timer and target_id = v_target;
      v_new := now() + make_interval(secs => v_pause.remaining_s::float8);
  end case;

  case v_timer
    when 'hiding' then
      update public.games set hiding_period_s = case
          when not isfinite(v_new) then 2147483647
          else greatest(1, ceil(extract(epoch from v_new - round_started_at)))::integer end,
        -- More hiding time after seeking began puts the round back in hiding.
        status = case when isfinite(v_new) and v_new <= now() then status
                      when status = 'seeking' then 'hiding'::public.game_status else status end
       where id = p_game.id
      returning status into v_status;
    when 'answer' then
      update public.questions set deadline_at = v_new where id = v_id;
    when 'effect' then
      update public.card_effects set ends_at = v_new where id = v_id;
    when 'followup' then
      update public.card_effects set followup_ends_at = v_new where id = v_id;
    when 'veto_lock' then
      update public.curse_vetoes set lock_ends_at = v_new where id = v_v.id;
  end case;

  select remaining_s into v_left from public.timer_pauses
   where game_id = p_game.id and timer = v_timer and target_id = v_target;
  perform public._append_event(p_game.id, 'timer_changed', jsonb_build_object(
    'round', p_game.round,
    'timer', v_timer,
    'id', v_id,
    'op', v_op,
    'ends_at', public._iso(v_new),
    'paused_left_s', v_left,
    'status', v_status,
    'hiding_period_s', case when v_timer = 'hiding' then
      (select hiding_period_s from public.games where id = p_game.id) end));

  return case v_timer
      when 'hiding' then 'hiding period'
      when 'answer' then 'answer deadline'
      when 'effect' then 'curse timer'
      when 'followup' then 'follow-on timer'
      else 'veto lock' end
    || case v_op
      when 'add' then format(' %s%s min', case when v_s > 0 then '+' else '' end, trim_scale(round(v_s / 60.0, 1)))
      when 'end' then ' ended'
      when 'pause' then ' paused'
      else ' resumed' end;
end;
$function$;

CREATE OR REPLACE FUNCTION public.ask_question(p_game_id uuid, p_type text, p_option_id text, p_params jsonb, p_client_action_id uuid, p_last_seen_seq bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_uid uuid := public._require_user();
  v_prev jsonb := public._previous_result(p_client_action_id, v_uid);
  v_game public.games;
  v_qt public.question_types;
  v_option jsonb;
  v_q public.questions;
  v_from extensions.geometry;
  v_near numeric;
  v_mine public.question_mines;
  v_fx record;
begin
  if v_prev is not null then
    return v_prev;
  end if;

  v_game := public._lock_game(p_game_id);
  perform public._require_team(p_game_id, v_uid, 'seekers');
  if v_game.status not in ('hiding', 'seeking') then
    raise exception 'round_not_running' using errcode = 'P0001';
  end if;
  if now() < v_game.round_started_at + make_interval(secs => v_game.hiding_period_s) then
    raise exception 'still_hiding' using errcode = 'P0001';
  end if;
  perform public._require_fresh(p_game_id, v_uid, p_last_seen_seq);
  perform public._settle_timers(p_game_id);

  if exists (select 1 from public.questions where game_id = p_game_id and answered_at is null) then
    raise exception 'question_pending' using errcode = 'P0001';
  end if;
  if exists (select 1 from public.card_effects
              where game_id = p_game_id and round = v_game.round and blocks_questions
                -- A timed curse stops blocking when its time is up.
                and (status = 'clear_requested'
                     or (status = 'active'
                         and (behaviour <> 'timed' or now() < coalesce(followup_ends_at, ends_at))))) then
    raise exception 'questions_blocked' using errcode = 'P0001';
  end if;
  if exists (select 1 from public.hider_bars where game_id = p_game_id and round = v_game.round and move_pending) then
    raise exception 'hider_moving' using errcode = 'P0001';
  end if;

  select * into v_qt from public.question_types where city = v_game.city and type = p_type;
  if not found then
    raise exception 'question_type_not_found' using errcode = 'P0001';
  end if;
  if p_type not in ('radar', 'thermometer', 'matching', 'measuring', 'tentacles', 'photos', 'bonus') then
    raise exception 'question_type_not_supported' using errcode = 'P0001';
  end if;
  select o into v_option from jsonb_array_elements(v_qt.options) o where o ->> 'id' = p_option_id;
  if v_option is null then
    raise exception 'option_not_found' using errcode = 'P0001';
  end if;
  if exists (select 1 from public.question_bans
              where game_id = p_game_id and round = v_game.round and type = p_type and option_id = p_option_id) then
    raise exception 'question_banned' using errcode = 'P0001';
  end if;
  -- Each question once per run (options with reusable = true, e.g. a custom radar, aside).
  if coalesce(v_option ->> 'reusable', 'false') <> 'true' and public._question_used(v_game, p_type, p_option_id) then
    raise exception 'question_used' using errcode = 'P0001';
  end if;

  -- Plagued World: no question within the radius of one asked while it runs.
  v_from := public._asked_from(v_game, v_uid, p_params);
  if v_from is not null then
    select min(extensions.st_distance(s.geom::extensions.geography, v_from::extensions.geography) - s.radius_m)
      into v_near
      from public.plague_spots s
      join public.card_effects ce on ce.id = s.effect_id
     where s.game_id = p_game_id and s.round = v_game.round
       and ce.status = 'active' and ce.ends_at > now()
       and extensions.st_dwithin(s.geom::extensions.geography, v_from::extensions.geography, s.radius_m::float8);
    if v_near is not null then
      raise exception 'plague_zone' using errcode = 'P0001',
        detail = format('%s m more to go', ceil(-v_near));
    end if;
  end if;

  v_q := public._insert_question(v_game, v_qt, p_option_id,
    public._question_params(v_game, p_type, v_option, v_qt.extra, p_params), v_uid, null);

  -- Curses that react to a question being asked, oldest first.
  for v_fx in
    select ce.*, g.name as card_name, g.params as card_params
      from public.card_effects ce
      join public.game_cards g on g.game_id = ce.game_id and g.round = ce.round and g.card_id = ce.card_id
     where ce.game_id = p_game_id and ce.round = v_game.round and ce.behaviour = 'timed'
       and ce.status = 'active' and ce.ends_at > now()
     order by ce.played_at
  loop
    -- Plagued World: this spot is off limits while it runs.
    if jsonb_typeof(v_fx.card_params -> 'plague_radius_m') = 'number' and v_from is not null then
      insert into public.plague_spots (effect_id, game_id, round, question_id, geom, radius_m)
      values (v_fx.id, p_game_id, v_game.round, v_q.id, v_from, (v_fx.card_params ->> 'plague_radius_m')::numeric);
      perform public._append_event(p_game_id, 'plague_spot', jsonb_build_object(
        'round', v_game.round, 'effect_id', v_fx.id, 'question_id', v_q.id,
        'lng', round(extensions.st_x(v_from)::numeric, 6), 'lat', round(extensions.st_y(v_from)::numeric, 6),
        'radius_m', (v_fx.card_params ->> 'plague_radius_m')::numeric, 'ends_at', public._iso(v_fx.ends_at)));
    end if;
    -- Happy Hour: a drink for every question.
    if v_fx.card_params ->> 'drink_per_question' in ('drink', 'shot') then
      perform public._card_drink_due(v_game, 'seekers', v_fx.card_params ->> 'drink_per_question',
        v_fx.card_name, v_fx.instance_id);
    end if;
  end loop;

  -- Minefield: the mined question is vetoed, and the curse blocks questions until they drink.
  select m.* into v_mine from public.question_mines m
    join public.card_effects ce on ce.id = m.effect_id
   where m.game_id = p_game_id and m.round = v_game.round and m.type = p_type and m.option_id = p_option_id
     and m.triggered_at is null and ce.status = 'active'
   order by ce.played_at limit 1
  for update of m;
  if found then
    update public.questions set answered_at = now(), answered_by = null, closed_by = 'veto', late = false
     where id = v_q.id;
    update public.question_mines set triggered_question_id = v_q.id, triggered_at = now() where effect_id = v_mine.effect_id;
    update public.card_effects set blocks_questions = true where id = v_mine.effect_id;
    perform public._append_event(p_game_id, 'mine_triggered', jsonb_build_object(
      'round', v_game.round, 'effect_id', v_mine.effect_id, 'question_id', v_q.id,
      'type', v_mine.type, 'option_id', v_mine.option_id, 'label', v_mine.label,
      'blocks_questions', true), 'all', null);
  end if;

  return public._record_result(p_client_action_id, v_uid, p_game_id,
    jsonb_build_object('game_id', p_game_id, 'seq', (select last_seq from public.games where id = p_game_id),
                       'question_id', v_q.id, 'mined', v_mine.effect_id is not null));
end;
$function$;

CREATE OR REPLACE FUNCTION public.veto_curse(p_game_id uuid, p_instance_id uuid, p_client_action_id uuid, p_last_seen_seq bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_uid uuid := public._require_user();
  v_prev jsonb := public._previous_result(p_client_action_id, v_uid);
  v_game public.games;
  v_inst public.card_instances;
  v_card public.game_cards;
  v_e public.card_effects;
  v_used integer;
  v_lock_s integer;
  v_starts timestamptz;
  v_veto public.curse_vetoes;
  v_seq bigint;
begin
  if v_prev is not null then
    return v_prev;
  end if;

  v_game := public._lock_game(p_game_id);
  perform public._require_team(p_game_id, v_uid, 'seekers');
  if v_game.status not in ('hiding', 'seeking') then
    raise exception 'round_not_running' using errcode = 'P0001';
  end if;
  perform public._require_fresh(p_game_id, v_uid, p_last_seen_seq);

  select * into v_inst from public.card_instances
   where id = p_instance_id and game_id = p_game_id and round = v_game.round and location = 'played' for update;
  if not found then
    raise exception 'card_not_found' using errcode = 'P0001';
  end if;
  select * into v_card from public.game_cards
   where game_id = p_game_id and round = v_game.round and card_id = v_inst.card_id;
  if v_card.can_veto is not true then
    raise exception 'cannot_veto' using errcode = 'P0001';
  end if;
  if exists (select 1 from public.curse_vetoes where instance_id = v_inst.id) then
    raise exception 'already_vetoed' using errcode = 'P0001';
  end if;

  select * into v_e from public.card_effects where instance_id = v_inst.id for update;
  if found and (v_e.status in ('cleared', 'vetoed')
                or (v_e.behaviour = 'timed' and now() >= coalesce(v_e.followup_ends_at, v_e.ends_at))) then
    raise exception 'curse_over' using errcode = 'P0001';
  end if;

  select count(*) into v_used from public.curse_vetoes where game_id = p_game_id and round = v_game.round;
  v_lock_s := (public._cfg_num0(v_game.config, '{veto,base_lock_s}', 600)
               + public._cfg_num0(v_game.config, '{veto,step_s}', 600) * v_used)::integer;
  select greatest(now(), coalesce(max(lock_ends_at) filter (where isfinite(lock_ends_at)), now())) into v_starts
    from public.curse_vetoes where game_id = p_game_id and round = v_game.round;

  insert into public.curse_vetoes (game_id, round, instance_id, vetoed_by, lock_s, lock_starts_at, lock_ends_at)
  values (p_game_id, v_game.round, v_inst.id, v_uid, v_lock_s, v_starts, v_starts + make_interval(secs => v_lock_s))
  returning * into v_veto;

  if v_e.id is not null then
    update public.card_effects set status = 'vetoed', cleared_at = now() where id = v_e.id;
  end if;
  delete from public.question_bans where instance_id = v_inst.id;

  v_seq := public._append_event(p_game_id, 'curse_vetoed', jsonb_build_object(
    'round', v_game.round,
    'instance_id', v_inst.id,
    'effect_id', v_e.id,
    'card_id', v_card.card_id,
    'name', v_card.name,
    'veto_number', v_used + 1,
    'lock_s', v_lock_s,
    'lock_starts_at', v_veto.lock_starts_at,
    'lock_ends_at', v_veto.lock_ends_at,
    'penalty', coalesce(v_game.config #>> '{veto,penalty}', 'each seeker drinks')
  ));
  perform public._drink_due(v_game, 'seekers', 'drink', 'Veto: ' || v_card.name);

  return public._record_result(p_client_action_id, v_uid, p_game_id,
    jsonb_build_object('game_id', p_game_id, 'seq', (select last_seq from public.games where id = p_game_id),
                       'lock_ends_at', v_veto.lock_ends_at));
end;
$function$;

-- Alerts read "Curse: Curse of Menu": the prefix is only for names that don't say it.
CREATE OR REPLACE FUNCTION public._push_for_event(p_type text, p_visibility event_visibility, p_payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 IMMUTABLE
 SET search_path TO ''
AS $function$
declare
  v_type text := initcap(coalesce(p_payload ->> 'type', 'question'));
  v_mins integer;
  v_alert jsonb;
  v_n integer;
begin
  case p_type
    when 'question_asked' then
      v_mins := ceil(coalesce((p_payload ->> 'deadline_s')::numeric, 300) / 60);
      v_alert := jsonb_build_object('audience', 'hiders', 'title', 'New question',
        'body', format('%s question: answer within %s min.', v_type, v_mins));
    when 'question_answered' then
      v_alert := jsonb_build_object('audience', 'seekers', 'title', 'Question answered',
        'body', format('The hiders answered your %s question.', lower(v_type)));
    when 'card_played' then
      if p_payload -> 'card' ->> 'category' = 'curse' then
        v_alert := jsonb_build_object('audience', 'seekers',
          'title', case when p_payload -> 'card' ->> 'name' ilike 'curse%' then '' else 'Curse: ' end
            || coalesce(p_payload -> 'card' ->> 'name', 'a curse'),
          'body', 'The hiders cast a curse on you. Open the app to see it.');
      elsif jsonb_typeof(p_payload -> 'card' -> 'params' -> 'drinks') = 'array'
            and jsonb_array_length(p_payload -> 'card' -> 'params' -> 'drinks') > 0 then
        v_alert := jsonb_build_object(
          'audience', case when jsonb_array_length(p_payload -> 'card' -> 'params' -> 'drinks') = 1
                           then p_payload -> 'card' -> 'params' -> 'drinks' ->> 0 else 'all' end,
          'title', coalesce(p_payload -> 'card' ->> 'name', 'Drinks'),
          'body', coalesce(p_payload -> 'card' ->> 'text', 'Time to drink.'));
      end if;
    when 'mine_triggered' then
      v_alert := jsonb_build_object('audience', 'seekers', 'title', 'Mine!',
        'body', format('%s was mined: it''s vetoed. Every seeker drinks before your next question.',
                       coalesce(p_payload ->> 'label', 'That question')));
    when 'card_count_set' then
      v_n := coalesce((p_payload ->> 'amount')::integer, 0);
      if p_payload ->> 'reward' is null then
        v_alert := jsonb_build_object('audience', 'seekers', 'title', coalesce(p_payload ->> 'name', 'Curse'),
          'body', case when v_n = 0 then 'You got off: nothing to drink.'
                       else format('Drink %s %s%s.', v_n, coalesce(p_payload ->> 'unit', 'drink'),
                                   case when v_n = 1 then '' else 's' end) end);
      end if;
    when 'move_started' then
      v_mins := ceil(coalesce((p_payload ->> 'duration_s')::numeric, 600) / 60);
      v_alert := jsonb_build_object('audience', 'seekers', 'title', 'Frozen: the hiders are moving',
        'body', format('Stay where you are for %s min. They left %s, which is on your map.',
                       v_mins, coalesce(p_payload -> 'from' ->> 'name', 'their bar')));
    when 'hider_moved' then
      if (p_payload ->> 'period_over')::boolean then
        v_alert := jsonb_build_object('audience', 'seekers', 'title', 'Move over',
          'body', 'You can move and ask questions again.');
      end if;
    when 'curse_checked' then
      v_alert := jsonb_build_object('audience', 'hiders',
        'title', case when (p_payload ->> 'applies')::boolean then 'Curse applies' else 'Curse doesn''t apply' end,
        'body', case when (p_payload ->> 'applies')::boolean
                     then 'The seekers confirmed your curse: it has started.'
                     else 'The seekers say your curse doesn''t apply, so it was dropped.' end);
    when 'drink_proved' then
      v_alert := jsonb_build_object(
        'audience', case p_payload ->> 'team' when 'hiders' then 'seekers' else 'hiders' end,
        'title', case p_payload ->> 'kind'
                   when 'setup' then 'Hiders sent the ' || coalesce(p_payload ->> 'label', 'curse') || ' proof'
                   when 'evidence' then 'Seekers sent proof'
                   else initcap(coalesce(p_payload ->> 'team', 'team')) || ' drank' end,
        'body', case p_payload ->> 'kind'
                  when 'setup' then 'Open the app to see what you have to beat.'
                  when 'evidence' then coalesce(p_payload ->> 'label', 'Curse') || ': check it and confirm.'
                  else coalesce(p_payload ->> 'label', 'Drink') || ': done, photo in the log.' end);
    when 'freeze_changed' then
      v_alert := case when (p_payload ->> 'frozen')::boolean
        then jsonb_build_object('audience', 'hiders', 'title', 'Freeze',
               'body', 'A seeker is near your bar. Stay where you are.')
        else jsonb_build_object('audience', 'hiders', 'title', 'Freeze over', 'body', 'You can move again.') end;
    when 'round_ended' then
      v_alert := jsonb_build_object('audience', 'all', 'title', 'Found!',
        'body', format('Round %s is over. Swap roles: the next round starts when the new hiders are ready.',
                       p_payload ->> 'round'));
    when 'game_started' then
      if (p_payload ->> 'next_round')::boolean then
        v_alert := jsonb_build_object('audience', 'all', 'title', format('Round %s', p_payload ->> 'round'),
          'body', 'The hiding period has started.');
      end if;
    when 'game_ended' then
      if p_payload ->> 'reason' is distinct from 'inactive' then
        v_alert := jsonb_build_object('audience', 'all', 'title', 'Game over', 'body', 'Open the app to see who won.');
      end if;
    else
      v_alert := null;
  end case;
  if v_alert is null then
    return null;
  end if;
  if p_visibility <> 'all' and v_alert ->> 'audience' <> p_visibility::text then
    return null;
  end if;
  return v_alert;
end;
$function$;

-- A reward card saved with no multiplier is ×2, as the card editor and the card itself say:
-- it was refused as card_not_configured, so it could never be played.
CREATE OR REPLACE FUNCTION public._play_card_core(p_game_id uuid, p_instance_id uuid, p_client_action_id uuid, p_last_seen_seq bigint, p_choice jsonb DEFAULT NULL::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_uid uuid := public._require_user();
  v_prev jsonb := public._previous_result(p_client_action_id, v_uid);
  v_game public.games;
  v_inst public.card_instances;
  v_card public.game_cards;
  v_effect public.card_effects;
  v_duration integer;
  v_followup integer;
  v_payload jsonb;
  v_visibility public.event_visibility := 'all';
  v_action text;
  v_q public.questions;
  v_qt public.question_types;
  v_option jsonb;
  v_new public.questions;
  v_ids uuid[];
  v_target public.card_instances;
  v_copy uuid;
  v_n integer;
  v_draw integer;
  v_mult numeric;
  v_bans jsonb;
  v_ban jsonb;
  v_cost text;
  v_team text;
  v_as_veto boolean := false;
  v_check boolean := false;
begin
  if v_prev is not null then
    return v_prev;
  end if;

  v_game := public._lock_game(p_game_id);
  perform public._require_team(p_game_id, v_uid, 'hiders');
  if v_game.status not in ('hiding', 'seeking') then
    raise exception 'round_not_running' using errcode = 'P0001';
  end if;
  perform public._require_fresh(p_game_id, v_uid, p_last_seen_seq);
  perform public._settle_timers(p_game_id);

  select * into v_inst from public.card_instances
   where id = p_instance_id and game_id = p_game_id and round = v_game.round for update;
  if not found or v_inst.location <> 'hand' then
    raise exception 'card_not_in_hand' using errcode = 'P0001';
  end if;
  select * into v_card from public.game_cards
   where game_id = p_game_id and round = v_game.round and card_id = v_inst.card_id;

  -- Curses with params.seeker_confirm (e.g. Prison: only if the seekers are in the bar)
  -- wait for the seekers to say whether they apply before anything starts.
  v_check := v_card.behaviour in ('timed', 'until_cleared', 'trivia')
             and coalesce(v_card.params ->> 'seeker_confirm', '') not in ('', 'false');

  v_payload := jsonb_build_object(
    'round', v_game.round,
    'instance_id', v_inst.id,
    'card', public._card_json(v_card) - 'copies',
    'played_at', now());

  case v_card.behaviour
    when 'text' then
      null;
    when 'timed' then
      v_duration := public._cfg_num(v_card.params, '{duration_s}', 0)::integer;
      if v_duration < 1 then
        raise exception 'card_not_configured' using errcode = 'P0001', detail = 'params.duration_s';
      end if;
      v_followup := nullif(public._cfg_num(v_card.params, '{followup_s}', 0)::integer, 0);
      insert into public.card_effects (game_id, round, instance_id, card_id, behaviour, ends_at, followup_s)
      values (p_game_id, v_game.round, v_inst.id, v_card.card_id, 'timed',
              case when v_check then 'infinity'::timestamptz else now() + make_interval(secs => v_duration) end,
              v_followup)
      returning * into v_effect;
      v_payload := v_payload || jsonb_build_object(
        'effect_id', v_effect.id, 'duration_s', v_duration,
        'ends_at', case when v_check then null else v_effect.ends_at end, 'followup_s', v_followup);
    when 'until_cleared' then
      insert into public.card_effects (game_id, round, instance_id, card_id, behaviour, blocks_questions)
      values (p_game_id, v_game.round, v_inst.id, v_card.card_id, 'until_cleared',
              coalesce(v_card.params -> 'blocks_questions' = 'true'::jsonb, false))
      returning * into v_effect;
      v_payload := v_payload || jsonb_build_object(
        'effect_id', v_effect.id, 'blocks_questions', v_effect.blocks_questions);
    when 'trivia' then
      insert into public.card_effects (game_id, round, instance_id, card_id, behaviour, blocks_questions)
      values (p_game_id, v_game.round, v_inst.id, v_card.card_id, 'trivia',
              coalesce(v_card.params -> 'blocks_questions' = 'true'::jsonb, false))
      returning * into v_effect;
      v_payload := v_payload || jsonb_build_object(
        'effect_id', v_effect.id, 'blocks_questions', v_effect.blocks_questions,
        'count', public._trivia_count(v_card.params));
    when 'time_bonus' then
      -- Time bonuses only count while held in the hand at the end of the round.
      raise exception 'card_not_playable' using errcode = 'P0001';
    when 'next_question_modifier' then
      v_mult := public._cfg_num(v_card.params, '{reward_multiplier}', 2);
      if v_mult <= 0 then
        raise exception 'card_not_configured' using errcode = 'P0001', detail = 'params.reward_multiplier';
      end if;
      insert into public.card_modifiers (game_id, round, instance_id, reward_multiplier)
      values (p_game_id, v_game.round, v_inst.id, v_mult);
      v_payload := v_payload || jsonb_build_object('reward_multiplier', v_mult);
    when 'question_ban' then
      v_n := floor(public._cfg_num(v_card.params, '{count}', 1))::integer;
      v_bans := p_choice -> 'bans';
      if v_bans is null or jsonb_typeof(v_bans) <> 'array' or jsonb_array_length(v_bans) <> v_n
         or (select count(distinct (b ->> 'type', b ->> 'option_id')) from jsonb_array_elements(v_bans) b) <> v_n then
        raise exception 'invalid_choice' using errcode = 'P0001', detail = format('pick %s questions', v_n);
      end if;
      if v_card.params -> 'distinct_types' = 'true'::jsonb
         and (select count(distinct b ->> 'type') from jsonb_array_elements(v_bans) b) <> v_n then
        raise exception 'invalid_choice' using errcode = 'P0001', detail = 'pick questions of different types';
      end if;
      v_payload := v_payload || jsonb_build_object('bans', '[]'::jsonb);
      for v_ban in select * from jsonb_array_elements(v_bans) loop
        select * into v_qt from public.question_types where city = v_game.city and type = v_ban ->> 'type';
        select o into v_option from jsonb_array_elements(v_qt.options) o where o ->> 'id' = v_ban ->> 'option_id';
        if v_qt.type is null or v_option is null then
          raise exception 'invalid_choice' using errcode = 'P0001', detail = 'unknown question';
        end if;
        insert into public.question_bans (game_id, round, type, option_id, instance_id)
        values (p_game_id, v_game.round, v_qt.type, v_option ->> 'id', v_inst.id)
        on conflict do nothing;
        v_payload := jsonb_set(v_payload, '{bans}', (v_payload -> 'bans') || jsonb_build_object(
          'type', v_qt.type, 'option_id', v_option ->> 'id',
          'label', coalesce(v_option ->> 'label', v_option ->> 'id')));
        v_qt := null;
        v_option := null;
      end loop;
      v_payload := v_payload || jsonb_build_object('until', coalesce(v_card.params ->> 'until', 'end_of_run'));
    when 'powerup' then
      v_action := v_card.params ->> 'action';
      case v_action
        when 'veto' then
          v_q := public._lock_pending_question(v_game);
          update public.questions set answered_at = now(), answered_by = v_uid, closed_by = 'veto', late = false
           where id = v_q.id;
          v_payload := v_payload || jsonb_build_object('question_id', v_q.id);
        when 'randomize' then
          v_q := public._lock_pending_question(v_game);
          select * into v_qt from public.question_types where city = v_game.city and type = v_q.type;
          -- Types with extra.randomize_vetoes (thermometer): the seekers can't take another
          -- distance from where they stand, so Randomize closes it like a veto.
          if coalesce(v_qt.extra ->> 'randomize_vetoes', 'false') = 'true' then
            v_as_veto := true;
            update public.questions set answered_at = now(), answered_by = v_uid, closed_by = 'veto', late = false
             where id = v_q.id;
            v_payload := v_payload || jsonb_build_object('question_id', v_q.id, 'as_veto', true);
          else
          select o into v_option from jsonb_array_elements(v_qt.options) o
           where o ->> 'id' <> v_q.option_id
             and (o ->> 'reusable' = 'true' or not public._question_used(v_game, v_q.type, o ->> 'id'))
             and not exists (select 1 from public.question_bans b
                              where b.game_id = p_game_id and b.round = v_game.round
                                and b.type = v_q.type and b.option_id = o ->> 'id')
             and (v_q.type not in ('radar', 'thermometer') or jsonb_typeof(o -> 'distance_m') = 'number')
             and (v_q.type <> 'thermometer'
                  or (o ->> 'distance_m')::numeric <= coalesce((v_q.params ->> 'travelled_m')::numeric, 0))
           order by random() limit 1;
          if v_option is null then
            raise exception 'nothing_to_randomize' using errcode = 'P0001';
          end if;
          update public.questions set answered_at = now(), answered_by = v_uid, closed_by = 'randomize', late = false
           where id = v_q.id;
          v_payload := v_payload || jsonb_build_object('question_id', v_q.id);
          end if;
        when 'duplicate' then
          begin
            v_copy := (p_choice ->> 'target')::uuid;
          exception when invalid_text_representation then
            raise exception 'invalid_choice' using errcode = 'P0001';
          end;
          select * into v_target from public.card_instances
           where id = v_copy and game_id = p_game_id and round = v_game.round and location = 'hand' and id <> v_inst.id;
          if not found then
            raise exception 'invalid_choice' using errcode = 'P0001', detail = 'pick another card in your hand';
          end if;
          insert into public.card_instances (game_id, round, card_id, pile_pos, location)
          values (p_game_id, v_game.round, v_target.card_id,
                  (select max(pile_pos) + 1 from public.card_instances where game_id = p_game_id and round = v_game.round),
                  'hand')
          returning id into v_copy;
          v_visibility := 'hiders';
          v_payload := v_payload || jsonb_build_object(
            'duplicate', jsonb_build_object('of', v_target.id, 'instance_id', v_copy, 'card_id', v_target.card_id));
        when 'move' then
          if not exists (select 1 from public.hider_bars where game_id = p_game_id and round = v_game.round) then
            raise exception 'no_bar_yet' using errcode = 'P0001';
          end if;
          if exists (select 1 from public.hider_bars where game_id = p_game_id and round = v_game.round and move_pending) then
            raise exception 'already_moving' using errcode = 'P0001';
          end if;
          if exists (select 1 from public.questions where game_id = p_game_id and answered_at is null) then
            raise exception 'question_pending' using errcode = 'P0001';
          end if;
          update public.hider_bars set move_pending = true where game_id = p_game_id and round = v_game.round;
        when 'discard_draw' then
          v_n := floor(public._cfg_num(v_card.params, '{discard}', 0))::integer;
          v_draw := floor(public._cfg_num(v_card.params, '{draw}', 0))::integer;
          if v_draw < 1 then
            raise exception 'card_not_configured' using errcode = 'P0001', detail = 'params.draw';
          end if;
          v_ids := public._uuid_list(coalesce(p_choice -> 'discard', '[]'::jsonb));
          if cardinality(v_ids) <> v_n or (select count(distinct d) from unnest(v_ids) d) <> v_n
             or (select count(*) from public.card_instances
                  where game_id = p_game_id and round = v_game.round and location = 'hand'
                    and id = any (v_ids) and id <> v_inst.id) <> v_n then
            raise exception 'invalid_choice' using errcode = 'P0001', detail = format('discard %s other cards', v_n);
          end if;
          update public.card_instances set location = 'discarded' where id = any (v_ids);
          v_visibility := 'hiders';
          v_payload := v_payload || jsonb_build_object('discarded', to_jsonb(v_ids));
        else
          raise exception 'card_behaviour_not_supported' using errcode = 'P0001';
      end case;
    else
      raise exception 'card_behaviour_not_supported' using errcode = 'P0001';
  end case;

  if v_check and v_effect.id is not null then
    update public.card_effects set status = 'awaiting_seekers' where id = v_effect.id returning * into v_effect;
    v_payload := v_payload || jsonb_build_object(
      'awaiting_seekers', true, 'seeker_confirm', v_card.params ->> 'seeker_confirm');
  end if;

  update public.card_instances set location = 'played' where id = v_inst.id;

  perform public._append_event(p_game_id, 'card_played', v_payload, v_visibility);

  -- After card_played, so phones read the log in order.
  if v_action = 'randomize' and not v_as_veto then
    v_new := public._insert_question(v_game, v_qt, v_option ->> 'id',
      public._question_params(v_game, v_q.type, v_option, v_qt.extra,
        v_q.params || jsonb_build_object('distance_m', v_option -> 'distance_m')),
      v_q.asked_by, jsonb_build_object('randomized_from', v_q.id));
  elsif v_action = 'discard_draw' then
    perform public._draw_reward(v_game, null, v_draw, v_draw);
  end if;

  v_cost := coalesce(v_card.cast_cost, v_card.params ->> 'cost');
  if v_cost in ('drink', 'shot') then
    v_team := coalesce(v_card.params ->> 'cost_team', 'hiders');
    if v_team in ('hiders', 'seekers') then
      perform public._card_drink_due(v_game, v_team::public.team, v_cost, v_card.name, v_inst.id);
    end if;
  end if;
  -- Drinks the card hands out (params.drinks) need a photo only when the card asks for one.
  if jsonb_typeof(v_card.params -> 'drinks') = 'array' and v_card.params ->> 'proof' = 'photo' then
    for v_team in select jsonb_array_elements_text(v_card.params -> 'drinks') loop
      if v_team in ('hiders', 'seekers') then
        perform public._card_drink_due(v_game, v_team::public.team, 'drink', v_card.name, v_inst.id);
      end if;
    end loop;
  end if;

  -- Curse proofs (params.hider_proof, params.proof): open them now, so both teams can
  -- upload while it runs. clear_effect waits for them.
  if v_effect.id is not null and not v_check then
    perform public._curse_proofs(v_game, v_effect, v_card);
  end if;

  return public._record_result(p_client_action_id, v_uid, p_game_id, jsonb_build_object(
    'game_id', p_game_id,
    'seq', (select last_seq from public.games where id = p_game_id),
    'effect_id', v_effect.id,
    'question_id', v_new.id));
end;
$function$;

-- trivia_questions missed the revoke every other private table has. Row level security already
-- hid it (it has no policy); this is the second lock.
revoke all on public.trivia_questions from public, anon, authenticated;

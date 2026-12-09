-- Fixes from the December audit.
--
-- 1. Idempotency under overlapping retries. _previous_result ran before the game lock, so a
--    retry that arrived while the first call was still running found no result, waited on
--    the lock and then ran the action again: an error on the phone for an action that worked,
--    and for Move (play_card's front does work after the core) a second move_started that
--    cut the hiders' score twice. It now takes a transaction advisory lock on the
--    client_action_id first, so a retry waits for the first call and returns its result.
--    It is volatile now: a stable function would read with the snapshot from before the wait.
-- 2. report_position ignores positions a seeker can't have reached (outside playtest mode),
--    so nobody can teleport to each bar and watch for the hiders-only freeze event.
-- 3. submit_drink_proof: drink_proved is as private as its drink_due/proof_due (a hiders-only
--    card's cost stayed private only when proved with the cast).
-- 4. play_card (the front, as in 20261227090000_custom_curses.sql): a Randomize that lands on
--    the Minefield's mined question sets the mine off, as asking it does, and mining a
--    banned question is refused. Either left a mine that could never go off and a curse the
--    seekers could never clear.

create or replace function public._previous_result(p_client_action_id uuid, p_user uuid)
returns jsonb
language plpgsql
volatile
set search_path = ''
as $$
declare
  v_row public.processed_actions;
begin
  if p_client_action_id is null then
    raise exception 'client_action_id_required' using errcode = 'P0001';
  end if;
  -- Held to the end of the transaction: a concurrent retry of the same action waits here.
  perform pg_advisory_xact_lock(hashtextextended('hd.action:' || p_client_action_id::text, 0));
  select * into v_row from public.processed_actions where client_action_id = p_client_action_id;
  if not found then
    return null;
  end if;
  if v_row.user_id <> p_user then
    raise exception 'client_action_id_in_use' using errcode = 'P0001';
  end if;
  return v_row.result;
end;
$$;

create or replace function public.report_position(
  p_game_id uuid,
  p_lng double precision,
  p_lat double precision,
  p_accuracy_m real default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := public._require_user();
  v_game public.games;
  v_msg jsonb;
  v_last public.seeker_positions;
  v_moved double precision;
begin
  perform public._check_position(p_lng, p_lat, p_accuracy_m);

  -- Serialise with actions on this game, so the freeze check sees every earlier report.
  v_game := public._lock_game(p_game_id);

  if not exists (select 1 from public.players where game_id = p_game_id and user_id = v_uid and team = 'seekers') then
    raise exception 'seekers_only' using errcode = 'P0001';
  end if;
  if v_game.status not in ('hiding', 'seeking') then
    raise exception 'round_not_running' using errcode = 'P0001';
  end if;

  -- A position the seeker can't have reached since their last one (outside playtest mode) is
  -- ignored: otherwise "teleporting" to each bar and watching for the hiders-only freeze
  -- event (last_seq, prev_seq) would find the bar. Allows GPS jitter plus 40 m/s (a train).
  if coalesce(v_game.config -> 'dev_mode', 'false'::jsonb) <> 'true'::jsonb then
    select * into v_last from public.seeker_positions
     where game_id = p_game_id and user_id = v_uid and round = v_game.round;
    if found then
      v_moved := extensions.st_distance(
        extensions.st_setsrid(extensions.st_makepoint(v_last.lng, v_last.lat), 4326)::extensions.geography,
        extensions.st_setsrid(extensions.st_makepoint(p_lng, p_lat), 4326)::extensions.geography);
      if v_moved > 300 + 40 * greatest(0, extract(epoch from now() - v_last.reported_at)) then
        return jsonb_build_object('ok', false, 'reason', 'implausible_position', 'at', now());
      end if;
    end if;
  end if;

  insert into public.seeker_positions (game_id, user_id, round, lng, lat, accuracy_m, reported_at)
  values (p_game_id, v_uid, v_game.round, p_lng, p_lat, p_accuracy_m, now())
  on conflict (game_id, user_id) do update set
    round = excluded.round, lng = excluded.lng, lat = excluded.lat,
    accuracy_m = excluded.accuracy_m, reported_at = excluded.reported_at;
  perform public._track_position(v_game, v_uid, p_lng, p_lat, p_accuracy_m);

  -- Both teams, on their team topics (never the shared topic: players without a team don't
  -- need it). Not an event: no seq, nothing in the log.
  v_msg := jsonb_build_object('game_id', p_game_id, 'user_id', v_uid, 'round', v_game.round,
    'lng', p_lng, 'lat', p_lat, 'accuracy_m', p_accuracy_m, 'at', now());
  perform realtime.send(v_msg, 'position', public.topic_for(p_game_id, 'seekers'), true);
  perform realtime.send(v_msg, 'position', public.topic_for(p_game_id, 'hiders'), true);

  perform public._update_freeze(v_game);

  return jsonb_build_object('ok', true, 'at', now());
end;
$$;

create or replace function public.submit_drink_proof(
  p_game_id uuid,
  p_proof_id uuid,
  p_path text,
  p_client_action_id uuid,
  p_last_seen_seq bigint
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
  v_d public.drink_proofs;
  v_path text := btrim(coalesce(p_path, ''));
  v_seq bigint;
  v_visibility public.event_visibility;
begin
  if v_prev is not null then
    return v_prev;
  end if;

  v_game := public._lock_game(p_game_id);
  select * into v_d from public.drink_proofs where id = p_proof_id and game_id = p_game_id for update;
  if not found or v_d.proved_at is not null then
    raise exception 'proof_not_pending' using errcode = 'P0001';
  end if;
  perform public._require_team(p_game_id, v_uid, v_d.team);
  perform public._require_fresh(p_game_id, v_uid, p_last_seen_seq);

  if not starts_with(v_path, p_game_id::text || '/' || v_d.id::text || '/')
     or not public._media_exists('drink-photos', v_path) then
    raise exception 'photo_not_uploaded' using errcode = 'P0001';
  end if;

  -- As private as the proof's own announcement (a hiders-only drink_due stays hiders-only),
  -- as _prove_with_cast_media does.
  select e.visibility into v_visibility from public.events e
   where e.game_id = p_game_id and e.type in ('drink_due', 'proof_due') and e.payload ->> 'proof_id' = v_d.id::text
   order by e.seq desc limit 1;

  update public.drink_proofs set photo_path = v_path, proved_by = v_uid, proved_at = now() where id = v_d.id;

  v_seq := public._append_event(p_game_id, 'drink_proved', jsonb_build_object(
    'round', v_d.round, 'proof_id', v_d.id, 'team', v_d.team, 'path', v_path, 'by', v_uid,
    'kind', v_d.kind, 'label', v_d.label), coalesce(v_visibility, 'all'));

  return public._record_result(p_client_action_id, v_uid, p_game_id,
    jsonb_build_object('game_id', p_game_id, 'seq', v_seq));
end;
$$;

create or replace function public.play_card(
  p_game_id uuid,
  p_instance_id uuid,
  p_client_action_id uuid,
  p_last_seen_seq bigint,
  p_choice jsonb default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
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

  return v_result || jsonb_build_object('seq', (select last_seq from public.games where id = p_game_id));
end;
$$;

revoke execute on function public._previous_result(uuid, uuid) from public, anon, authenticated;

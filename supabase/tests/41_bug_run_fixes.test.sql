-- Bug fixing run (20261231090000_bug_run_fixes.sql).
-- Players: H = host (seeker), A = hider, S = seeker.

begin;
create extension if not exists pgtap with schema extensions;
set search_path = public, extensions;

select plan(32);

insert into auth.users (id) values
  ('11111111-1111-1111-1111-111111111111'),
  ('22222222-2222-2222-2222-222222222222'),
  ('33333333-3333-3333-3333-333333333333');

select set_config('test.area_id',
  (select id::text from public.play_areas where city = 'brisbane' and created_by is null order by name limit 1), true);
create function pg_temp.as_user(p uuid) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claims', json_build_object('sub', p, 'role', 'authenticated')::text, true);
end;
$$;
create function pg_temp.seq() returns bigint language sql as $$
  select last_seq from public.games where id = current_setting('test.game_id')::uuid;
$$;
create function pg_temp.gid() returns uuid language sql as $$ select current_setting('test.game_id')::uuid $$;
create function pg_temp.n() returns uuid language sql as $$ select gen_random_uuid() $$;
create function pg_temp.host() returns void language sql as $$ select pg_temp.as_user('11111111-1111-1111-1111-111111111111') $$;
create function pg_temp.hider() returns void language sql as $$ select pg_temp.as_user('22222222-2222-2222-2222-222222222222') $$;
create function pg_temp.seeker() returns void language sql as $$ select pg_temp.as_user('33333333-3333-3333-3333-333333333333') $$;
-- Run an override as the current user.
create function pg_temp.ov(p_kind text, p_params jsonb default '{}', p_reason text default 'test fix', p_request uuid default null)
returns jsonb language sql as $$
  select public.host_override(pg_temp.gid(), p_kind, p_params, p_reason, pg_temp.n(), pg_temp.seq(), p_request);
$$;
-- Agree to (or turn down) a request as the current user.
create function pg_temp.vote(p_request uuid, p_kind text default 'confirm') returns jsonb language sql as $$
  select public.host_override(pg_temp.gid(), p_kind, null, null, pg_temp.n(), pg_temp.seq(), p_request);
$$;
create function pg_temp.last_event(p_type text) returns public.events language sql security definer as $$
  select * from public.events where game_id = pg_temp.gid() and type = p_type order by seq desc limit 1;
$$;
create function pg_temp.q(p uuid) returns public.questions language sql security definer as $$
  select * from public.questions where id = p;
$$;
create function pg_temp.ask() returns uuid language plpgsql as $$
begin
  perform pg_temp.seeker();
  return (public.ask_question(pg_temp.gid(), 'radar', '1km', '{"center":[153.025,-27.47]}', pg_temp.n(), pg_temp.seq())
    ->> 'question_id')::uuid;
end;
$$;
create function pg_temp.to_hand(p_card text) returns uuid language sql security definer as $$
  update public.card_instances set location = 'hand'
   where id = (select id from public.card_instances
                where game_id = pg_temp.gid() and card_id = p_card and location in ('pile', 'drawn') order by pile_pos limit 1)
  returning id;
$$;
create function pg_temp.loc(p uuid) returns text language sql security definer as $$
  select location from public.card_instances where id = p;
$$;
grant execute on all functions in schema pg_temp to authenticated;

-- ---------------------------------------------------------------- setup

select pg_temp.host();
set local role authenticated;
select set_config('test.game_id',
  public.create_game('Host', pg_temp.n(), 'brisbane', '{"hiding_period_s":1800,"hand_limit":6,
    "veto":{"base_lock_s":0,"step_s":0},
    "deck":{"veto":1,"prison":1,"right_turn":1,"distant_cuisine":1,"bonus_red":10}}'::jsonb) ->> 'game_id', true);
select set_config('test.code', (select code from public.games where id = pg_temp.gid()), true);
select pg_temp.hider();
select public.join_game(current_setting('test.code'), 'Amy', pg_temp.n());
select public.set_team(pg_temp.gid(), 'hiders', pg_temp.n());
select pg_temp.seeker();
select public.join_game(current_setting('test.code'), 'Sam', pg_temp.n());
select public.set_team(pg_temp.gid(), 'seekers', pg_temp.n());
select pg_temp.host();
select public.set_team(pg_temp.gid(), 'seekers', pg_temp.n());
select public.set_play_area(pg_temp.gid(), current_setting('test.area_id')::uuid, pg_temp.n(), pg_temp.seq());
select public.start_game(pg_temp.gid(), pg_temp.n(), pg_temp.seq());
select pg_temp.hider();
select set_config('test.bars', array_to_string(public.hiding_bars(pg_temp.gid()), ','), true);
select public.choose_bar(pg_temp.gid(), split_part(current_setting('test.bars'), ',', 1), pg_temp.n(), pg_temp.seq());
reset role;
update public.games set round_started_at = now() - interval '31 minutes' where id = pg_temp.gid();
set local role authenticated;

reset role;
create function pg_temp.play(p uuid) returns jsonb language plpgsql as $$
begin
  perform pg_temp.hider();
  return public.play_card(pg_temp.gid(), p, pg_temp.n(), pg_temp.seq());
end;
$$;
create function pg_temp.eff(p uuid) returns public.card_effects language sql security definer as $$
  select * from public.card_effects where id = p;
$$;
create function pg_temp.g() returns public.games language sql security definer as $$
  select * from public.games where id = pg_temp.gid();
$$;
grant execute on all functions in schema pg_temp to authenticated;

-- ---------------------------------------------------------------- hiding timer

update public.games set round_started_at = now() - interval '10 minutes' where id = pg_temp.gid();
set local role authenticated;
select pg_temp.host();
select lives_ok($$ select pg_temp.ov('timer', '{"timer":"hiding","op":"add","seconds":-7200}') $$,
  'taking away more hiding time than is left works');
select is((select round_started_at + make_interval(secs => hiding_period_s) from pg_temp.g()), now(),
  'and seeking starts now, not in the past');
reset role;
update public.games set round_started_at = now() - interval '90 minutes', hiding_period_s = 1800 where id = pg_temp.gid();
set local role authenticated;
select pg_temp.host();
select public.settle_timers(pg_temp.gid(), pg_temp.n());
select throws_ok($$ select pg_temp.ov('timer', '{"timer":"hiding","op":"end"}') $$,
  'P0001', 'timer_not_running', 'ending the hiding period after seeking began is refused');
select is((select hiding_period_s from pg_temp.g()), 1800, 'so the hide clock keeps its start');

-- ---------------------------------------------------------------- missing params

select throws_ok($$ select pg_temp.ov('add_penalty', '{"cost":"shot"}') $$, 'P0001', null, 'a penalty needs a team');
select throws_ok($$ select pg_temp.ov('move_player', '{"user_id":"33333333-3333-3333-3333-333333333333"}') $$,
  'P0001', null, 'a move needs a team');
select throws_ok($$ select pg_temp.ov('timer', '{"timer":"hiding","op":"add"}') $$, 'P0001', null, 'adding time needs an amount');
select pg_temp.hider();
select lives_ok($$ select pg_temp.ov('give_card', '{"card_id":"brothel"}') $$, 'a card outside the deck can be given');
select pg_temp.host();
select throws_ok($$ select pg_temp.ov('move_player', '{"user_id":"22222222-2222-2222-2222-222222222222","team":"seekers"}') $$,
  'P0001', 'last_on_team', 'the last hider stays a hider');

-- ---------------------------------------------------------------- questions

select set_config('test.q', pg_temp.ask()::text, true);
select pg_temp.host();
select pg_temp.ov('timer', jsonb_build_object('timer', 'answer', 'op', 'pause', 'id', current_setting('test.q')));
select pg_temp.ov('set_answer', jsonb_build_object('question_id', current_setting('test.q'), 'answer', 'yes'));
select is((select payload -> 'drew' from pg_temp.last_event('question_answered')), 'true'::jsonb, 'answering an open question deals its reward');
select pg_temp.ov('set_answer', jsonb_build_object('question_id', current_setting('test.q'), 'answer', 'no'));
select is((select payload -> 'drew' from pg_temp.last_event('question_answered')), 'false'::jsonb, 'an edit deals nothing');
select pg_temp.seeker();
select public.set_question_shading(pg_temp.gid(), current_setting('test.q')::uuid, '{"mode":"none"}', pg_temp.n(), pg_temp.seq());
select pg_temp.host();
select pg_temp.ov('reopen_question', jsonb_build_object('question_id', current_setting('test.q'), 'deadline_s', 300));
select is((pg_temp.q(current_setting('test.q')::uuid)).manual_shading, null::jsonb, 'a reopened question drops its hand shading');
select lives_ok($$ select pg_temp.ov('timer', jsonb_build_object('timer', 'answer', 'op', 'add', 'seconds', 60, 'id', current_setting('test.q'))) $$,
  'and its new deadline is not held by the old pause');
select pg_temp.ov('void_answer', jsonb_build_object('question_id', current_setting('test.q')));

-- ---------------------------------------------------------------- curse waiting for the seekers' answer

reset role;
update public.game_cards set can_veto = true where game_id = pg_temp.gid() and card_id = 'prison';
select set_config('test.prison', pg_temp.to_hand('prison')::text, true);
set local role authenticated;
select set_config('test.pe', pg_temp.play(current_setting('test.prison')::uuid) ->> 'effect_id', true);
select pg_temp.host();
select throws_ok($$ select pg_temp.ov('timer', jsonb_build_object('timer', 'effect', 'op', 'pause', 'id', current_setting('test.pe'))) $$,
  'P0001', 'no_timer', 'a curse that has not started has no countdown');
select pg_temp.seeker();
select public.veto_curse(pg_temp.gid(), current_setting('test.prison')::uuid, pg_temp.n(), pg_temp.seq());
reset role;
select is((select lock_s from public.curse_vetoes where game_id = pg_temp.gid()), 0, 'a veto lock set to 0 is 0');
set local role authenticated;
select pg_temp.host();
select pg_temp.ov('cancel_veto', jsonb_build_object('instance_id', current_setting('test.prison')));
select is((pg_temp.eff(current_setting('test.pe')::uuid)).status, 'awaiting_seekers', 'cancelling its veto puts it back to waiting');
select is((select payload ->> 'effect_status' from pg_temp.last_event('veto_cancelled')), 'awaiting_seekers', 'and says so');
select pg_temp.seeker();
select lives_ok($$ select public.check_curse(pg_temp.gid(), current_setting('test.pe')::uuid, true, pg_temp.n(), pg_temp.seq()) $$,
  'the seekers can answer it');

-- ---------------------------------------------------------------- timed curses stop blocking

select pg_temp.host();
select pg_temp.ov('set_blocking', jsonb_build_object('effect_id', current_setting('test.pe'), 'blocks', true));
select throws_ok($$ select pg_temp.ask() $$, 'P0001', 'questions_blocked', 'a timed curse blocks while it runs');
reset role;
update public.card_effects set ends_at = now() - interval '1 second' where id = current_setting('test.pe')::uuid;
set local role authenticated;
select lives_ok($$ select pg_temp.ask() $$, 'and stops when its time is up');

-- ---------------------------------------------------------------- undo

select pg_temp.host();
select set_config('test.o1', pg_temp.ov('set_hand_limit', '{"limit":3}') ->> 'override_id', true);
select set_config('test.o2', pg_temp.ov('set_hand_limit', '{"limit":8}') ->> 'override_id', true);
select set_config('test.o3', pg_temp.ov('set_hand_limit', '{"limit":3}') ->> 'override_id', true);
select throws_ok($$ select pg_temp.ov('undo', jsonb_build_object('override_id', current_setting('test.o1'))) $$,
  'P0001', 'undo_conflict', 'a fix cannot be undone under later ones, even if the value reads the same');
select set_config('test.u', pg_temp.ov('undo', jsonb_build_object('override_id', current_setting('test.o3'))) ->> 'request_id', true);
select pg_temp.hider();
select lives_ok($$ select pg_temp.vote(current_setting('test.u')::uuid) $$, 'the latest one can');
select pg_temp.host();
select lives_ok($$ select pg_temp.ov('undo', jsonb_build_object('override_id', current_setting('test.o2'))) $$,
  'and then the one before it');
select pg_temp.hider();
select pg_temp.vote(((select payload from pg_temp.last_event('override_requested')) ->> 'request_id')::uuid, 'decline');
-- A chain: undo a fix, undo that, and undo that too.
select pg_temp.host();
create temp table chain (n int, id uuid);
grant all on chain to authenticated;
insert into chain values (0, (pg_temp.ov('freeze', '{"frozen":true}') ->> 'override_id')::uuid);
do $$
declare v_req uuid;
begin
  for i in 1..3 loop
    perform pg_temp.host();
    v_req := (pg_temp.ov('undo', jsonb_build_object('override_id', (select id from chain where n = i - 1))) ->> 'request_id')::uuid;
    perform pg_temp.hider();
    insert into chain values (i, (pg_temp.vote(v_req) ->> 'override_id')::uuid);
  end loop;
end $$;
reset role;
select is((select array_agg(o.undone_by is not null order by c.n) from chain c join public.game_overrides o using (id)),
  array[true, false, true, false], 'undoing the undo of an undo leaves the fix itself undone');
set local role authenticated;
select pg_temp.host();
select set_config('test.o5', pg_temp.ov('set_hand_limit', '{"limit":8}') ->> 'override_id', true);
select throws_ok($$ select pg_temp.ov('undo', jsonb_build_object('override_id', current_setting('test.o2'))) $$,
  'P0001', 'undo_conflict', 'nor under a later one that set the value it already had');
select is((select payload ->> 'hand_limit' from pg_temp.last_event('hand_limit_changed')), '8', 'the last limit phones hear is the current one');
select pg_temp.hider();
select set_config('test.o4', pg_temp.ov('draw_cards', '{"count":2,"pick":1}') ->> 'override_id', true);
reset role;
select set_config('test.pile', (select count(*) from public.card_instances where game_id = pg_temp.gid() and location = 'pile')::text, true);
set local role authenticated;
select set_config('test.u', pg_temp.ov('undo', jsonb_build_object('override_id', current_setting('test.o4'))) ->> 'request_id', true);
select pg_temp.host();
select pg_temp.vote(current_setting('test.u')::uuid);
reset role;
select is((select array[visibility::text, payload ->> 'pile_left'] from pg_temp.last_event('pile_counted')),
  array['hiders', (current_setting('test.pile')::int + 2)::text], 'undoing a draw tells the hiders, and only them, the new pile count');
select ok(not has_function_privilege('authenticated', 'public._undo_clashes(uuid)', 'execute'), 'the undo check is not callable by phones');
set local role authenticated;

-- ---------------------------------------------------------------- a reward card with no multiplier

reset role;
update public.game_cards set params = params - 'reward_multiplier'
 where game_id = pg_temp.gid() and card_id = 'double_next_rewards';
set local role authenticated;
select pg_temp.hider();
select pg_temp.ov('give_card', '{"card_id":"double_next_rewards"}');
reset role;
select set_config('test.mod', (select id::text from public.card_instances
  where game_id = pg_temp.gid() and card_id = 'double_next_rewards' and location = 'hand' limit 1), true);
set local role authenticated;
select public.play_card(pg_temp.gid(), current_setting('test.mod')::uuid, pg_temp.n(), pg_temp.seq());
select is((select payload ->> 'reward_multiplier' from pg_temp.last_event('card_played')), '2', 'plays as x2, as the editor says');

-- ---------------------------------------------------------------- requests close with the round

select pg_temp.host();
select pg_temp.ov('give_card', '{}');
reset role;
select is((select resolution from public.override_requests where game_id = pg_temp.gid() and resolved_at is null), null, 'the request is open');
set local role authenticated;
select pg_temp.seeker();
select public.found_hider(pg_temp.gid(), pg_temp.n(), pg_temp.seq());
reset role;
select is((select array_agg(distinct resolution) from public.override_requests where game_id = pg_temp.gid() and kind = 'give_card'), array['round_over'],
  'an open request closes when the round ends');
select is((select array[visibility::text, coalesce(actor_id::text, 'none'), jsonb_array_length(payload -> 'request_ids')::text]
  from pg_temp.last_event('requests_closed')), array['all', 'none', '1'], 'in one public event with no actor');

select * from finish();
rollback;

-- A question still open when its round stops is closed with it
-- (20261228090000_close_questions_at_round_end.sql), so the next round can ask again.
-- Players: H = host (seeker), A = hider, S = seeker.

begin;
create extension if not exists pgtap with schema extensions;
set search_path = public, extensions;

select plan(9);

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
create function pg_temp.uid(n int) returns uuid language sql as $$
  select ('ffffffff-0000-0000-0000-' || lpad(n::text, 12, '0'))::uuid
$$;
create function pg_temp.host() returns void language sql as $$
  select pg_temp.as_user('11111111-1111-1111-1111-111111111111');
$$;
create function pg_temp.amy() returns void language sql as $$
  select pg_temp.as_user('22222222-2222-2222-2222-222222222222');
$$;
create function pg_temp.sam() returns void language sql as $$
  select pg_temp.as_user('33333333-3333-3333-3333-333333333333');
$$;
create function pg_temp.team(p uuid) returns text language sql security definer as $$
  select team::text from public.players where game_id = pg_temp.gid() and user_id = p;
$$;
create function pg_temp.status() returns text language sql security definer as $$
  select status::text from public.games where id = pg_temp.gid();
$$;
create function pg_temp.last_event(p_type text) returns public.events language sql security definer as $$
  select * from public.events where game_id = pg_temp.gid() and type = p_type order by seq desc limit 1;
$$;
create function pg_temp.fix(p_kind text, p_params jsonb, n int) returns jsonb language plpgsql as $$
begin
  perform pg_temp.host();
  return public.host_override(pg_temp.gid(), p_kind, p_params, 'test', pg_temp.uid(n), pg_temp.seq());
end;
$$;
grant execute on all functions in schema pg_temp to authenticated;

-- ---------------------------------------------------------------- setup

select pg_temp.host();
set local role authenticated;
select set_config('test.game_id',
  public.create_game('Host', pg_temp.uid(1), 'brisbane', '{"hiding_period_s":1800,"hand_limit":6,
    "deck":{"bonus_red":10,"veto":2}}'::jsonb) ->> 'game_id', true);
select set_config('test.code', (select code from public.games where id = pg_temp.gid()), true);
select pg_temp.amy();
select public.join_game(current_setting('test.code'), 'Amy', pg_temp.uid(2));
select public.set_team(pg_temp.gid(), 'hiders', pg_temp.uid(3));
select pg_temp.sam();
select public.join_game(current_setting('test.code'), 'Sam', pg_temp.uid(4));
select public.set_team(pg_temp.gid(), 'seekers', pg_temp.uid(5));
select pg_temp.host();
select public.set_team(pg_temp.gid(), 'seekers', pg_temp.uid(6));
select public.set_play_area(pg_temp.gid(), current_setting('test.area_id')::uuid, pg_temp.uid(7), pg_temp.seq());
select public.start_game(pg_temp.gid(), pg_temp.uid(8), pg_temp.seq());

reset role;
update public.games set round_started_at = now() - interval '70 minutes' where id = pg_temp.gid();
insert into public.hider_bars (game_id, round, venue_id, venue_name, geom, chosen_by)
values (pg_temp.gid(), 1, 'test:bar', 'Test Bar', extensions.st_setsrid(extensions.st_makepoint(153.025, -27.47), 4326),
        '22222222-2222-2222-2222-222222222222');
set local role authenticated;

select pg_temp.sam();
select lives_ok($$ select public.ask_question(pg_temp.gid(), 'radar', '1km', '{"center":[153.025,-27.47]}',
  pg_temp.uid(20), pg_temp.seq()) $$, 'a question in round 1');
select lives_ok($$ select public.found_hider(pg_temp.gid(), pg_temp.uid(21), pg_temp.seq()) $$,
  'found while it is still open');

reset role;
select is((select closed_by from public.questions where game_id = pg_temp.gid() and round = 1), 'round_over',
  'the open question is closed with the round');
select ok((select answered_at is not null and answer is null from public.questions where game_id = pg_temp.gid() and round = 1),
  'closed, with no answer');
select is((select array[visibility::text, (actor_id is null)::text, payload ->> 'reason']
             from pg_temp.last_event('questions_closed')), array['all', 'true', 'round_over'],
  'public questions_closed, no actor');
select ok((select seq < (pg_temp.last_event('round_ended')).seq from pg_temp.last_event('questions_closed')),
  'logged before round_ended');
set local role authenticated;

-- Round 2: Host and Sam hide, Amy seeks.
select pg_temp.host();
select lives_ok($$ select public.start_next_round(pg_temp.gid(), pg_temp.uid(22), pg_temp.seq()) $$, 'round 2 starts');
reset role;
update public.games set round_started_at = now() - interval '70 minutes' where id = pg_temp.gid();
set local role authenticated;
select pg_temp.amy();
select lives_ok($$ select public.ask_question(pg_temp.gid(), 'radar', '1km', '{"center":[153.025,-27.47]}',
  pg_temp.uid(23), pg_temp.seq()) $$, 'the next round''s seekers can ask');

-- end_game stops a running round too.
select pg_temp.host();
select public.end_game(pg_temp.gid(), pg_temp.uid(24), pg_temp.seq());
reset role;
select is((select closed_by from public.questions where game_id = pg_temp.gid() and round = 2), 'round_over',
  'ending the game closes the open question');

select * from finish();
rollback;

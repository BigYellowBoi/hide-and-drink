-- Minefield and Randomize (20261229090000_audit_fixes.sql): a Randomize that lands on the mined
-- question sets the mine off; a banned question can't be mined.
-- Bonus), optional first steps (Equivalent Exchange), Minefield, Happy Hour, Plagued World,
-- Prosperous Home, Time Bank, Rewind.
-- Players: H = host (seeker), A = hider, S = seeker.

begin;
create extension if not exists pgtap with schema extensions;
set search_path = public, extensions;

select plan(6);

insert into auth.users (id) values
  ('11111111-1111-1111-1111-111111111111'),
  ('22222222-2222-2222-2222-222222222222'),
  ('33333333-3333-3333-3333-333333333333');

-- The cards as the migration leaves them (they were made in the app, so tests add them).
insert into public.cards (id, name, category_id, behaviour, body, params, cast_cost, can_veto, default_copies) values
  ('t_brothel', 'Curse of Brothel', 'curse', 'until_cleared', 'Shots per 2 people in the call.',
   '{"proof": "photo", "hider_proof": "photo", "blocks_questions": true,
     "hider_count": {"prompt": "People in the call?", "per": 2, "unit": "shot"}}', 'free', false, 1),
  ('t_exchange', 'Curse of Equivalent Exchange', 'curse', 'until_cleared', 'Drink as much as you can.',
   '{"proof": "video", "blocks_questions": true, "hider_proof": "photo", "hider_proof_optional": true,
     "hider_count": {"prompt": "Standard drinks?", "per": 1, "unit": "standard drink", "time_s": 300}}', 'free', true, 1),
  ('t_mine', 'Curse of Minefield', 'curse', 'until_cleared', 'A mine.',
   '{"mine": true, "proof": "photo"}', 'free', true, 1),
  ('t_happy', 'Curse of Happy Hour', 'curse', 'timed', 'A drink per question.',
   '{"duration_s": 1200, "drink_per_question": "drink"}', 'free', true, 1),
  ('t_plague', 'Curse of Plagued World', 'curse', 'timed', 'No questions near the last.',
   '{"duration_s": 1800, "plague_radius_m": 250}', 'free', true, 1),
  ('t_home', 'Curse of Prosperous Home', 'curse', 'text', 'Bigger zone.',
   '{"zone_radius_multiplier": 1.5}', 'free', false, 1),
  ('t_bank', 'Curse of Time Bank', 'curse', 'text', 'Discard time bonuses.',
   '{"bank_time_bonuses": {"minutes_per": 4, "unit": "drink"}}', 'free', true, 1),
  ('t_rewind', 'Curse of Rewind', 'curse', 'until_cleared', 'Same place.',
   '{"blocks_questions": true, "self_clear": true}', 'free', true, 1),
  ('t_beer', 'Beer Bonus', 'drink', 'text', 'Drink for cards.',
   '{"hider_count": {"prompt": "Drinks?", "per": 1, "unit": "card", "time_s": 300, "reward": "extra_draw"}}', null, null, 1);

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
  select ('eeeeeeee-0000-0000-0000-' || lpad(n::text, 12, '0'))::uuid
$$;
create function pg_temp.hider() returns void language sql as $$
  select pg_temp.as_user('22222222-2222-2222-2222-222222222222');
$$;
create function pg_temp.seeker() returns void language sql as $$
  select pg_temp.as_user('33333333-3333-3333-3333-333333333333');
$$;
-- Ask a question from a point (lng, lat).
create function pg_temp.ask(p_type text, p_option text, p_lng float8, p_lat float8, n int) returns jsonb language plpgsql as $$
begin
  perform pg_temp.seeker();
  return public.ask_question(pg_temp.gid(), p_type, p_option,
    jsonb_build_object('center', jsonb_build_array(p_lng, p_lat), 'here', jsonb_build_array(p_lng, p_lat)),
    pg_temp.uid(n), pg_temp.seq());
end;
$$;
create function pg_temp.pending() returns uuid language sql security definer as $$
  select id from public.questions where game_id = pg_temp.gid() and answered_at is null;
$$;
create function pg_temp.answer(n int, p_answer text default 'yes') returns jsonb language plpgsql as $$
begin
  perform pg_temp.hider();
  return public.answer_question(pg_temp.gid(),
    pg_temp.pending(), p_answer, pg_temp.uid(n), pg_temp.seq());
end;
$$;
create function pg_temp.to_hand(p_card text) returns uuid language sql as $$
  update public.card_instances set location = 'hand'
   where id = (select id from public.card_instances
                where game_id = pg_temp.gid() and card_id = p_card and location <> 'played' and location <> 'hand'
                order by pile_pos limit 1)
  returning id;
$$;
create function pg_temp.play(p uuid, p_choice jsonb, n int) returns jsonb language plpgsql as $$
begin
  perform pg_temp.hider();
  return public.play_card(pg_temp.gid(), p, pg_temp.uid(n), pg_temp.seq(), p_choice);
end;
$$;
create function pg_temp.count(p uuid, p_count int, n int) returns jsonb language plpgsql as $$
begin
  perform pg_temp.hider();
  return public.set_card_count(pg_temp.gid(), p, p_count, pg_temp.uid(n), pg_temp.seq());
end;
$$;
create function pg_temp.clear(p uuid, n int) returns jsonb language plpgsql as $$
begin
  perform pg_temp.seeker();
  return public.clear_effect(pg_temp.gid(), p, pg_temp.uid(n), pg_temp.seq());
end;
$$;
create function pg_temp.effect(p uuid) returns uuid language sql security definer as $$
  select id from public.card_effects where instance_id = p;
$$;
create function pg_temp.last_event(p_type text) returns public.events language sql as $$
  select * from public.events where game_id = pg_temp.gid() and type = p_type order by seq desc limit 1;
$$;
grant execute on all functions in schema pg_temp to authenticated;


-- ---------------------------------------------------------------- setup

select pg_temp.as_user('11111111-1111-1111-1111-111111111111');
set local role authenticated;
select set_config('test.game_id',
  public.create_game('Host', pg_temp.uid(1), 'brisbane', '{"hiding_period_s":1800,"hand_limit":20,
    "deck":{"t_mine":1,"randomize":2,"bonus_red":3}}'::jsonb) ->> 'game_id', true);
select set_config('test.code', (select code from public.games where id = pg_temp.gid()), true);
select pg_temp.hider();
select public.join_game(current_setting('test.code'), 'Amy', pg_temp.uid(2));
select public.set_team(pg_temp.gid(), 'hiders', pg_temp.uid(3));
select pg_temp.seeker();
select public.join_game(current_setting('test.code'), 'Sam', pg_temp.uid(4));
select public.set_team(pg_temp.gid(), 'seekers', pg_temp.uid(5));
select pg_temp.as_user('11111111-1111-1111-1111-111111111111');
select public.set_team(pg_temp.gid(), 'seekers', pg_temp.uid(6));
select public.set_play_area(pg_temp.gid(), current_setting('test.area_id')::uuid, pg_temp.uid(7), pg_temp.seq());
select public.start_game(pg_temp.gid(), pg_temp.uid(8), pg_temp.seq());
select pg_temp.hider();
select public.choose_bar(pg_temp.gid(), split_part(array_to_string(public.hiding_bars(pg_temp.gid()), ','), ',', 1),
  pg_temp.uid(9), pg_temp.seq());

reset role;
update public.games set round_started_at = now() - interval '31 minutes' where id = pg_temp.gid();
select set_config('test.mine', pg_temp.to_hand('t_mine')::text, true);
select set_config('test.rand', pg_temp.to_hand('randomize')::text, true);
select set_config('test.lng', (select extensions.st_x(geom)::text from public.hider_bars where game_id = pg_temp.gid()), true);
select set_config('test.lat', (select extensions.st_y(geom)::text from public.hider_bars where game_id = pg_temp.gid()), true);
-- Only two radar options this test, so Randomize has one place to go: the mined one.
update public.question_types set options = (select jsonb_agg(o) from jsonb_array_elements(options) o
                                              where o ->> 'id' in ('1km', '2km'))
 where city = 'brisbane' and type = 'radar';
insert into public.question_bans (game_id, round, type, option_id, instance_id)
select pg_temp.gid(), 1, 'matching', o ->> 'id', current_setting('test.rand')::uuid
  from public.question_types, jsonb_array_elements(options) o where city = 'brisbane' and type = 'matching' limit 1;
select set_config('test.banned', (select option_id from public.question_bans where game_id = pg_temp.gid() limit 1), true);
set local role authenticated;

-- ---------------------------------------------------------------- tests

select throws_ok(format($$ select pg_temp.play(%L, %L, 10) $$, current_setting('test.mine'),
    jsonb_build_object('mine', jsonb_build_object('type', 'matching', 'option_id',
      current_setting('test.banned')))),
  'P0001', 'invalid_choice', 'a banned question can''t be mined');
select lives_ok(format($$ select pg_temp.play(%L, '{"mine":{"type":"radar","option_id":"2km"}}', 11) $$, current_setting('test.mine')),
  'hider mines radar 2 km');
select lives_ok($$ select pg_temp.ask('radar', '1km', current_setting('test.lng')::float8, current_setting('test.lat')::float8, 12) $$,
  'seekers ask radar 1 km');
select lives_ok(format($$ select pg_temp.play(%L, null, 13) $$, current_setting('test.rand')),
  'hider randomizes it (onto the mined 2 km)');
reset role;
select is((select array[type, option_id, closed_by] from public.questions where game_id = pg_temp.gid() and closed_by is distinct from 'randomize'),
  array['radar', '2km', 'veto'], 'the randomized question is the mined one, vetoed by the mine');
select is((select array[(triggered_at is not null)::text, payload_ok::text] from public.question_mines,
            lateral (select exists (select 1 from public.events where game_id = pg_temp.gid() and type = 'mine_triggered'
                                      and payload ->> 'randomized' = 'true') as payload_ok) x
            where game_id = pg_temp.gid()),
  array['true', 'true'], 'the mine went off (public mine_triggered)');

select * from finish();
rollback;

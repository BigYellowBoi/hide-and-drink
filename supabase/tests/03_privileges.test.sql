-- Guard: clients may only call functions on this allow-list. If you add a client action,
-- grant it in its migration AND add it here. Anything else (helpers, triggers) must stay
-- locked, because Postgres grants EXECUTE to PUBLIC on new functions by default.

begin;
create extension if not exists pgtap with schema extensions;
set search_path = public, extensions;

select plan(3);

select is(
  array(
    select p.proname::text
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and has_function_privilege('anon', p.oid, 'execute')
    order by 1
  ),
  array[]::text[],
  'no public function is callable by signed-out (anon) clients'
);

select is(
  array(
    select p.proname::text
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and has_function_privilege('authenticated', p.oid, 'execute')
    order by 1
  ),
  array[
    'add_venue', 'answer_question', 'answer_trivia', 'ask_question', 'can_join_topic', 'can_read_drink_photo', 'can_read_question_photo', 'can_see', 'can_see_seeker_position',
    'can_upload_drink_photo', 'can_upload_question_photo', 'can_use_presence',
    'check_curse', 'choose_bar', 'clear_effect', 'confirm_clear', 'create_game', 'delete_deck_preset', 'delete_game', 'delete_play_area', 'delete_push_subscription', 'dev_draw_cards', 'end_game', 'end_stale_games', 'force_clear_trivia', 'found_hider', 'get_city_pack', 'get_replay', 'hiding_bars', 'host_override',
    'is_admin', 'is_player', 'join_game', 'keep_cards', 'leave_game', 'list_past_games', 'mark_trivia', 'media_usage',
    'my_team', 'play_card', 'remove_player', 'report_picking', 'report_position', 'report_track', 'roll_dice', 'save_card', 'save_category', 'save_deck_preset', 'save_play_area', 'save_push_subscription', 'server_time',
    'set_card_active', 'set_card_count', 'set_category_active', 'set_deck', 'set_play_area', 'set_question_shading', 'set_team', 'set_trivia', 'set_venue_hidden', 'settle_timers', 'skip_hiding', 'spin_wheel', 'start_followup', 'start_game', 'start_next_round', 'submit_drink_proof', 'topic_for',
    'update_config', 'veto_curse'
  ],
  'signed-in clients can call only the allow-listed functions'
);

select is(
  (select array_agg(distinct c.relname::text) from pg_class c, unnest(array['anon', 'authenticated']) r, unnest(array['INSERT', 'UPDATE', 'DELETE', 'TRUNCATE']) p
    where c.relnamespace = 'public'::regnamespace and c.relkind in ('r', 'p') and has_table_privilege(r, c.oid, p)
      and not exists (select 1 from pg_depend d where d.objid = c.oid and d.deptype = 'e')),
  null, 'phones have no write privilege on any table');

select * from finish();
rollback;

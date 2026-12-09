-- A question still open when its round stops (Found, redo_round, end_game) is closed with
-- it: closed_by 'round_over'. Before, it stayed open for good, so the next round's
-- ask_question (and every other "one question at a time" check, which look at the whole
-- game) refused question_pending, and phones showed no question to answer or void: the
-- game was stuck. Same trigger shape as games_reveal_hider_venues
-- (20261206090000_custom_venues.sql). Public questions_closed, no actor: the round ended.

alter table public.questions drop constraint questions_closed_by_check;
alter table public.questions add constraint questions_closed_by_check
  check (closed_by in ('veto', 'randomize', 'void', 'round_over'));

create function public._close_round_questions()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_ids jsonb;
begin
  with q as (
    update public.questions set answered_at = now(), closed_by = 'round_over'
     where game_id = old.id and round = old.round and answered_at is null
    returning id, asked_at
  )
  select jsonb_agg(q.id order by q.asked_at) into v_ids from q;

  if v_ids is not null then
    perform public._append_event(old.id, 'questions_closed',
      jsonb_build_object('round', old.round, 'question_ids', v_ids, 'reason', 'round_over'), 'all', null);
  end if;
  return null;
end;
$$;

create trigger games_close_round_questions
after update of status, round on public.games
for each row
when (old.status in ('hiding', 'seeking')
      and (new.status not in ('hiding', 'seeking') or new.round is distinct from old.round))
execute function public._close_round_questions();

-- Games already stuck: close questions left open by a round that has stopped.
update public.questions q
   set answered_at = now(), closed_by = 'round_over'
  from public.games g
 where g.id = q.game_id and q.answered_at is null
   and (q.round < g.round or g.status not in ('hiding', 'seeking'));

revoke execute on function public._close_round_questions() from public, anon, authenticated;

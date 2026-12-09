-- Drinks still owed when their round stops (Found, redo_round, end_game) are closed with it:
-- resolution 'round_over' (bug 2 of the audit). Before, they stayed open for good: phones
-- start each round's card state afresh, so nobody saw them again, while the server still
-- let photos be uploaded to them; and as `team` names a side, not people, a hiders' drink
-- from round 1 would belong to round 2's hiders (the other people) after the team swap.
-- One `drinks_closed` event per audience, as private as the drink_due/proof_due that
-- opened each proof, no actor: the round ended. Same trigger shape as
-- games_close_round_questions (20261228090000_close_questions_at_round_end.sql).

alter table public.drink_proofs drop constraint drink_proofs_resolution_check;
alter table public.drink_proofs add constraint drink_proofs_resolution_check
  check (resolution in ('cancelled', 'waived', 'round_over'));

create function public._close_round_drinks()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  r record;
begin
  for r in
    with closed as (
      update public.drink_proofs
         set resolution = 'round_over', proved_at = now()
       where game_id = old.id and round = old.round and proved_at is null
      returning id, created_at
    )
    select coalesce((select e.visibility from public.events e
                      where e.game_id = old.id and e.type in ('drink_due', 'proof_due')
                        and e.payload ->> 'proof_id' = c.id::text
                      order by e.seq desc limit 1), 'all') as visibility,
           jsonb_agg(c.id order by c.created_at) as ids
      from closed c
     group by 1
     order by 1
  loop
    perform public._append_event(old.id, 'drinks_closed',
      jsonb_build_object('round', old.round, 'proof_ids', r.ids, 'reason', 'round_over'), r.visibility, null);
  end loop;
  return null;
end;
$$;

create trigger games_close_round_drinks
after update of status, round on public.games
for each row
when (old.status in ('hiding', 'seeking')
      and (new.status not in ('hiding', 'seeking') or new.round is distinct from old.round))
execute function public._close_round_drinks();

-- Drinks left open by rounds that have already stopped.
update public.drink_proofs d
   set resolution = 'round_over', proved_at = now()
  from public.games g
 where g.id = d.game_id and d.proved_at is null
   and (d.round < g.round or g.status not in ('hiding', 'seeking'));

revoke execute on function public._close_round_drinks() from public, anon, authenticated;

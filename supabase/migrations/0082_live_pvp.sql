-- Live friend battles (PvP over a socket). Builds on 0080 and 0081.
--
-- One friend challenges another; the battle starts only when the other accepts. Then both play their
-- own turns live: each picks a card, and once both cards for a turn are in, both apps work out the same
-- turn from the same seed (fico utils/live-pvp.ts). Supabase Realtime pushes the changes to the two
-- players (row level security decides who hears what), so nothing polls.
--
-- Each side's level and four cards are copied from its pet card when the challenge is sent and when it
-- is accepted, so neither can change them mid-battle. Still nothing about money.

create table if not exists public.pvp_matches (
  id uuid primary key default gen_random_uuid(),
  challenger_id uuid not null references public.profiles(id) on delete cascade,
  defender_id uuid not null references public.profiles(id) on delete cascade,
  status text not null default 'pending' check (status in ('pending', 'accepted', 'declined', 'cancelled', 'done')),
  -- {"name","look","wearing","level","hand","username"} for each side
  challenger_pet jsonb not null,
  defender_pet jsonb,
  winner_id uuid references public.profiles(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (challenger_id <> defender_id)
);

create index if not exists pvp_matches_defender_idx on public.pvp_matches (defender_id, created_at desc);
create index if not exists pvp_matches_challenger_idx on public.pvp_matches (challenger_id, created_at desc);

drop trigger if exists set_pvp_matches_updated_at on public.pvp_matches;
create trigger set_pvp_matches_updated_at
  before update on public.pvp_matches
  for each row execute function public.set_updated_at();

create table if not exists public.pvp_moves (
  match_id uuid not null references public.pvp_matches(id) on delete cascade,
  player_id uuid not null references public.profiles(id) on delete cascade,
  turn integer not null check (turn between 1 and 60),
  card text not null check (length(card) <= 20),
  created_at timestamptz not null default now(),
  primary key (match_id, player_id, turn)
);

alter table public.pvp_matches enable row level security;
alter table public.pvp_moves enable row level security;

-- The two players read their own battle; every change goes through the functions below.
drop policy if exists pvp_matches_select_players on public.pvp_matches;
create policy pvp_matches_select_players on public.pvp_matches
  for select using ((challenger_id = auth.uid() or defender_id = auth.uid()) and public.profile_is_active());

-- A friend's card for a turn stays hidden until I have picked mine for that turn, so nobody can
-- peek. (A helper function, because a policy on pvp_moves can't read pvp_moves itself.)
create or replace function public.pvp_can_see_move(p_match uuid, p_player uuid, p_turn integer)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.pvp_matches m
    where m.id = p_match and (m.challenger_id = auth.uid() or m.defender_id = auth.uid())
  ) and (
    p_player = auth.uid()
    or exists (select 1 from public.pvp_moves x where x.match_id = p_match and x.turn = p_turn and x.player_id = auth.uid())
  )
$$;
revoke all on function public.pvp_can_see_move(uuid, uuid, integer) from public, anon;
grant execute on function public.pvp_can_see_move(uuid, uuid, integer) to authenticated;

drop policy if exists pvp_moves_select_players on public.pvp_moves;
create policy pvp_moves_select_players on public.pvp_moves
  for select using (public.pvp_can_see_move(match_id, player_id, turn) and public.profile_is_active());

do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and tablename = 'pvp_matches') then
      alter publication supabase_realtime add table public.pvp_matches;
    end if;
    if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and tablename = 'pvp_moves') then
      alter publication supabase_realtime add table public.pvp_moves;
    end if;
  end if;
end;
$$;

-- A side of the battle as it is now on that person's pet card.
create or replace function public.pvp_pet(person uuid)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select jsonb_build_object(
    'username', p.username,
    'name', coalesce(c.pet_name, ''),
    'look', coalesce(c.look, 'egg'),
    'wearing', to_jsonb(coalesce(c.wearing, '{}')),
    'level', coalesce(c.level, 1),
    'hand', to_jsonb(coalesce(c.hand, '{}'))
  )
  from public.profiles p
  left join public.pet_cards c on c.owner_id = p.id
  where p.id = person
$$;

-- Challenge a friend. A challenge waits 2 minutes for an answer; only one at a time per pair.
create or replace function public.pvp_challenge(friendship uuid)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  them uuid;
  match uuid;
begin
  if me is null or not public.profile_is_active() then
    raise exception 'not signed in' using errcode = '42501';
  end if;
  select case when f.requester_id = me then f.addressee_id else f.requester_id end into them
  from public.friendships f
  where f.id = friendship and f.status = 'accepted' and (f.requester_id = me or f.addressee_id = me);
  if them is null then
    raise exception 'not friends' using errcode = 'P0001';
  end if;
  -- Old unanswered challenges and battles nobody finished stop counting.
  update public.pvp_matches set status = 'cancelled'
  where status = 'pending' and created_at < now() - interval '2 minutes'
    and (challenger_id in (me, them) or defender_id in (me, them));
  update public.pvp_matches set status = 'cancelled'
  where status = 'accepted' and updated_at < now() - interval '30 minutes'
    and (challenger_id in (me, them) or defender_id in (me, them));
  if exists (select 1 from public.pvp_matches
             where status = 'pending'
               and ((challenger_id = me and defender_id = them) or (challenger_id = them and defender_id = me))) then
    raise exception 'a challenge is already waiting' using errcode = 'P0001';
  end if;
  insert into public.pvp_matches (challenger_id, defender_id, challenger_pet)
  values (me, them, public.pvp_pet(me))
  returning id into match;
  return match;
end;
$$;

-- Accept or decline a challenge sent to me (within its 2 minutes).
create or replace function public.pvp_respond(match uuid, accept boolean)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  row_ public.pvp_matches;
begin
  if me is null or not public.profile_is_active() then
    raise exception 'not signed in' using errcode = '42501';
  end if;
  select * into row_ from public.pvp_matches where id = match and defender_id = me for update;
  if not found then return 'not_found'; end if;
  if row_.status <> 'pending' then return row_.status; end if;
  if row_.created_at < now() - interval '2 minutes' then
    update public.pvp_matches set status = 'cancelled' where id = match;
    return 'cancelled';
  end if;
  if accept then
    update public.pvp_matches set status = 'accepted', defender_pet = public.pvp_pet(me) where id = match;
    return 'accepted';
  end if;
  update public.pvp_matches set status = 'declined' where id = match;
  return 'declined';
end;
$$;

-- Take back a challenge, or leave a battle. Leaving a started battle gives the other player the win.
create or replace function public.pvp_leave(match uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  row_ public.pvp_matches;
  other uuid;
begin
  if me is null or not public.profile_is_active() then
    raise exception 'not signed in' using errcode = '42501';
  end if;
  select * into row_ from public.pvp_matches
  where id = match and (challenger_id = me or defender_id = me) for update;
  if not found then return; end if;
  other := case when row_.challenger_id = me then row_.defender_id else row_.challenger_id end;
  if row_.status = 'pending' and row_.challenger_id = me then
    update public.pvp_matches set status = 'cancelled' where id = match;
  elsif row_.status = 'accepted' then
    update public.pvp_matches set status = 'done', winner_id = other where id = match;
    insert into public.duels (challenger_id, defender_id, challenger_won)
    values (row_.challenger_id, row_.defender_id, other = row_.challenger_id);
  end if;
end;
$$;

-- Play a card for a turn. The card must be in my hand for this battle ('flap' is always allowed), and
-- a turn can only be played once the one before it has both cards.
create or replace function public.pvp_move(match uuid, turn integer, card text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  row_ public.pvp_matches;
  hand jsonb;
begin
  if me is null or not public.profile_is_active() then
    raise exception 'not signed in' using errcode = '42501';
  end if;
  select * into row_ from public.pvp_matches where id = match and (challenger_id = me or defender_id = me);
  if not found or row_.status <> 'accepted' then
    raise exception 'battle not on' using errcode = 'P0001';
  end if;
  hand := case when row_.challenger_id = me then row_.challenger_pet else row_.defender_pet end -> 'hand';
  if card <> 'flap' and not (coalesce(hand, '[]'::jsonb) ? card)
     and not (jsonb_array_length(coalesce(hand, '[]'::jsonb)) = 0 and card in ('peck', 'coin', 'umbrella', 'merienda')) then
    raise exception 'card not in hand' using errcode = 'P0001';
  end if;
  if turn > 1 and (select count(*) from public.pvp_moves m where m.match_id = match and m.turn = pvp_move.turn - 1) < 2 then
    raise exception 'turn not open yet' using errcode = 'P0001';
  end if;
  insert into public.pvp_moves (match_id, player_id, turn, card) values (match, me, turn, card)
  on conflict do nothing;
  update public.pvp_matches set updated_at = now() where id = match;
end;
$$;

-- The battle is over: both apps worked it out the same way; the first to report it records it.
-- winner null means a draw. A player can also claim the win when the other has gone quiet for
-- 45 seconds on a turn (closed the app); the app only offers that after the wait.
create or replace function public.pvp_finish(match uuid, winner uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  row_ public.pvp_matches;
begin
  if me is null or not public.profile_is_active() then
    raise exception 'not signed in' using errcode = '42501';
  end if;
  select * into row_ from public.pvp_matches where id = match and (challenger_id = me or defender_id = me) for update;
  if not found or row_.status <> 'accepted' then return; end if;
  if winner is not null and winner not in (row_.challenger_id, row_.defender_id) then
    raise exception 'not a player' using errcode = 'P0001';
  end if;
  update public.pvp_matches set status = 'done', winner_id = winner where id = match;
  if winner is not null then
    insert into public.duels (challenger_id, defender_id, challenger_won)
    values (row_.challenger_id, row_.defender_id, winner = row_.challenger_id);
  end if;
end;
$$;

revoke all on function public.pvp_pet(uuid) from public, anon, authenticated;
revoke all on function public.pvp_challenge(uuid) from public, anon;
revoke all on function public.pvp_respond(uuid, boolean) from public, anon;
revoke all on function public.pvp_leave(uuid) from public, anon;
revoke all on function public.pvp_move(uuid, integer, text) from public, anon;
revoke all on function public.pvp_finish(uuid, uuid) from public, anon;
grant execute on function public.pvp_challenge(uuid) to authenticated;
grant execute on function public.pvp_respond(uuid, boolean) to authenticated;
grant execute on function public.pvp_leave(uuid) to authenticated;
grant execute on function public.pvp_move(uuid, integer, text) to authenticated;
grant execute on function public.pvp_finish(uuid, uuid) to authenticated;

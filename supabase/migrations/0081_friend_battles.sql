-- Friend battles (PvP). Builds on 0080 (friends and referrals); run that first.
--
-- A friend doesn't need to be online: you fight their pet as it is on their pet card, with its level
-- and the four cards they picked (the app plays their side, fico utils/pvp.ts). So the pet card gains
-- the card ids, and each finished battle is recorded so both friends see the score between them.
-- Still nothing about money: card ids, levels and who won.

alter table public.pet_cards
  add column if not exists hand text[] not null default '{}' check (cardinality(hand) <= 4);

create table if not exists public.duels (
  id uuid primary key default gen_random_uuid(),
  challenger_id uuid not null references public.profiles(id) on delete cascade,
  defender_id uuid not null references public.profiles(id) on delete cascade,
  challenger_won boolean not null,
  created_at timestamptz not null default now(),
  check (challenger_id <> defender_id)
);

create index if not exists duels_challenger_idx on public.duels (challenger_id, created_at desc);
create index if not exists duels_defender_idx on public.duels (defender_id, created_at desc);

alter table public.duels enable row level security;

-- Read your own battles; they are only written through social_record_duel.
drop policy if exists duels_select_own on public.duels;
create policy duels_select_own on public.duels
  for select using ((challenger_id = auth.uid() or defender_id = auth.uid()) and public.profile_is_active());

-- Record a finished battle against a friend. Only between accepted friends, and at most 30 a day per
-- pair, so the score stays meaningful.
create or replace function public.social_record_duel(friendship uuid, won boolean)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  them uuid;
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
  if (select count(*) from public.duels
      where challenger_id = me and defender_id = them and created_at > now() - interval '1 day') >= 30 then
    raise exception 'too many battles today' using errcode = 'P0001';
  end if;
  insert into public.duels (challenger_id, defender_id, challenger_won) values (me, them, won);
end;
$$;

-- social_friends now also returns the friend's cards and the score between you. Its columns change,
-- so it is dropped and made again.
drop function if exists public.social_friends();
create function public.social_friends()
returns table (
  friendship_id uuid,
  kind text,            -- 'friend' | 'incoming' | 'outgoing'
  username text,
  pet_name text,
  look text,
  wearing text[],
  level integer,
  streak integer,
  best_streak integer,
  card_updated_at timestamptz,
  since timestamptz,
  hand text[],
  my_wins integer,      -- battles between you two that you won, whoever started them
  their_wins integer
)
language sql
stable
security definer
set search_path = public
as $$
  select
    f.id,
    case when f.status = 'accepted' then 'friend' when f.addressee_id = auth.uid() then 'incoming' else 'outgoing' end,
    p.username,
    coalesce(c.pet_name, ''),
    case when f.status = 'accepted' then coalesce(c.look, 'egg') end,
    case when f.status = 'accepted' then coalesce(c.wearing, '{}') end,
    case when f.status = 'accepted' then coalesce(c.level, 1) end,
    case when f.status = 'accepted' then coalesce(c.streak, 0) end,
    case when f.status = 'accepted' then coalesce(c.best_streak, 0) end,
    case when f.status = 'accepted' then c.updated_at end,
    coalesce(f.accepted_at, f.created_at),
    case when f.status = 'accepted' then coalesce(c.hand, '{}') end,
    (select count(*)::int from public.duels d
      where (d.challenger_id = auth.uid() and d.defender_id = p.id and d.challenger_won)
         or (d.challenger_id = p.id and d.defender_id = auth.uid() and not d.challenger_won)),
    (select count(*)::int from public.duels d
      where (d.challenger_id = p.id and d.defender_id = auth.uid() and d.challenger_won)
         or (d.challenger_id = auth.uid() and d.defender_id = p.id and not d.challenger_won))
  from public.friendships f
  join public.profiles p
    on p.id = case when f.requester_id = auth.uid() then f.addressee_id else f.requester_id end
  left join public.pet_cards c on c.owner_id = p.id
  where (f.requester_id = auth.uid() or f.addressee_id = auth.uid())
    and public.profile_is_active()
    and p.status = 'active'
  order by (f.status = 'accepted'), coalesce(c.level, 1) desc, p.username
$$;

revoke all on function public.social_friends() from public, anon;
revoke all on function public.social_record_duel(uuid, boolean) from public, anon;
grant execute on function public.social_friends() to authenticated;
grant execute on function public.social_record_duel(uuid, boolean) to authenticated;

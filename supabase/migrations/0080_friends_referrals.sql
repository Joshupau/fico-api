-- Friends and referrals for the gamified Fico pet.
--
-- What a friend can see is only what the owner's app puts on their pet card: the pet's name, shape,
-- outfit (and colour), level and streak. Nothing about money is ever stored here, and friends can't
-- read any other table: every cross-user read goes through the security definer functions below,
-- which only return pet cards of accepted friends.
--
-- Each person gets a short friend code. Typing it in the app sends a friend request; opening an invite
-- link (…/signup?ref=CODE) and signing up makes the two friends right away and records a referral,
-- which unlocks the Friendship scarf for both of them (fico utils/pet.ts, achievement 'invite').
--
-- Online only: the app calls these with the server client, so none of this is in the offline schema.

-- ---------- friend codes ----------
alter table public.profiles add column if not exists friend_code text;
create unique index if not exists profiles_friend_code_key on public.profiles (friend_code);

-- 8 letters and digits, without the ones that are easy to misread (0/O, 1/I/L).
create or replace function public.social_new_code()
returns text
language plpgsql
volatile
set search_path = public
as $$
declare
  alphabet constant text := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';
  code text;
begin
  loop
    code := '';
    for i in 1..8 loop
      code := code || substr(alphabet, 1 + floor(random() * length(alphabet))::int, 1);
    end loop;
    exit when not exists (select 1 from public.profiles where friend_code = code);
  end loop;
  return code;
end;
$$;

-- Codes are typed by hand and sent in links, so accept "fico-ab12 cd34" as well as "AB12CD34".
create or replace function public.social_clean_code(raw text)
returns text
language sql
immutable
as $$
  select regexp_replace(upper(regexp_replace(coalesce(raw, ''), '^\s*fico[-\s]*', '', 'i')), '[^A-Z0-9]', '', 'g')
$$;

-- ---------- pet cards: the only thing friends see ----------
create table if not exists public.pet_cards (
  owner_id uuid primary key default auth.uid() references public.profiles(id) on delete cascade,
  pet_name text not null default '' check (length(pet_name) <= 14),
  look text not null default 'egg' check (look in ('egg', 'chick', 'young', 'peacock')),
  -- clothes and colour ids, the same list the app passes to the pixel pet
  wearing text[] not null default '{}' check (cardinality(wearing) <= 12),
  level integer not null default 1 check (level between 1 and 99),
  streak integer not null default 0 check (streak between 0 and 100000),
  best_streak integer not null default 0 check (best_streak between 0 and 100000),
  updated_at timestamptz not null default now()
);

drop trigger if exists set_pet_cards_updated_at on public.pet_cards;
create trigger set_pet_cards_updated_at
  before update on public.pet_cards
  for each row execute function public.set_updated_at();

alter table public.pet_cards enable row level security;

drop policy if exists pet_cards_all_own on public.pet_cards;
create policy pet_cards_all_own on public.pet_cards
  for all
  using (owner_id = auth.uid() and public.profile_is_active())
  with check (owner_id = auth.uid() and public.profile_is_active());

-- ---------- friendships ----------
create table if not exists public.friendships (
  id uuid primary key default gen_random_uuid(),
  requester_id uuid not null references public.profiles(id) on delete cascade,
  addressee_id uuid not null references public.profiles(id) on delete cascade,
  status text not null default 'pending' check (status in ('pending', 'accepted')),
  created_at timestamptz not null default now(),
  accepted_at timestamptz,
  check (requester_id <> addressee_id)
);

-- One row per pair, whichever way round it was sent.
create unique index if not exists friendships_pair_key
  on public.friendships (least(requester_id, addressee_id), greatest(requester_id, addressee_id));
create index if not exists friendships_addressee_idx on public.friendships (addressee_id);

alter table public.friendships enable row level security;

-- Read your own rows only; every change goes through the functions below.
drop policy if exists friendships_select_own on public.friendships;
create policy friendships_select_own on public.friendships
  for select using ((requester_id = auth.uid() or addressee_id = auth.uid()) and public.profile_is_active());

-- ---------- referrals ----------
create table if not exists public.referrals (
  referred_id uuid primary key references public.profiles(id) on delete cascade,
  referrer_id uuid not null references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  check (referred_id <> referrer_id)
);

create index if not exists referrals_referrer_idx on public.referrals (referrer_id);

alter table public.referrals enable row level security;

drop policy if exists referrals_select_own on public.referrals;
create policy referrals_select_own on public.referrals
  for select using ((referred_id = auth.uid() or referrer_id = auth.uid()) and public.profile_is_active());

-- ---------- functions the app calls ----------

-- My friend code (made on first ask), how many people joined with it, and whether I joined with one.
create or replace function public.social_me()
returns table (friend_code text, invited integer, was_invited boolean)
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  code text;
begin
  if me is null or not public.profile_is_active() then
    raise exception 'not signed in' using errcode = '42501';
  end if;
  select p.friend_code into code from public.profiles p where p.id = me;
  if code is null then
    code := public.social_new_code();
    update public.profiles set friend_code = code where id = me;
  end if;
  return query select
    code,
    (select count(*)::int from public.referrals r where r.referrer_id = me),
    exists (select 1 from public.referrals r where r.referred_id = me);
end;
$$;

-- Friends, requests to me, and requests I sent. Accepted friends come with their pet card; a request
-- only shows the other person's username and pet name, so you know who it is.
create or replace function public.social_friends()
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
  since timestamptz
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
    coalesce(f.accepted_at, f.created_at)
  from public.friendships f
  join public.profiles p
    on p.id = case when f.requester_id = auth.uid() then f.addressee_id else f.requester_id end
  left join public.pet_cards c on c.owner_id = p.id
  where (f.requester_id = auth.uid() or f.addressee_id = auth.uid())
    and public.profile_is_active()
    and p.status = 'active'
  order by (f.status = 'accepted'), coalesce(c.level, 1) desc, p.username
$$;

-- Send a friend request by code. If they already asked me, this accepts it instead.
-- Returns 'sent', 'accepted', 'already_friends', 'already_sent', 'not_found' or 'self'.
create or replace function public.social_add_friend(code text)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  them uuid;
  pair public.friendships;
begin
  if me is null or not public.profile_is_active() then
    raise exception 'not signed in' using errcode = '42501';
  end if;
  select id into them from public.profiles
  where friend_code = public.social_clean_code(code) and status = 'active';
  if them is null then return 'not_found'; end if;
  if them = me then return 'self'; end if;

  select * into pair from public.friendships
  where least(requester_id, addressee_id) = least(me, them)
    and greatest(requester_id, addressee_id) = greatest(me, them);
  if found then
    if pair.status = 'accepted' then return 'already_friends'; end if;
    if pair.requester_id = me then return 'already_sent'; end if;
    update public.friendships set status = 'accepted', accepted_at = now() where id = pair.id;
    return 'accepted';
  end if;

  -- Keep anyone from spraying requests at random codes.
  if (select count(*) from public.friendships where requester_id = me and status = 'pending') >= 30 then
    raise exception 'too many requests waiting' using errcode = 'P0001';
  end if;
  insert into public.friendships (requester_id, addressee_id) values (me, them);
  return 'sent';
end;
$$;

-- Accept or decline a request sent to me.
create or replace function public.social_respond(friendship uuid, accept boolean)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null or not public.profile_is_active() then
    raise exception 'not signed in' using errcode = '42501';
  end if;
  if accept then
    update public.friendships set status = 'accepted', accepted_at = now()
    where id = friendship and addressee_id = auth.uid() and status = 'pending';
  else
    delete from public.friendships
    where id = friendship and addressee_id = auth.uid() and status = 'pending';
  end if;
end;
$$;

-- Remove a friend, or cancel a request I sent. Either side can do it. A referral, once made, stays.
create or replace function public.social_remove(friendship uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null or not public.profile_is_active() then
    raise exception 'not signed in' using errcode = '42501';
  end if;
  delete from public.friendships
  where id = friendship and (requester_id = auth.uid() or addressee_id = auth.uid());
end;
$$;

-- Called once after sign-up with the code from the invite link. Only a new account (14 days) can be
-- referred, only once, and never by itself. Makes the two friends straight away.
-- Returns 'ok', 'already', 'too_late', 'not_found' or 'self'.
create or replace function public.social_redeem_referral(code text)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  them uuid;
  joined timestamptz;
begin
  if me is null or not public.profile_is_active() then
    raise exception 'not signed in' using errcode = '42501';
  end if;
  if exists (select 1 from public.referrals where referred_id = me) then return 'already'; end if;
  select id into them from public.profiles
  where friend_code = public.social_clean_code(code) and status = 'active';
  if them is null then return 'not_found'; end if;
  if them = me then return 'self'; end if;
  select created_at into joined from public.profiles where id = me;
  if joined < now() - interval '14 days' then return 'too_late'; end if;

  insert into public.referrals (referred_id, referrer_id) values (me, them) on conflict do nothing;
  insert into public.friendships (requester_id, addressee_id, status, accepted_at)
  values (them, me, 'accepted', now())
  on conflict ((least(requester_id, addressee_id)), (greatest(requester_id, addressee_id)))
  do update set status = 'accepted', accepted_at = coalesce(public.friendships.accepted_at, now());
  return 'ok';
end;
$$;

revoke all on function public.social_new_code() from public, anon, authenticated;
revoke all on function public.social_me() from public, anon;
revoke all on function public.social_friends() from public, anon;
revoke all on function public.social_add_friend(text) from public, anon;
revoke all on function public.social_respond(uuid, boolean) from public, anon;
revoke all on function public.social_remove(uuid) from public, anon;
revoke all on function public.social_redeem_referral(text) from public, anon;
grant execute on function public.social_me() to authenticated;
grant execute on function public.social_friends() to authenticated;
grant execute on function public.social_add_friend(text) to authenticated;
grant execute on function public.social_respond(uuid, boolean) to authenticated;
grant execute on function public.social_remove(uuid) to authenticated;
grant execute on function public.social_redeem_referral(text) to authenticated;

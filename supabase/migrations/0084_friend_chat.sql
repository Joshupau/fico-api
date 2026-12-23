-- Friend chat: one-to-one messages between accepted friends, the same messages during a live battle
-- (tagged with the battle), and mute or block. Online only, like the rest of friends.
--
-- Privacy: a message is readable only by the two friends. Removing a friend deletes your chat with
-- them. Blocking someone removes the friendship, stops them adding you again (they just see "no one
-- has that code") and hides you from each other. Muting keeps the friend but silences their messages
-- and challenges.

create table if not exists public.friend_messages (
  id uuid primary key default gen_random_uuid(),
  friendship_id uuid not null references public.friendships(id) on delete cascade,
  sender_id uuid not null references public.profiles(id) on delete cascade,
  body text not null check (length(btrim(body)) between 1 and 500),
  -- Sent during this live battle (shown in the battle and in the chat).
  match_id uuid references public.pvp_matches(id) on delete set null,
  created_at timestamptz not null default now()
);
create index if not exists friend_messages_pair_idx on public.friend_messages (friendship_id, created_at desc);
create index if not exists friend_messages_match_idx on public.friend_messages (match_id) where match_id is not null;

-- How far each friend has read, for the unread count.
create table if not exists public.friend_reads (
  friendship_id uuid not null references public.friendships(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  read_at timestamptz not null default now(),
  primary key (friendship_id, user_id)
);

-- Mute (keep the friend, silence them) or block (remove and keep them away).
create table if not exists public.social_blocks (
  owner_id uuid not null references public.profiles(id) on delete cascade,
  other_id uuid not null references public.profiles(id) on delete cascade,
  kind text not null check (kind in ('mute', 'block')),
  created_at timestamptz not null default now(),
  primary key (owner_id, other_id),
  check (owner_id <> other_id)
);

alter table public.friend_messages enable row level security;
alter table public.friend_reads enable row level security;
alter table public.social_blocks enable row level security;

-- Read: only the two friends of an accepted friendship. Writes go through the functions below.
drop policy if exists friend_messages_select_pair on public.friend_messages;
create policy friend_messages_select_pair on public.friend_messages
  for select using (
    exists (select 1 from public.friendships f
            where f.id = friendship_id and f.status = 'accepted'
              and (f.requester_id = auth.uid() or f.addressee_id = auth.uid()))
    and public.profile_is_active()
  );

drop policy if exists friend_reads_own on public.friend_reads;
create policy friend_reads_own on public.friend_reads
  for select using (user_id = auth.uid());

drop policy if exists social_blocks_own on public.social_blocks;
create policy social_blocks_own on public.social_blocks
  for select using (owner_id = auth.uid());

-- Live: new messages reach the other phone through Supabase Realtime (RLS decides who gets them).
do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime')
     and not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and tablename = 'friend_messages') then
    alter publication supabase_realtime add table public.friend_messages;
  end if;
end;
$$;

-- Is either of these two people blocking the other?
create or replace function public.social_blocked_pair(a uuid, b uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.social_blocks
    where kind = 'block' and ((owner_id = a and other_id = b) or (owner_id = b and other_id = a))
  )
$$;

-- No friendship can start between people where one blocked the other (covers adding by code and
-- invite links).
create or replace function public.social_friendships_no_blocked()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if public.social_blocked_pair(new.requester_id, new.addressee_id) then
    raise exception 'blocked' using errcode = 'P0001';
  end if;
  return new;
end;
$$;
drop trigger if exists friendships_no_blocked on public.friendships;
create trigger friendships_no_blocked
  before insert on public.friendships
  for each row execute function public.social_friendships_no_blocked();

-- Adding by code: same as 0080, but someone who blocked you (or whom you blocked) has "no such code".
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
  if public.social_blocked_pair(me, them) then return 'not_found'; end if;

  select * into pair from public.friendships
  where least(requester_id, addressee_id) = least(me, them)
    and greatest(requester_id, addressee_id) = greatest(me, them);
  if found then
    if pair.status = 'accepted' then return 'already_friends'; end if;
    if pair.requester_id = me then return 'already_sent'; end if;
    update public.friendships set status = 'accepted', accepted_at = now() where id = pair.id;
    return 'accepted';
  end if;

  if (select count(*) from public.friendships where requester_id = me and status = 'pending') >= 30 then
    raise exception 'too many requests waiting' using errcode = 'P0001';
  end if;
  insert into public.friendships (requester_id, addressee_id) values (me, them);
  return 'sent';
end;
$$;

-- The other person in an accepted friendship of mine, or null.
create or replace function public.social_other(friendship uuid)
returns uuid
language sql
stable
security definer
set search_path = public
as $$
  select case when f.requester_id = auth.uid() then f.addressee_id else f.requester_id end
  from public.friendships f
  where f.id = friendship and f.status = 'accepted' and (f.requester_id = auth.uid() or f.addressee_id = auth.uid())
$$;

-- Send a message to a friend. match: the live battle it was sent in (must be ours), or null.
-- At most 20 messages a minute. Returns the message id.
create or replace function public.social_send_message(friendship uuid, body text, match uuid default null)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  them uuid;
  msg uuid;
  clean text := btrim(coalesce(body, ''));
begin
  if me is null or not public.profile_is_active() then
    raise exception 'not signed in' using errcode = '42501';
  end if;
  them := public.social_other(friendship);
  if them is null or public.social_blocked_pair(me, them) then
    raise exception 'not friends' using errcode = 'P0001';
  end if;
  if length(clean) = 0 or length(clean) > 500 then
    raise exception 'message must be 1 to 500 characters' using errcode = 'P0001';
  end if;
  if match is not null and not exists (
    select 1 from public.pvp_matches m
    where m.id = match and ((m.challenger_id = me and m.defender_id = them) or (m.challenger_id = them and m.defender_id = me))
  ) then
    raise exception 'not your battle' using errcode = 'P0001';
  end if;
  if (select count(*) from public.friend_messages
      where sender_id = me and created_at > now() - interval '1 minute') >= 20 then
    raise exception 'slow down' using errcode = 'P0001';
  end if;
  insert into public.friend_messages (friendship_id, sender_id, body, match_id)
  values (friendship, me, clean, match)
  returning id into msg;
  -- Sending counts as reading everything before it.
  insert into public.friend_reads (friendship_id, user_id, read_at) values (friendship, me, now())
  on conflict (friendship_id, user_id) do update set read_at = excluded.read_at;
  return msg;
end;
$$;

-- I've read my chat with this friend up to now.
create or replace function public.social_mark_read(friendship uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if public.social_other(friendship) is null then return; end if;
  insert into public.friend_reads (friendship_id, user_id, read_at) values (friendship, auth.uid(), now())
  on conflict (friendship_id, user_id) do update set read_at = excluded.read_at;
end;
$$;

-- For the friends list: per friend, unread messages, the last message and whether I muted them.
create or replace function public.social_chat_summary()
returns table (friendship_id uuid, other_id uuid, unread integer, last_body text, last_from_me boolean, last_at timestamptz, muted boolean)
language sql
stable
security definer
set search_path = public
as $$
  with mine as (
    select f.id, case when f.requester_id = auth.uid() then f.addressee_id else f.requester_id end as other
    from public.friendships f
    where f.status = 'accepted' and (f.requester_id = auth.uid() or f.addressee_id = auth.uid())
  )
  select
    m.id,
    m.other,
    (select count(*)::int from public.friend_messages x
     where x.friendship_id = m.id and x.sender_id <> auth.uid()
       and x.created_at > coalesce((select r.read_at from public.friend_reads r where r.friendship_id = m.id and r.user_id = auth.uid()), '-infinity')),
    l.body,
    l.sender_id = auth.uid(),
    l.created_at,
    exists (select 1 from public.social_blocks b where b.owner_id = auth.uid() and b.other_id = m.other and b.kind = 'mute')
  from mine m
  left join lateral (
    select x.body, x.sender_id, x.created_at from public.friend_messages x
    where x.friendship_id = m.id order by x.created_at desc limit 1
  ) l on true
  where public.profile_is_active()
$$;

-- Mute or unmute a friend.
create or replace function public.social_mute(friendship uuid, mute boolean)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  them uuid := public.social_other(friendship);
begin
  if them is null then return; end if;
  if mute then
    insert into public.social_blocks (owner_id, other_id, kind) values (auth.uid(), them, 'mute')
    on conflict (owner_id, other_id) do nothing;
  else
    delete from public.social_blocks where owner_id = auth.uid() and other_id = them and kind = 'mute';
  end if;
end;
$$;

-- Block a friend or someone who sent me a request: removes the friendship (and our chat) and stops
-- them adding me again.
create or replace function public.social_block(friendship uuid)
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
  where f.id = friendship and (f.requester_id = me or f.addressee_id = me);
  if them is null then return; end if;
  insert into public.social_blocks (owner_id, other_id, kind) values (me, them, 'block')
  on conflict (owner_id, other_id) do update set kind = 'block', created_at = now();
  update public.pvp_matches set status = 'cancelled'
  where status in ('pending', 'accepted')
    and ((challenger_id = me and defender_id = them) or (challenger_id = them and defender_id = me));
  delete from public.friendships where id = friendship;
end;
$$;

-- People I blocked, to unblock them in settings. Only their username.
create or replace function public.social_blocked_list()
returns table (other_id uuid, username text, blocked_at timestamptz)
language sql
stable
security definer
set search_path = public
as $$
  select b.other_id, p.username, b.created_at
  from public.social_blocks b
  join public.profiles p on p.id = b.other_id
  where b.owner_id = auth.uid() and b.kind = 'block'
  order by b.created_at desc
$$;

create or replace function public.social_unblock(other uuid)
returns void
language sql
security definer
set search_path = public
as $$
  delete from public.social_blocks where owner_id = auth.uid() and other_id = other and kind = 'block'
$$;

revoke all on function public.social_blocked_pair(uuid, uuid) from public, anon, authenticated;
revoke all on function public.social_friendships_no_blocked() from public, anon, authenticated;
revoke all on function public.social_other(uuid) from public, anon, authenticated;
revoke all on function public.social_send_message(uuid, text, uuid) from public, anon;
revoke all on function public.social_mark_read(uuid) from public, anon;
revoke all on function public.social_chat_summary() from public, anon;
revoke all on function public.social_mute(uuid, boolean) from public, anon;
revoke all on function public.social_block(uuid) from public, anon;
revoke all on function public.social_blocked_list() from public, anon;
revoke all on function public.social_unblock(uuid) from public, anon;
grant execute on function public.social_send_message(uuid, text, uuid) to authenticated;
grant execute on function public.social_mark_read(uuid) to authenticated;
grant execute on function public.social_chat_summary() to authenticated;
grant execute on function public.social_mute(uuid, boolean) to authenticated;
grant execute on function public.social_block(uuid) to authenticated;
grant execute on function public.social_blocked_list() to authenticated;
grant execute on function public.social_unblock(uuid) to authenticated;

-- Raids: up to four friends fight one boss together over three days. Builds on 0080 (friends, pet cards).
-- Numbered 0089 because 0087 is push notifications and 0088 the plan group chat.
--
-- Fair by design (the game's rule: level makes a pet strong, money never does, and faking doesn't pay):
--   * Nothing about money is read or shown. Members see each other's pet card only (name, look, level).
--   * Each member gets one round a day, and only on a day they logged something: an entry made today
--     (Manila time) or a "Nothing spent" day said in the app. Fifty entries are still one round.
--   * The app plays the round and says how much damage it did; the server keeps that down to the most a
--     round can deal at the player's level (raid_cap, the same numbers as fico utils/bosses.ts raidCap).
--     The level used is the pet card's, but never more than 1 + the days the player has logged, so a
--     made-up card level doesn't help.
--   * No round takes more than 60% of one player's share of the boss's HP, so nobody wins alone in a day.
--   * The boss's HP grows with each friend who joins, so a bigger party isn't a shortcut.
--   * The server picks the loot when the boss falls, for every member who hit it at least once. Loot is
--     only for show (a keepsake and a pet color); it never makes a pet stronger.
--
-- Online only, like friends: the app calls these functions straight on Supabase. Every table is closed
-- to direct reads and writes; the security definer functions below are the only way in.

create table if not exists public.raids (
  id uuid primary key default gen_random_uuid(),
  boss text not null check (boss in ('golem', 'ogre', 'leech', 'colossus')),
  leader_id uuid not null references public.profiles(id) on delete cascade,
  hp integer not null check (hp >= 0),
  max_hp integer not null check (max_hp > 0),
  status text not null default 'open' check (status in ('open', 'won', 'ended')),
  created_at timestamptz not null default now(),
  ends_at timestamptz not null default now() + interval '3 days',
  won_at timestamptz
);
create index if not exists raids_open_idx on public.raids (status, ends_at);

create table if not exists public.raid_members (
  raid_id uuid not null references public.raids(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  state text not null default 'invited' check (state in ('invited', 'joined', 'left')),
  invited_at timestamptz not null default now(),
  joined_at timestamptz,
  -- Loot the server picked when the boss fell: a crest keepsake and a raid color.
  loot text[] not null default '{}',
  primary key (raid_id, user_id)
);
create index if not exists raid_members_user_idx on public.raid_members (user_id, state);

create table if not exists public.raid_hits (
  id bigserial primary key,
  raid_id uuid not null references public.raids(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  day date not null,
  claimed integer not null,
  damage integer not null check (damage >= 0),
  created_at timestamptz not null default now(),
  unique (raid_id, user_id, day)
);

alter table public.raids enable row level security;
alter table public.raid_members enable row level security;
alter table public.raid_hits enable row level security;
-- No policies: nothing is readable or writable except through the functions below.

-- ---------- helpers (internal) ----------

-- Raid HP for each player who joins. Same numbers as fico utils/bosses.ts BOSSES[].raidHp.
create or replace function public.raid_boss_hp(p_boss text)
returns integer
language sql
immutable
as $$
  select case p_boss when 'golem' then 160 when 'ogre' then 260 when 'leech' then 360 when 'colossus' then 460 end
$$;

-- The most one round (5 turns) can deal at a level: the best card on a weak spot with the best roll,
-- every turn. Same as fico utils/bosses.ts raidCap.
create or replace function public.raid_cap(p_level integer)
returns integer
language sql
immutable
as $$
  select ceil(greatest(4 * (3 + p_level * 0.8), 3 * (4 + p_level * 0.8), 22 + p_level * 0.8) * 1.5 * 1.1 * 5)::integer
$$;

-- Manila "today".
create or replace function public.raid_today()
returns date
language sql
stable
as $$
  select (now() at time zone 'Asia/Manila')::date
$$;

-- Days a player has logged something, counted the way the app counts them (fico utils/pet.ts logDays).
create or replace function public.raid_log_days(p_who uuid)
returns integer
language sql
stable
security definer
set search_path = public
as $$
  select count(distinct d)::integer from (
    select (tr.created_at at time zone 'Asia/Manila')::date as d
    from public.transactions tr where tr.owner_id = p_who
    union
    select (tr.date at time zone 'Asia/Manila')::date
    from public.transactions tr
    where tr.owner_id = p_who
      and (tr.created_at at time zone 'Asia/Manila')::date - (tr.date at time zone 'Asia/Manila')::date between 1 and 3
  ) x
$$;

-- Did this player log today (an entry made today, or "Nothing spent" said today in the app)?
create or replace function public.raid_logged_today(p_who uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.transactions tr
    where tr.owner_id = p_who
      and tr.created_at >= public.raid_today()::timestamp at time zone 'Asia/Manila'
  ) or exists (
    select 1 from public.pets p
    where p.owner_id = p_who and p.earned ? ('none:' || to_char(public.raid_today(), 'YYYY-MM-DD'))
  )
$$;

-- Old raids nobody finished close when their three days are up.
create or replace function public.raid_close_old()
returns void
language sql
security definer
set search_path = public
as $$
  update public.raids set status = 'ended' where status = 'open' and ends_at < now()
$$;

revoke all on function public.raid_log_days(uuid) from public, anon, authenticated;
revoke all on function public.raid_logged_today(uuid) from public, anon, authenticated;
revoke all on function public.raid_close_old() from public, anon, authenticated;

-- ---------- what the app calls ----------

-- Start a raid on a boss and invite friends (friendship ids, up to 3). Only one open raid at a time.
create or replace function public.raid_start(p_boss text, p_friendships uuid[] default '{}')
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  raid uuid;
  friend uuid;
  f uuid;
begin
  if me is null or not public.profile_is_active() then
    raise exception 'not signed in' using errcode = '42501';
  end if;
  if public.raid_boss_hp(p_boss) is null then
    raise exception 'no such boss' using errcode = 'P0001';
  end if;
  if coalesce(cardinality(p_friendships), 0) > 3 then
    raise exception 'a raid party is at most four' using errcode = 'P0001';
  end if;
  perform public.raid_close_old();
  if exists (select 1 from public.raid_members m join public.raids r on r.id = m.raid_id
             where m.user_id = me and m.state = 'joined' and r.status = 'open') then
    raise exception 'already in a raid' using errcode = 'P0001';
  end if;
  insert into public.raids (boss, leader_id, hp, max_hp)
  values (p_boss, me, public.raid_boss_hp(p_boss), public.raid_boss_hp(p_boss))
  returning id into raid;
  insert into public.raid_members (raid_id, user_id, state, joined_at) values (raid, me, 'joined', now());
  foreach f in array coalesce(p_friendships, '{}') loop
    select case when fr.requester_id = me then fr.addressee_id else fr.requester_id end into friend
    from public.friendships fr
    where fr.id = f and fr.status = 'accepted' and (fr.requester_id = me or fr.addressee_id = me);
    if friend is null then
      raise exception 'not friends' using errcode = 'P0001';
    end if;
    insert into public.raid_members (raid_id, user_id) values (raid, friend) on conflict do nothing;
  end loop;
  return raid;
end;
$$;

-- Join or turn down a raid I was invited to. Joining adds that much HP to the boss.
create or replace function public.raid_respond(p_raid uuid, p_accept boolean)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  r public.raids%rowtype;
begin
  if me is null or not public.profile_is_active() then
    raise exception 'not signed in' using errcode = '42501';
  end if;
  perform public.raid_close_old();
  select * into r from public.raids where id = p_raid for update;
  if not found or not exists (select 1 from public.raid_members where raid_id = p_raid and user_id = me and state = 'invited') then
    return 'not_invited';
  end if;
  if r.status <> 'open' then
    update public.raid_members set state = 'left' where raid_id = p_raid and user_id = me;
    return 'over';
  end if;
  if not p_accept then
    update public.raid_members set state = 'left' where raid_id = p_raid and user_id = me;
    return 'declined';
  end if;
  if exists (select 1 from public.raid_members m join public.raids x on x.id = m.raid_id
             where m.user_id = me and m.state = 'joined' and x.status = 'open') then
    return 'busy';
  end if;
  update public.raid_members set state = 'joined', joined_at = now() where raid_id = p_raid and user_id = me;
  update public.raids set hp = hp + public.raid_boss_hp(boss), max_hp = max_hp + public.raid_boss_hp(boss) where id = p_raid;
  return 'joined';
end;
$$;

-- Leave a raid. The last one out ends it.
create or replace function public.raid_leave(p_raid uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
begin
  if me is null then
    raise exception 'not signed in' using errcode = '42501';
  end if;
  update public.raid_members set state = 'left' where raid_id = p_raid and user_id = me;
  update public.raids set status = 'ended'
  where id = p_raid and status = 'open'
    and not exists (select 1 from public.raid_members where raid_id = p_raid and state = 'joined');
end;
$$;

-- My raids: open ones, and ones that finished in the last 7 days. Members show their pet card only.
create or replace function public.raid_list()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  today date := public.raid_today();
begin
  if me is null or not public.profile_is_active() then
    raise exception 'not signed in' using errcode = '42501';
  end if;
  perform public.raid_close_old();
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', r.id,
      'boss', r.boss,
      'hp', r.hp,
      'max_hp', r.max_hp,
      'status', r.status,
      'ends_at', r.ends_at,
      'won_at', r.won_at,
      'is_leader', r.leader_id = me,
      'my_state', mine.state,
      'my_loot', to_jsonb(mine.loot),
      'hit_today', exists (select 1 from public.raid_hits h where h.raid_id = r.id and h.user_id = me and h.day = today),
      'members', (
        select jsonb_agg(jsonb_build_object(
          'me', m.user_id = me,
          'leader', m.user_id = r.leader_id,
          'state', m.state,
          'username', p.username,
          'pet_name', coalesce(c.pet_name, ''),
          'look', coalesce(c.look, 'egg'),
          'wearing', to_jsonb(coalesce(c.wearing, '{}')),
          'level', coalesce(c.level, 1),
          'damage', coalesce((select sum(h.damage) from public.raid_hits h where h.raid_id = r.id and h.user_id = m.user_id), 0),
          'hit_today', exists (select 1 from public.raid_hits h where h.raid_id = r.id and h.user_id = m.user_id and h.day = today)
        ) order by (m.user_id = r.leader_id) desc, m.invited_at)
        from public.raid_members m
        join public.profiles p on p.id = m.user_id
        left join public.pet_cards c on c.owner_id = m.user_id
        where m.raid_id = r.id and m.state <> 'left'
      )
    ) order by (r.status = 'open') desc, r.created_at desc)
    from public.raids r
    join public.raid_members mine on mine.raid_id = r.id and mine.user_id = me and mine.state <> 'left'
    where r.status = 'open' or coalesce(r.won_at, r.ends_at) > now() - interval '7 days'
  ), '[]'::jsonb);
end;
$$;

-- Today's round. p_damage is what the app's round dealt; the server keeps it within raid_cap.
-- Returns { result, damage, hp, status, loot }. result: 'hit', 'already', 'no_log', 'over', 'not_member'.
create or replace function public.raid_hit(p_raid uuid, p_damage integer)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  today date := public.raid_today();
  r public.raids%rowtype;
  lvl integer;
  dealt integer;
  m record;
begin
  if me is null or not public.profile_is_active() then
    raise exception 'not signed in' using errcode = '42501';
  end if;
  perform public.raid_close_old();
  select * into r from public.raids where id = p_raid for update;
  if not found or not exists (select 1 from public.raid_members where raid_id = p_raid and user_id = me and state = 'joined') then
    return jsonb_build_object('result', 'not_member');
  end if;
  if r.status <> 'open' then
    return jsonb_build_object('result', 'over', 'hp', r.hp, 'status', r.status);
  end if;
  if exists (select 1 from public.raid_hits where raid_id = p_raid and user_id = me and day = today) then
    return jsonb_build_object('result', 'already', 'hp', r.hp, 'status', r.status);
  end if;
  if not public.raid_logged_today(me) then
    return jsonb_build_object('result', 'no_log', 'hp', r.hp, 'status', r.status);
  end if;

  select least(coalesce(c.level, 1), 1 + public.raid_log_days(me), 12) into lvl
  from public.profiles p left join public.pet_cards c on c.owner_id = p.id where p.id = me;
  -- No single round takes more than 60% of one player's share, so even a solo raid takes two days.
  dealt := least(greatest(coalesce(p_damage, 0), 0), public.raid_cap(greatest(lvl, 1)), floor(public.raid_boss_hp(r.boss) * 0.6)::integer, r.hp);

  insert into public.raid_hits (raid_id, user_id, day, claimed, damage) values (p_raid, me, today, coalesce(p_damage, 0), dealt);
  update public.raids set hp = hp - dealt where id = p_raid returning * into r;

  if r.hp <= 0 then
    update public.raids set status = 'won', won_at = now() where id = p_raid returning * into r;
    -- Everyone who hit it gets the boss's crest and one of the two raid colors, picked here.
    for m in select distinct h.user_id from public.raid_hits h where h.raid_id = p_raid loop
      update public.raid_members
      set loot = array['crest-' || r.boss, (array['aurora', 'sunset'])[1 + floor(random() * 2)::integer]]
      where raid_id = p_raid and user_id = m.user_id;
    end loop;
  end if;

  return jsonb_build_object(
    'result', 'hit',
    'damage', dealt,
    'hp', r.hp,
    'status', r.status,
    'loot', (select to_jsonb(loot) from public.raid_members where raid_id = p_raid and user_id = me)
  );
end;
$$;

revoke all on function public.raid_start(text, uuid[]) from public, anon;
revoke all on function public.raid_respond(uuid, boolean) from public, anon;
revoke all on function public.raid_leave(uuid) from public, anon;
revoke all on function public.raid_list() from public, anon;
revoke all on function public.raid_hit(uuid, integer) from public, anon;
grant execute on function public.raid_start(text, uuid[]) to authenticated;
grant execute on function public.raid_respond(uuid, boolean) to authenticated;
grant execute on function public.raid_leave(uuid) to authenticated;
grant execute on function public.raid_list() to authenticated;
grant execute on function public.raid_hit(uuid, integer) to authenticated;

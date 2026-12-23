-- Weekly world boss: every Fico player fights one shared boss each week (Monday to Sunday, Manila time).
-- Builds on raids (0089: raid_today, raid_cap, raid_log_days, raid_logged_today) and the pet cards and
-- board setting from 0080 and 0085. Numbered 0096: 0095, 0097, 0098 and 0099 are taken by other features.
--
-- Fair by design (the game's rule: level makes a pet strong, money never does, and faking doesn't pay):
--   * Nothing about money is read or shown. Players see pet cards only (pet name, look, level), never a
--     username, because strangers share this boss. A pet without a name, or one hidden from the Everyone
--     board (pet_cards.on_board), is counted but not listed.
--   * One attack a day, and only on a day the player logged something (an entry made today, or a
--     "Nothing spent" day said in the app). Fifty entries are still one attack.
--   * The app plays the attack (a 5-turn round) and says how much damage it did; the server keeps it within
--     raid_cap at the player's level, and the level is never more than 1 + the days they have logged.
--   * No attack takes more than 60% of one player's share of the HP, and the boss gets one share more for
--     every player who joins, so it falls when its players keep logging through the week, not because a
--     few strong pets showed up.
--   * Everyone who hit it at least once that week gets the reward on Sunday. If the boss fell, they also
--     get its keepsake and the Starlight pet color. The app reads the rewards from world_boss_state and
--     keeps them in the pet's `earned` map (fico utils/world-boss.ts). Rewards are XP for weeks of logging,
--     and loot that is only for show.
--
-- Online only, like raids: the app calls these functions straight on Supabase. Both tables are closed
-- to direct reads and writes; the security definer functions below are the only way in.

create table if not exists public.world_boss_weeks (
  week date primary key,                       -- the Monday the week starts on (Manila)
  boss text not null check (boss in ('titan', 'hydra', 'minkraken')),
  hp integer not null check (hp >= 0),
  max_hp integer not null check (max_hp > 0),
  helpers integer not null default 0 check (helpers >= 0),
  status text not null default 'open' check (status in ('open', 'won')),
  won_at timestamptz,
  created_at timestamptz not null default now()
);

create table if not exists public.world_boss_hits (
  id bigserial primary key,
  week date not null references public.world_boss_weeks(week) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  day date not null,
  claimed integer not null,
  damage integer not null check (damage >= 0),
  created_at timestamptz not null default now(),
  unique (user_id, day)
);
create index if not exists world_boss_hits_week_idx on public.world_boss_hits (week, user_id);

alter table public.world_boss_weeks enable row level security;
alter table public.world_boss_hits enable row level security;
-- No policies: nothing is readable or writable except through the functions below.

-- ---------- helpers (internal) ----------

-- HP each player adds when they first join a week. Same as fico utils/world-boss.ts WORLD_HP_PER_PLAYER.
create or replace function public.world_boss_share()
returns integer
language sql
immutable
as $$ select 350 $$;

-- The boss of a week: the three take turns, starting with the titan on 2026-12-21.
-- Same as fico utils/world-boss.ts worldBossOf.
create or replace function public.world_boss_of(p_week date)
returns text
language sql
immutable
as $$
  select (array['titan', 'hydra', 'minkraken'])[1 + (((p_week - date '2026-12-21') / 7) % 3 + 3) % 3]
$$;

-- This week's row, made the first time anyone looks.
create or replace function public.world_boss_this_week()
returns public.world_boss_weeks
language plpgsql
security definer
set search_path = public
as $$
declare
  wk date := date_trunc('week', public.raid_today())::date;
  r public.world_boss_weeks%rowtype;
begin
  insert into public.world_boss_weeks (week, boss, hp, max_hp)
  values (wk, public.world_boss_of(wk), public.world_boss_share(), public.world_boss_share())
  on conflict (week) do nothing;
  select * into r from public.world_boss_weeks where week = wk;
  return r;
end;
$$;

revoke all on function public.world_boss_this_week() from public, anon, authenticated;

-- ---------- what the app calls ----------

-- This week's boss, my part in it, the top helpers (pet cards only), and my rewards from the last four
-- weeks that are ready (from the Sunday of that week).
create or replace function public.world_boss_state()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  today date := public.raid_today();
  r public.world_boss_weeks%rowtype;
begin
  if me is null or not public.profile_is_active() then
    raise exception 'not signed in' using errcode = '42501';
  end if;
  r := public.world_boss_this_week();
  return jsonb_build_object(
    'week', r.week,
    'boss', r.boss,
    'hp', r.hp,
    'max_hp', r.max_hp,
    'helpers', r.helpers,
    'status', r.status,
    'won_at', r.won_at,
    'today', today,
    'hit_today', exists (select 1 from public.world_boss_hits h where h.user_id = me and h.day = today),
    'logged_today', public.raid_logged_today(me),
    'my_damage', coalesce((select sum(h.damage) from public.world_boss_hits h where h.week = r.week and h.user_id = me), 0),
    'my_days', (select count(*) from public.world_boss_hits h where h.week = r.week and h.user_id = me),
    'top', coalesce((
      select jsonb_agg(jsonb_build_object(
        'rank', t.place,
        'me', t.user_id = me,
        'friend', exists (
          select 1 from public.friendships f
          where f.status = 'accepted'
            and ((f.requester_id = me and f.addressee_id = t.user_id) or (f.addressee_id = me and f.requester_id = t.user_id))
        ),
        'pet_name', t.pet_name,
        'look', t.look,
        'wearing', to_jsonb(t.wearing),
        'level', t.level,
        'damage', t.damage,
        'days', t.days
      ) order by t.place, t.pet_name)
      from (
        select x.*, rank() over (order by x.damage desc)::integer as place
        from (
          select h.user_id,
                 sum(h.damage)::integer as damage,
                 count(*)::integer as days,
                 coalesce(nullif(btrim(c.pet_name), ''), '') as pet_name,
                 coalesce(c.look, 'egg') as look,
                 coalesce(c.wearing, '{}') as wearing,
                 coalesce(c.level, 1) as level,
                 coalesce(c.on_board, true) as shown
          from public.world_boss_hits h
          join public.profiles p on p.id = h.user_id and p.status = 'active'
          left join public.pet_cards c on c.owner_id = h.user_id
          where h.week = r.week
          group by h.user_id, c.pet_name, c.look, c.wearing, c.level, c.on_board
        ) x
        where (x.shown and x.pet_name <> '') or x.user_id = me
      ) t
      where t.place <= 10 or t.user_id = me
    ), '[]'::jsonb),
    'rewards', coalesce((
      select jsonb_agg(jsonb_build_object('week', w.week, 'boss', w.boss, 'won', w.status = 'won') order by w.week desc)
      from public.world_boss_weeks w
      where w.week >= date_trunc('week', today)::date - 28
        and w.week + 6 <= today
        and exists (select 1 from public.world_boss_hits h where h.week = w.week and h.user_id = me)
    ), '[]'::jsonb)
  );
end;
$$;

-- Today's attack. p_damage is what the app's round dealt; the server keeps it fair.
-- Returns { result, damage, hp, max_hp, status }. result: 'hit', 'already', 'no_log', 'over'.
create or replace function public.world_boss_hit(p_damage integer)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  today date := public.raid_today();
  r public.world_boss_weeks%rowtype;
  lvl integer;
  dealt integer;
begin
  if me is null or not public.profile_is_active() then
    raise exception 'not signed in' using errcode = '42501';
  end if;
  perform public.world_boss_this_week();
  select * into r from public.world_boss_weeks where week = date_trunc('week', today)::date for update;
  if r.status <> 'open' then
    return jsonb_build_object('result', 'over', 'hp', r.hp, 'max_hp', r.max_hp, 'status', r.status);
  end if;
  if exists (select 1 from public.world_boss_hits where user_id = me and day = today) then
    return jsonb_build_object('result', 'already', 'hp', r.hp, 'max_hp', r.max_hp, 'status', r.status);
  end if;
  if not public.raid_logged_today(me) then
    return jsonb_build_object('result', 'no_log', 'hp', r.hp, 'max_hp', r.max_hp, 'status', r.status);
  end if;

  -- A new helper brings one more share of HP. The week starts with one share, which is the first helper's.
  if not exists (select 1 from public.world_boss_hits where week = r.week and user_id = me) then
    update public.world_boss_weeks
    set helpers = helpers + 1,
        hp = hp + case when helpers = 0 then 0 else public.world_boss_share() end,
        max_hp = max_hp + case when helpers = 0 then 0 else public.world_boss_share() end
    where week = r.week
    returning * into r;
  end if;

  select least(coalesce(c.level, 1), 1 + public.raid_log_days(me), 12) into lvl
  from public.profiles p left join public.pet_cards c on c.owner_id = p.id where p.id = me;
  dealt := least(greatest(coalesce(p_damage, 0), 0), public.raid_cap(greatest(lvl, 1)), floor(public.world_boss_share() * 0.6)::integer, r.hp);

  insert into public.world_boss_hits (week, user_id, day, claimed, damage) values (r.week, me, today, coalesce(p_damage, 0), dealt);
  update public.world_boss_weeks set hp = hp - dealt where week = r.week returning * into r;
  if r.hp <= 0 then
    update public.world_boss_weeks set status = 'won', won_at = now() where week = r.week returning * into r;
  end if;

  return jsonb_build_object('result', 'hit', 'damage', dealt, 'hp', r.hp, 'max_hp', r.max_hp, 'status', r.status);
end;
$$;

revoke all on function public.world_boss_state() from public, anon;
revoke all on function public.world_boss_hit(integer) from public, anon;
grant execute on function public.world_boss_state() to authenticated;
grant execute on function public.world_boss_hit(integer) to authenticated;

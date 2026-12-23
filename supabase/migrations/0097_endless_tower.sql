-- Endless tower: floor after floor, each harder than the last, with a board of pet names and highest
-- floors. Builds on 0080 (pet cards, friendships), 0085 (pet_cards.on_board) and 0089 (raid helpers for
-- "logged today" and "days logged"). Numbered 0097: 0095 sub pets, 0096 world boss, 0098 season and
-- 0099 monster of the day come from other work started the same day.
--
-- Fair by design (the game's rule: level makes a pet strong, money never does, and faking doesn't pay):
--   * Nothing about money is read or shown. A board row is a pet card (name, look, outfit, level) and
--     a floor. No usernames, because the Everyone board shows pets to strangers.
--   * Three tries a day, and only on a day the player logged something (raid_logged_today). Fifty
--     entries are still three tries.
--   * The app plays the fights; the server counts floors one at a time. A floor only counts when it is
--     the next one, at least 8 seconds after the last (a fight takes longer than that), at most 10 in
--     one try, and never above tower_cap(level). The level used is the pet card's, but never more than
--     1 + the days logged, so a made-up card level doesn't help. Same numbers as fico utils/tower.ts.
--
-- Online only, like friends and raids: every table is closed to direct reads and writes; the security
-- definer functions below are the only way in.

create table if not exists public.tower_players (
  owner_id uuid primary key references public.profiles(id) on delete cascade,
  best integer not null default 0 check (best >= 0),
  -- When the best floor was first reached: ties on the board go to whoever got there first.
  best_at timestamptz not null default now()
);

create table if not exists public.tower_runs (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null references public.profiles(id) on delete cascade,
  day date not null,
  start_floor integer not null check (start_floor >= 1),
  reached integer not null check (reached >= 0),
  open boolean not null default true,
  created_at timestamptz not null default now(),
  climbed_at timestamptz not null default now()
);
create index if not exists tower_runs_owner_day_idx on public.tower_runs (owner_id, day);

alter table public.tower_players enable row level security;
alter table public.tower_runs enable row level security;
-- No policies: nothing is readable or writable except through the functions below.

-- ---------- helpers (internal) ----------

-- The highest floor a level is believed to reach. Same as fico utils/tower.ts towerCap.
create or replace function public.tower_cap(p_level integer)
returns integer
language sql
immutable
as $$
  select 4 * (greatest(1, p_level) + 2) + 1
$$;

-- The level the server believes: the pet card's, but at most 1 + the days logged, and at most 12.
create or replace function public.tower_level(p_who uuid)
returns integer
language sql
stable
security definer
set search_path = public
as $$
  select greatest(1, least(
    coalesce((select c.level from public.pet_cards c where c.owner_id = p_who), 1),
    1 + public.raid_log_days(p_who),
    12
  ))
$$;

revoke all on function public.tower_level(uuid) from public, anon, authenticated;

-- ---------- what the app calls ----------

-- My place in the tower: best floor, where the next try starts, tries left today, whether I logged.
create or replace function public.tower_state()
returns table (best integer, start_floor integer, tries_left integer, logged_today boolean, cap integer)
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  v_best integer;
  v_used integer;
  v_logged boolean;
begin
  if me is null or not public.profile_is_active() then
    raise exception 'not signed in' using errcode = '42501';
  end if;
  select coalesce((select t.best from public.tower_players t where t.owner_id = me), 0) into v_best;
  select count(*)::integer into v_used from public.tower_runs r where r.owner_id = me and r.day = public.raid_today();
  v_logged := public.raid_logged_today(me);
  return query select
    v_best,
    (v_best / 5) * 5 + 1,
    case when v_logged then greatest(0, 3 - v_used) else 0 end,
    v_logged,
    public.tower_cap(public.tower_level(me));
end;
$$;

-- Start a try. Uses one of today's three, and closes any try still open. Returns the try's id and the
-- floor it starts on (the one after the last guardian beaten).
create or replace function public.tower_start()
returns table (run_id uuid, start_floor integer)
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  v_best integer;
  v_start integer;
  v_id uuid;
begin
  if me is null or not public.profile_is_active() then
    raise exception 'not signed in' using errcode = '42501';
  end if;
  if not public.raid_logged_today(me) then
    raise exception 'log something today to climb' using errcode = 'P0001';
  end if;
  -- One at a time per player, so two taps can't both take the last try.
  perform pg_advisory_xact_lock(hashtext('tower:' || me::text));
  if (select count(*) from public.tower_runs r where r.owner_id = me and r.day = public.raid_today()) >= 3 then
    raise exception 'no tries left today' using errcode = 'P0001';
  end if;
  update public.tower_runs set open = false where owner_id = me and open;
  select coalesce((select t.best from public.tower_players t where t.owner_id = me), 0) into v_best;
  v_start := (v_best / 5) * 5 + 1;
  insert into public.tower_runs (owner_id, day, start_floor, reached)
  values (me, public.raid_today(), v_start, v_start - 1)
  returning id into v_id;
  return query select v_id, v_start;
end;
$$;

-- A floor cleared in a try. Returns my best floor after it. Refused when it isn't the next floor, comes
-- too soon after the last one, or goes past what this try or this level can reach.
create or replace function public.tower_climb(p_run uuid, p_floor integer)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  r public.tower_runs%rowtype;
  v_best integer;
begin
  if me is null or not public.profile_is_active() then
    raise exception 'not signed in' using errcode = '42501';
  end if;
  select * into r from public.tower_runs where id = p_run and owner_id = me for update;
  if not found or not r.open then
    raise exception 'this try is over' using errcode = 'P0001';
  end if;
  if p_floor is null or p_floor <> r.reached + 1 then
    raise exception 'not the next floor' using errcode = 'P0001';
  end if;
  if p_floor - r.start_floor >= 10 or p_floor > public.tower_cap(public.tower_level(me)) then
    raise exception 'too high for this try' using errcode = 'P0001';
  end if;
  if now() - r.climbed_at < interval '8 seconds' then
    raise exception 'too fast' using errcode = 'P0001';
  end if;
  update public.tower_runs set reached = p_floor, climbed_at = now(), open = (p_floor - start_floor < 9) where id = r.id;
  insert into public.tower_players (owner_id, best, best_at) values (me, p_floor, now())
  on conflict (owner_id) do update set best = excluded.best, best_at = excluded.best_at
  where public.tower_players.best < excluded.best;
  select t.best into v_best from public.tower_players t where t.owner_id = me;
  return v_best;
end;
$$;

-- The try is over (the pet rested or ran away).
create or replace function public.tower_end(p_run uuid)
returns void
language sql
security definer
set search_path = public
as $$
  update public.tower_runs set open = false where id = p_run and owner_id = auth.uid()
$$;

-- scope: 'everyone' or 'friends'. Highest floor, all time. Top 50, plus your own row when you're further
-- down. rank is null for you when you're hidden on the Everyone board (pet_cards.on_board, from 0085).
create or replace function public.tower_board(p_scope text default 'everyone')
returns table (
  rank integer,
  pet_name text,
  look text,
  wearing text[],
  level integer,
  floor integer,
  is_me boolean
)
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
begin
  if me is null or not public.profile_is_active() then
    raise exception 'not signed in' using errcode = '42501';
  end if;
  if p_scope not in ('everyone', 'friends') then
    raise exception 'bad board' using errcode = '22023';
  end if;

  return query
  with players as (
    select p.id, (p.id = me) as mine
    from public.profiles p
    left join public.pet_cards c on c.owner_id = p.id
    where p.status = 'active'
      and (
        p.id = me
        or (p_scope = 'everyone' and coalesce(c.on_board, true) and btrim(coalesce(c.pet_name, '')) <> '')
        or (p_scope = 'friends' and exists (
          select 1 from public.friendships f
          where f.status = 'accepted'
            and ((f.requester_id = me and f.addressee_id = p.id) or (f.addressee_id = me and f.requester_id = p.id))
        ))
      )
  ),
  scored as (
    select
      pl.id,
      pl.mine,
      coalesce(nullif(btrim(c.pet_name), ''), 'Fico') as pet_name,
      coalesce(c.look, 'egg') as look,
      coalesce(c.wearing, '{}') as wearing,
      coalesce(c.level, 1) as level,
      coalesce(t.best, 0) as floor,
      coalesce(t.best_at, now()) as best_at,
      (p_scope = 'friends' or coalesce(c.on_board, true)) as ranked
    from players pl
    left join public.pet_cards c on c.owner_id = pl.id
    left join public.tower_players t on t.owner_id = pl.id
  ),
  placed as (
    select s.*, rank() over (order by s.floor desc)::integer as place,
      row_number() over (order by s.floor desc, s.best_at, s.id) as pos
    from scored s
    where s.ranked and (s.floor > 0 or s.mine)
  )
  select x.place, x.pet_name, x.look, x.wearing, x.level, x.floor, x.mine
  from (
    select pl.place, pl.pet_name, pl.look, pl.wearing, pl.level, pl.floor, pl.mine, pl.pos
    from placed pl
    where pl.pos <= 50 or pl.mine
    union all
    select null, s.pet_name, s.look, s.wearing, s.level, s.floor, s.mine, null
    from scored s
    where s.mine and not s.ranked
  ) x
  order by x.pos nulls last;
end;
$$;

revoke all on function public.tower_state() from public, anon;
revoke all on function public.tower_start() from public, anon;
revoke all on function public.tower_climb(uuid, integer) from public, anon;
revoke all on function public.tower_end(uuid) from public, anon;
revoke all on function public.tower_board(text) from public, anon;
grant execute on function public.tower_state() to authenticated;
grant execute on function public.tower_start() to authenticated;
grant execute on function public.tower_climb(uuid, integer) to authenticated;
grant execute on function public.tower_end(uuid) to authenticated;
grant execute on function public.tower_board(text) to authenticated;

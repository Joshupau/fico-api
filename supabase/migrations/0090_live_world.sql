-- The shared Map: pets of everyone who is there walk around together, and up to four of them fight a
-- land boss at the same time. Builds on 0080 (pet cards), 0084 (blocks) and 0089.
--
-- What other players can see, on purpose:
--   * Only people who chose to go online on the Map are in it, and only while they are there.
--   * Others see the pet card: pet name, look, clothes, level. Never the username, account id or
--     anything about money. A player is known to others by a random key that is only used here.
--   * People who blocked each other never see each other and never land in the same fight.
--   * There is no free text: the app sends a few fixed phrases.
--
-- Steps are sent phone to phone over private Supabase Realtime channels (nothing is stored). A channel
-- is one room of a land, at most 12 players, and only the players the server put in that room may
-- listen or send. Names and looks always come from the server, so a message can't make them up.
--
-- Fights work like live friend battles (0082): the server keeps who is in and which card each played,
-- and every phone replays the same turns from the same seed (fico utils/team-battle.ts).

create table if not exists public.world_players (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  key uuid not null unique default gen_random_uuid(),
  land text not null check (land in ('meadow', 'grove', 'lake', 'summit')),
  room integer not null check (room >= 1),
  seen_at timestamptz not null default now()
);
create index if not exists world_players_room_idx on public.world_players (land, room, seen_at);

create table if not exists public.world_fights (
  id uuid primary key default gen_random_uuid(),
  boss text not null check (boss in ('golem', 'ogre', 'leech', 'colossus')),
  land text not null,
  room integer not null,
  status text not null default 'lobby' check (status in ('lobby', 'on', 'ended')),
  -- The turn being picked now, and since when.
  turn integer not null default 1,
  turn_from timestamptz not null default now(),
  created_at timestamptz not null default now()
);
create index if not exists world_fights_room_idx on public.world_fights (land, room, status);

create table if not exists public.world_fight_players (
  fight_id uuid not null references public.world_fights(id) on delete cascade,
  seat integer not null check (seat between 0 and 3),
  user_id uuid not null references public.profiles(id) on delete cascade,
  -- Copied from the pet card when joining: {"name","look","wearing","level","hand"}
  pet jsonb not null,
  -- Out of the fight from this turn on (left, or gone quiet).
  left_turn integer,
  seen_at timestamptz not null default now(),
  primary key (fight_id, seat),
  unique (fight_id, user_id)
);
create index if not exists world_fight_players_user_idx on public.world_fight_players (user_id);

create table if not exists public.world_fight_moves (
  fight_id uuid not null references public.world_fights(id) on delete cascade,
  turn integer not null check (turn between 1 and 40),
  seat integer not null,
  card text not null check (length(card) <= 20),
  -- Filled in by the server for a player who went quiet.
  auto boolean not null default false,
  primary key (fight_id, turn, seat)
);

alter table public.world_players enable row level security;
alter table public.world_fights enable row level security;
alter table public.world_fight_players enable row level security;
alter table public.world_fight_moves enable row level security;
-- No policies: nothing is readable or writable except through the functions below.

-- ---------- helpers (internal) ----------

create or replace function public.world_boss_land(p_boss text)
returns text
language sql
immutable
as $$
  select case p_boss when 'golem' then 'meadow' when 'ogre' then 'grove' when 'leech' then 'lake' when 'colossus' then 'summit' end
$$;

create or replace function public.world_pet(p_who uuid)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select jsonb_build_object(
    'name', coalesce(c.pet_name, ''),
    'look', coalesce(c.look, 'egg'),
    'wearing', to_jsonb(coalesce(c.wearing, '{}')),
    'level', least(coalesce(c.level, 1), 12),
    'hand', to_jsonb(coalesce(c.hand, '{}'))
  )
  from public.profiles p left join public.pet_cards c on c.owner_id = p.id
  where p.id = p_who
$$;

create or replace function public.world_me()
returns uuid
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if auth.uid() is null or not public.profile_is_active() then
    raise exception 'not signed in' using errcode = '42501';
  end if;
  return auth.uid();
end;
$$;

-- Goes on to the next turn once everyone still in has played. The caller holds the fight's row lock.
create or replace function public.world_fight_advance(p_fight uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  f public.world_fights%rowtype;
begin
  select * into f from public.world_fights where id = p_fight;
  if f.status <> 'on' then return; end if;
  if not exists (select 1 from public.world_fight_players where fight_id = p_fight and left_turn is null) then
    update public.world_fights set status = 'ended' where id = p_fight;
    return;
  end if;
  if exists (
    select 1 from public.world_fight_players p
    where p.fight_id = p_fight and p.left_turn is null
      and not exists (select 1 from public.world_fight_moves m where m.fight_id = p_fight and m.turn = f.turn and m.seat = p.seat)
  ) then
    return;
  end if;
  update public.world_fights
  set turn = f.turn + 1, turn_from = now(), status = case when f.turn >= 40 then 'ended' else 'on' end
  where id = p_fight;
end;
$$;

-- Takes a player out of every lobby and fight, except one.
create or replace function public.world_fight_quit(p_who uuid, p_except uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  f record;
begin
  for f in
    select w.id, w.status, w.turn, p.seat
    from public.world_fight_players p join public.world_fights w on w.id = p.fight_id
    where p.user_id = p_who and p.left_turn is null and w.status <> 'ended' and w.id is distinct from p_except
    order by w.id
    for update of w
  loop
    if f.status = 'lobby' then
      delete from public.world_fight_players where fight_id = f.id and user_id = p_who;
      update public.world_fights set status = 'ended'
      where id = f.id and not exists (select 1 from public.world_fight_players where fight_id = f.id);
    else
      -- A card already played this turn still counts, so nobody sees a different turn.
      update public.world_fight_players
      set left_turn = f.turn + case when exists (select 1 from public.world_fight_moves m where m.fight_id = f.id and m.turn = f.turn and m.seat = f.seat) then 1 else 0 end
      where fight_id = f.id and user_id = p_who;
      perform public.world_fight_advance(f.id);
    end if;
  end loop;
end;
$$;

-- ---------- the map ----------

-- Go online in a land. Picks a room with a friend in it when there is one, else the first with space.
create or replace function public.world_join(p_land text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := public.world_me();
  spot integer;
  mine uuid;
begin
  if p_land not in ('meadow', 'grove', 'lake', 'summit') then
    raise exception 'no such land' using errcode = 'P0001';
  end if;
  perform pg_advisory_xact_lock(hashtext('world:' || p_land));
  delete from public.world_players where land = p_land and seen_at < now() - interval '10 minutes' and user_id <> me;
  delete from public.world_fights where created_at < now() - interval '1 day';

  with rooms as (
    select w.room, count(*) as n,
      bool_or(exists (
        select 1 from public.friendships f
        where f.status = 'accepted'
          and ((f.requester_id = me and f.addressee_id = w.user_id) or (f.addressee_id = me and f.requester_id = w.user_id))
      )) as has_friend
    from public.world_players w
    where w.land = p_land and w.user_id <> me and w.seen_at > now() - interval '60 seconds'
    group by w.room
  )
  select g.room into spot
  from generate_series(1, (select coalesce(max(room), 0) + 1 from rooms)) as g(room)
  left join rooms r on r.room = g.room
  where coalesce(r.n, 0) < 12
  order by coalesce(r.has_friend, false) desc, g.room
  limit 1;

  insert into public.world_players (user_id, land, room) values (me, p_land, spot)
  on conflict (user_id) do update set land = excluded.land, room = excluded.room, seen_at = now()
  returning key into mine;
  return jsonb_build_object('key', mine, 'room', spot);
end;
$$;

create or replace function public.world_leave()
returns void
language sql
security definer
set search_path = public
as $$
  delete from public.world_players where user_id = auth.uid()
$$;

-- "Still here", and who is in my room: their pets, and the boss parties waiting for more players.
create or replace function public.world_look()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := public.world_me();
  w public.world_players%rowtype;
begin
  update public.world_players set seen_at = now() where user_id = me returning * into w;
  if not found then return null; end if;
  return jsonb_build_object(
    'players', coalesce((
      select jsonb_agg((public.world_pet(o.user_id) - 'hand') || jsonb_build_object(
        'key', o.key,
        'friend', exists (
          select 1 from public.friendships f
          where f.status = 'accepted'
            and ((f.requester_id = me and f.addressee_id = o.user_id) or (f.addressee_id = me and f.requester_id = o.user_id))
        )
      ))
      from public.world_players o
      where o.land = w.land and o.room = w.room and o.user_id <> me
        and o.seen_at > now() - interval '60 seconds'
        and not public.social_blocked_pair(me, o.user_id)
    ), '[]'::jsonb),
    'parties', coalesce((
      select jsonb_agg(jsonb_build_object('boss', f.boss, 'count', (select count(*) from public.world_fight_players p where p.fight_id = f.id)))
      from public.world_fights f
      where f.land = w.land and f.room = w.room and f.status = 'lobby'
        and exists (select 1 from public.world_fight_players p where p.fight_id = f.id and p.seen_at > now() - interval '20 seconds')
        and (select count(*) from public.world_fight_players p where p.fight_id = f.id) < 4
        and not exists (select 1 from public.world_fight_players p where p.fight_id = f.id and (p.user_id = me or public.social_blocked_pair(me, p.user_id)))
    ), '[]'::jsonb)
  );
end;
$$;

-- ---------- boss fights together ----------

-- Join the party waiting at this boss in my room, or start one.
create or replace function public.world_fight_join(p_boss text)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := public.world_me();
  w public.world_players%rowtype;
  fight uuid;
begin
  select * into w from public.world_players where user_id = me and seen_at > now() - interval '60 seconds';
  if not found or w.land is distinct from public.world_boss_land(p_boss) then
    raise exception 'not at this boss' using errcode = 'P0001';
  end if;
  perform pg_advisory_xact_lock(hashtext('fight:' || w.land || ':' || w.room));
  delete from public.world_fight_players p using public.world_fights f
  where f.id = p.fight_id and f.status = 'lobby' and f.land = w.land and f.room = w.room
    and p.user_id <> me and p.seen_at < now() - interval '20 seconds';

  select f.id into fight from public.world_fights f
  where f.status = 'lobby' and f.boss = p_boss and f.land = w.land and f.room = w.room
    and (exists (select 1 from public.world_fight_players p where p.fight_id = f.id and p.user_id = me)
      or (select count(*) from public.world_fight_players p where p.fight_id = f.id) between 1 and 3)
    and not exists (select 1 from public.world_fight_players p where p.fight_id = f.id and public.social_blocked_pair(me, p.user_id))
  order by f.created_at limit 1
  for update;
  if fight is null then
    insert into public.world_fights (boss, land, room) values (p_boss, w.land, w.room) returning id into fight;
  end if;
  perform public.world_fight_quit(me, fight);
  insert into public.world_fight_players (fight_id, seat, user_id, pet)
  select fight, (select min(s) from generate_series(0, 3) s where not exists (select 1 from public.world_fight_players p where p.fight_id = fight and p.seat = s)), me, public.world_pet(me)
  on conflict (fight_id, user_id) do update set seen_at = now();
  return fight;
end;
$$;

-- The first player in the party starts it for everyone. Starting alone is fine.
create or replace function public.world_fight_start(p_fight uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := public.world_me();
begin
  perform 1 from public.world_fights where id = p_fight and status = 'lobby' for update;
  if not found then return; end if;
  if me is distinct from (select user_id from public.world_fight_players where fight_id = p_fight order by seat limit 1) then
    raise exception 'only the leader can start' using errcode = 'P0001';
  end if;
  update public.world_fights set status = 'on', turn = 1, turn_from = now() where id = p_fight;
end;
$$;

-- The fight as I may see it. Moves of the turn being picked show only who is ready, not the card.
create or replace function public.world_fight_state(p_fight uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := public.world_me();
  f public.world_fights%rowtype;
  mine integer;
begin
  select * into f from public.world_fights where id = p_fight for update;
  if not found then return null; end if;
  update public.world_fight_players set seen_at = now() where fight_id = p_fight and user_id = me returning seat into mine;
  if mine is null then return null; end if;
  if f.status = 'lobby' then
    delete from public.world_fight_players where fight_id = p_fight and seen_at < now() - interval '20 seconds';
  elsif f.status = 'on' and f.turn_from < now() - interval '45 seconds' then
    -- Someone went quiet. The first time a Little Flap is played for them; the second time they are out.
    update public.world_fight_players p set left_turn = f.turn
    where p.fight_id = p_fight and p.left_turn is null
      and not exists (select 1 from public.world_fight_moves m where m.fight_id = p_fight and m.turn = f.turn and m.seat = p.seat)
      and exists (select 1 from public.world_fight_moves m where m.fight_id = p_fight and m.turn = f.turn - 1 and m.seat = p.seat and m.auto);
    insert into public.world_fight_moves (fight_id, turn, seat, card, auto)
    select p_fight, f.turn, p.seat, 'flap', true from public.world_fight_players p
    where p.fight_id = p_fight and p.left_turn is null
    on conflict do nothing;
    perform public.world_fight_advance(p_fight);
    select * into f from public.world_fights where id = p_fight;
  end if;
  return jsonb_build_object(
    'id', f.id,
    'boss', f.boss,
    'status', f.status,
    'turn', f.turn,
    'me', mine,
    'players', (
      select jsonb_agg(p.pet || jsonb_build_object('seat', p.seat, 'left_turn', p.left_turn) order by p.seat)
      from public.world_fight_players p where p.fight_id = p_fight
    ),
    'moves', coalesce((
      select jsonb_agg(jsonb_build_object('turn', m.turn, 'seat', m.seat, 'card', case when m.turn < f.turn or m.seat = mine then m.card end) order by m.turn, m.seat)
      from public.world_fight_moves m where m.fight_id = p_fight
    ), '[]'::jsonb)
  );
end;
$$;

-- Play a card for this turn. 'flap' always works; 'rest' is what a knocked-out pet sends.
create or replace function public.world_fight_move(p_fight uuid, p_turn integer, p_card text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := public.world_me();
  f public.world_fights%rowtype;
  p public.world_fight_players%rowtype;
  hand jsonb;
begin
  select * into f from public.world_fights where id = p_fight for update;
  select * into p from public.world_fight_players where fight_id = p_fight and user_id = me and left_turn is null;
  if p.user_id is null or f.status <> 'on' then
    raise exception 'fight not on' using errcode = 'P0001';
  end if;
  -- Too late: the turn went on without it.
  if p_turn is distinct from f.turn then return; end if;
  hand := coalesce(p.pet -> 'hand', '[]'::jsonb);
  if p_card not in ('flap', 'rest') and not (hand ? p_card)
     and not (jsonb_array_length(hand) = 0 and p_card in ('peck', 'coin', 'umbrella', 'merienda')) then
    raise exception 'card not in hand' using errcode = 'P0001';
  end if;
  insert into public.world_fight_moves (fight_id, turn, seat, card) values (p_fight, p_turn, p.seat, p_card) on conflict do nothing;
  perform public.world_fight_advance(p_fight);
end;
$$;

create or replace function public.world_fight_leave()
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  perform public.world_fight_quit(public.world_me(), null);
end;
$$;

-- ---------- who may use a channel ----------

-- 'world:<land>:<room>' for the players in that room, 'fight:<id>' for the players in that fight.
create or replace function public.world_topic_ok(p_topic text)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (select 1 from public.world_players w where w.user_id = auth.uid() and 'world:' || w.land || ':' || w.room = p_topic)
    or exists (select 1 from public.world_fight_players p where p.user_id = auth.uid() and p.left_turn is null and 'fight:' || p.fight_id = p_topic)
$$;

do $$
begin
  if to_regclass('realtime.messages') is not null then
    execute 'drop policy if exists world_listen on realtime.messages';
    execute 'create policy world_listen on realtime.messages for select to authenticated using (realtime.messages.extension = ''broadcast'' and public.world_topic_ok(realtime.topic()))';
    execute 'drop policy if exists world_send on realtime.messages';
    execute 'create policy world_send on realtime.messages for insert to authenticated with check (realtime.messages.extension = ''broadcast'' and public.world_topic_ok(realtime.topic()))';
  end if;
end;
$$;

revoke all on function public.world_pet(uuid) from public, anon, authenticated;
revoke all on function public.world_me() from public, anon, authenticated;
revoke all on function public.world_fight_advance(uuid) from public, anon, authenticated;
revoke all on function public.world_fight_quit(uuid, uuid) from public, anon, authenticated;
revoke all on function public.world_topic_ok(text) from public, anon;
revoke all on function public.world_join(text) from public, anon;
revoke all on function public.world_leave() from public, anon;
revoke all on function public.world_look() from public, anon;
revoke all on function public.world_fight_join(text) from public, anon;
revoke all on function public.world_fight_start(uuid) from public, anon;
revoke all on function public.world_fight_state(uuid) from public, anon;
revoke all on function public.world_fight_move(uuid, integer, text) from public, anon;
revoke all on function public.world_fight_leave() from public, anon;
grant execute on function public.world_topic_ok(text) to authenticated;
grant execute on function public.world_join(text) to authenticated;
grant execute on function public.world_leave() to authenticated;
grant execute on function public.world_look() to authenticated;
grant execute on function public.world_fight_join(text) to authenticated;
grant execute on function public.world_fight_start(uuid) to authenticated;
grant execute on function public.world_fight_state(uuid) to authenticated;
grant execute on function public.world_fight_move(uuid, integer, text) to authenticated;
grant execute on function public.world_fight_leave() to authenticated;

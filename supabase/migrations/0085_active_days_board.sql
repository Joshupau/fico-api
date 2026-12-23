-- Most active days: a leaderboard of the pets whose owners use Fico on the most days. Builds on 0080. Numbered 0085 because 0084 is friend chat.
--
-- Nothing about money is shown or used. A row is a pet card (pet name, look, outfit, level) and a
-- count of days. No usernames either, because the Everyone board shows people to strangers.
--
-- Days are counted here on the server from when entries were made, the same way the app's pet counts a
-- logged day (fico utils/pet.ts logDays): the day an entry was made counts, and so does the day it is
-- dated when that is at most 3 days earlier. Fifty entries on one day are still one day, and typing in
-- old entries doesn't fill old days, so making things up doesn't move anyone up. "Nothing spent" days
-- are left out: they are only said, not logged.
--
-- Everyone board: all active players with a named pet and at least one day, unless they chose to hide. Friends board: you
-- and your accepted friends (they already see your pet card). You always get your own row back.

alter table public.pet_cards
  add column if not exists on_board boolean not null default true;

-- Days a player logged something, as Manila dates. Internal: not callable from the app.
create or replace function public.board_log_days(p_from date)
returns table (owner_id uuid, day date)
language sql
stable
security definer
set search_path = public
as $$
  with t as (
    select
      tr.owner_id,
      (tr.created_at at time zone 'Asia/Manila')::date as made,
      (tr.date at time zone 'Asia/Manila')::date as dated
    from public.transactions tr
    where tr.created_at >= (p_from - 3)::timestamp at time zone 'Asia/Manila'
  )
  select owner_id, made from t where made >= p_from
  union
  select owner_id, dated from t where made - dated between 1 and 3 and dated >= p_from
$$;

-- scope: 'everyone' or 'friends'. period: 'month' (this calendar month in Manila) or 'all'.
-- Top 50, plus your own row when you're further down. rank is null for you when you're hidden on the
-- Everyone board. on_board is only filled on your own row.
create or replace function public.social_leaderboard(p_scope text default 'everyone', p_period text default 'month')
returns table (
  rank integer,
  pet_name text,
  look text,
  wearing text[],
  level integer,
  days integer,
  is_me boolean,
  on_board boolean
)
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  v_from date := case when p_period = 'all' then date '2000-01-01'
                      else date_trunc('month', now() at time zone 'Asia/Manila')::date end;
begin
  if me is null or not public.profile_is_active() then
    raise exception 'not signed in' using errcode = '42501';
  end if;
  if p_scope not in ('everyone', 'friends') or p_period not in ('month', 'all') then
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
  counted as (
    select d.owner_id, count(*)::integer as n
    from public.board_log_days(v_from) d
    join players pl on pl.id = d.owner_id
    group by d.owner_id
  ),
  scored as (
    select
      pl.id,
      pl.mine,
      coalesce(nullif(btrim(c.pet_name), ''), 'Fico') as pet_name,
      coalesce(c.look, 'egg') as look,
      coalesce(c.wearing, '{}') as wearing,
      coalesce(c.level, 1) as level,
      coalesce(k.n, 0) as days,
      -- Hidden on the Everyone board: you still see your own days, without a place.
      (p_scope = 'friends' or coalesce(c.on_board, true)) as ranked,
      coalesce(c.on_board, true) as shown
    from players pl
    left join public.pet_cards c on c.owner_id = pl.id
    left join counted k on k.owner_id = pl.id
  ),
  placed as (
    select s.*, rank() over (order by s.days desc)::integer as place,
      row_number() over (order by s.days desc, s.level desc, s.pet_name, s.id) as pos
    from scored s
    where s.ranked and (s.days > 0 or s.mine)
  )
  select x.place, x.pet_name, x.look, x.wearing, x.level, x.days, x.mine, case when x.mine then x.shown end
  from (
    select pl.place, pl.pet_name, pl.look, pl.wearing, pl.level, pl.days, pl.mine, pl.shown, pl.pos
    from placed pl
    where pl.pos <= 50 or pl.mine
    union all
    select null, s.pet_name, s.look, s.wearing, s.level, s.days, s.mine, s.shown, null
    from scored s
    where s.mine and not s.ranked
  ) x
  order by x.pos nulls last;
end;
$$;

-- Show or hide my pet on the Everyone board. Friends still see it on the Friends board.
create or replace function public.social_set_on_board(p_show boolean)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null or not public.profile_is_active() then
    raise exception 'not signed in' using errcode = '42501';
  end if;
  insert into public.pet_cards (owner_id, on_board) values (auth.uid(), coalesce(p_show, true))
  on conflict (owner_id) do update set on_board = excluded.on_board;
end;
$$;

revoke all on function public.board_log_days(date) from public, anon, authenticated;
revoke all on function public.social_leaderboard(text, text) from public, anon;
revoke all on function public.social_set_on_board(boolean) from public, anon;
grant execute on function public.social_leaderboard(text, text) to authenticated;
grant execute on function public.social_set_on_board(boolean) to authenticated;

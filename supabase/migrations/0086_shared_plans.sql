-- Plans with friends: save money together for something, or plan and split the costs of an event or trip.
--
-- Two kinds of plan:
--   'save'  : a shared savings target. Each person records what they put aside ('save' entries).
--   'event' : a shared budget (optional lines, like Hotel ₱6,000 and Food ₱3,000) and the costs as
--             they happen ('expense' entries: who paid, and each person's share). Members settle up
--             with 'settle' entries (A paid B back).
--
-- Fico keeps track of the shared money; it never moves money between people. A plan's members see
-- only what is added to that plan: never anyone's wallets, budgets or other spending. A person's own
-- wallets change only when they choose to log their part there from the app (as an ordinary expense,
-- transfer or lending row in their own account), so nothing is counted twice.
--
-- Nothing here gives XP or makes a pet stronger (game rule: level, never money).
--
-- Every read and write goes through the security definer functions below, which check that the
-- caller is a member. Only accepted friends can be invited. Online only (skipped in the on-device
-- database, like the other friends migrations).

create table if not exists public.shared_plans (
  id uuid primary key default gen_random_uuid(),
  created_by uuid not null references public.profiles(id) on delete cascade,
  kind text not null check (kind in ('save', 'event')),
  name text not null check (length(btrim(name)) between 1 and 40),
  emoji text not null default '' check (length(emoji) <= 8),
  -- save: the savings target; event: the total budget. Optional for both.
  target numeric(14, 2) check (target is null or target > 0),
  event_date date,
  currency text not null default 'PHP' check (length(currency) = 3),
  status text not null default 'active' check (status in ('active', 'done')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

drop trigger if exists set_shared_plans_updated_at on public.shared_plans;
create trigger set_shared_plans_updated_at
  before update on public.shared_plans
  for each row execute function public.set_updated_at();

create table if not exists public.shared_plan_members (
  plan_id uuid not null references public.shared_plans(id) on delete cascade,
  member_id uuid not null references public.profiles(id) on delete cascade,
  status text not null default 'invited' check (status in ('invited', 'joined')),
  invited_by uuid references public.profiles(id) on delete set null,
  created_at timestamptz not null default now(),
  joined_at timestamptz,
  primary key (plan_id, member_id)
);

create index if not exists shared_plan_members_member_idx on public.shared_plan_members (member_id);

-- Budget lines for an event plan.
create table if not exists public.shared_plan_lines (
  id uuid primary key default gen_random_uuid(),
  plan_id uuid not null references public.shared_plans(id) on delete cascade,
  name text not null check (length(btrim(name)) between 1 and 30),
  amount numeric(14, 2) not null check (amount > 0),
  position integer not null default 0
);

create index if not exists shared_plan_lines_plan_idx on public.shared_plan_lines (plan_id);

create table if not exists public.shared_plan_entries (
  id uuid primary key default gen_random_uuid(),
  plan_id uuid not null references public.shared_plans(id) on delete cascade,
  kind text not null check (kind in ('save', 'expense', 'settle')),
  amount numeric(14, 2) not null check (amount > 0 and amount < 1000000000),
  title text not null default '' check (length(title) <= 60),
  line_id uuid references public.shared_plan_lines(id) on delete set null,
  -- save: who saved; expense: who paid; settle: who paid the other back.
  paid_by uuid not null references public.profiles(id) on delete cascade,
  -- settle only: who got the money.
  paid_to uuid references public.profiles(id) on delete cascade,
  date date not null default current_date,
  created_by uuid not null references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  check ((kind = 'settle') = (paid_to is not null)),
  check (paid_to is null or paid_to <> paid_by)
);

create index if not exists shared_plan_entries_plan_idx on public.shared_plan_entries (plan_id, date desc, created_at desc);

-- Each person's share of an expense. They add up to the expense's amount.
create table if not exists public.shared_plan_shares (
  entry_id uuid not null references public.shared_plan_entries(id) on delete cascade,
  member_id uuid not null references public.profiles(id) on delete cascade,
  amount numeric(14, 2) not null check (amount >= 0),
  primary key (entry_id, member_id)
);

-- No direct access: the functions below are the only way in.
alter table public.shared_plans enable row level security;
alter table public.shared_plan_members enable row level security;
alter table public.shared_plan_lines enable row level security;
alter table public.shared_plan_entries enable row level security;
alter table public.shared_plan_shares enable row level security;

-- ---------- helpers ----------

create or replace function public.shared_plan_is_member(p_plan uuid, p_who uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (select 1 from public.shared_plan_members where plan_id = p_plan and member_id = p_who and status = 'joined')
$$;

create or replace function public.shared_plan_guard(p_plan uuid)
returns uuid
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
  if not public.shared_plan_is_member(p_plan, me) then
    raise exception 'not in this plan' using errcode = '42501';
  end if;
  return me;
end;
$$;

-- The other person in one of my accepted friendships.
create or replace function public.shared_plan_friend(p_friendship uuid)
returns uuid
language sql
stable
security definer
set search_path = public
as $$
  select case when f.requester_id = auth.uid() then f.addressee_id else f.requester_id end
  from public.friendships f
  join public.profiles p on p.id = case when f.requester_id = auth.uid() then f.addressee_id else f.requester_id end
  where f.id = p_friendship
    and f.status = 'accepted'
    and (f.requester_id = auth.uid() or f.addressee_id = auth.uid())
    and p.status = 'active'
$$;

-- Money each member is up (+) or down (-): paid for others minus their own shares, plus money they
-- sent back minus money they got back. Savings don't count here: they're nobody's debt.
create or replace function public.shared_plan_balances(p_plan uuid)
returns table (member_id uuid, balance numeric)
language sql
stable
security definer
set search_path = public
as $$
  select m.member_id,
    round(
      coalesce((select sum(e.amount) from public.shared_plan_entries e where e.plan_id = p_plan and e.kind in ('expense', 'settle') and e.paid_by = m.member_id), 0)
      - coalesce((select sum(s.amount) from public.shared_plan_shares s join public.shared_plan_entries e on e.id = s.entry_id where e.plan_id = p_plan and s.member_id = m.member_id), 0)
      - coalesce((select sum(e.amount) from public.shared_plan_entries e where e.plan_id = p_plan and e.kind = 'settle' and e.paid_to = m.member_id), 0),
    2)
  from public.shared_plan_members m
  where m.plan_id = p_plan
$$;

revoke execute on function public.shared_plan_is_member(uuid, uuid) from public, anon, authenticated;
revoke execute on function public.shared_plan_guard(uuid) from public, anon, authenticated;
revoke execute on function public.shared_plan_friend(uuid) from public, anon, authenticated;
revoke execute on function public.shared_plan_balances(uuid) from public, anon, authenticated;

-- ---------- reads ----------

-- My plans, and plans I'm invited to, with their totals.
create or replace function public.shared_plans_list()
returns table (
  id uuid,
  kind text,
  name text,
  emoji text,
  target numeric,
  event_date date,
  currency text,
  status text,
  my_status text,
  invited_by text,
  members integer,
  usernames text[],
  saved numeric,
  spent numeric,
  my_saved numeric,
  my_balance numeric,
  updated_at timestamptz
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
  return query
  select p.id, p.kind, p.name, p.emoji, p.target, p.event_date, p.currency, p.status,
    mine.status,
    (select pr.username from public.profiles pr where pr.id = mine.invited_by),
    (select count(*)::int from public.shared_plan_members m where m.plan_id = p.id and m.status = 'joined'),
    (select array_agg(pr.username order by m.created_at) from public.shared_plan_members m join public.profiles pr on pr.id = m.member_id where m.plan_id = p.id and m.status = 'joined'),
    -- Totals only for members; an invite shows the plan's name and who asked.
    case when mine.status = 'joined' then coalesce((select sum(e.amount) from public.shared_plan_entries e where e.plan_id = p.id and e.kind = 'save'), 0) end,
    case when mine.status = 'joined' then coalesce((select sum(e.amount) from public.shared_plan_entries e where e.plan_id = p.id and e.kind = 'expense'), 0) end,
    case when mine.status = 'joined' then coalesce((select sum(e.amount) from public.shared_plan_entries e where e.plan_id = p.id and e.kind = 'save' and e.paid_by = me), 0) end,
    case when mine.status = 'joined' then (select b.balance from public.shared_plan_balances(p.id) b where b.member_id = me) end,
    greatest(p.updated_at, coalesce((select max(e.created_at) from public.shared_plan_entries e where e.plan_id = p.id), p.updated_at))
  from public.shared_plan_members mine
  join public.shared_plans p on p.id = mine.plan_id
  where mine.member_id = me
  order by (mine.status = 'joined'), p.status, 17 desc;
end;
$$;

-- One plan: members (username, pet card look, share of savings, balance), budget lines, entries.
create or replace function public.shared_plan_get(p_plan uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  me uuid := public.shared_plan_guard(p_plan);
begin
  return jsonb_build_object(
    'me', me,
    'plan', (select to_jsonb(p) - 'updated_at' from public.shared_plans p where p.id = p_plan),
    'members', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', m.member_id,
        'username', pr.username,
        'status', m.status,
        'pet_name', coalesce(c.pet_name, ''),
        'look', coalesce(c.look, 'egg'),
        'wearing', coalesce(to_jsonb(c.wearing), '[]'::jsonb),
        'level', coalesce(c.level, 1),
        'saved', coalesce((select sum(e.amount) from public.shared_plan_entries e where e.plan_id = p_plan and e.kind = 'save' and e.paid_by = m.member_id), 0),
        'balance', coalesce((select b.balance from public.shared_plan_balances(p_plan) b where b.member_id = m.member_id), 0)
      ) order by m.status desc, m.created_at)
      from public.shared_plan_members m
      join public.profiles pr on pr.id = m.member_id
      left join public.pet_cards c on c.owner_id = m.member_id
      where m.plan_id = p_plan
    ), '[]'::jsonb),
    'lines', coalesce((
      select jsonb_agg(jsonb_build_object('id', l.id, 'name', l.name, 'amount', l.amount) order by l.position, l.name)
      from public.shared_plan_lines l where l.plan_id = p_plan
    ), '[]'::jsonb),
    'entries', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', e.id, 'kind', e.kind, 'amount', e.amount, 'title', e.title, 'line_id', e.line_id,
        'paid_by', e.paid_by, 'paid_to', e.paid_to, 'date', e.date, 'created_by', e.created_by, 'created_at', e.created_at,
        'shares', coalesce((select jsonb_object_agg(s.member_id::text, s.amount) from public.shared_plan_shares s where s.entry_id = e.id), '{}'::jsonb)
      ) order by e.date desc, e.created_at desc)
      from (select * from public.shared_plan_entries where plan_id = p_plan order by date desc, created_at desc limit 300) e
    ), '[]'::jsonb)
  );
end;
$$;

-- ---------- changes ----------

-- Start a plan and invite friends (friendship ids from social_friends). Returns the plan id.
create or replace function public.shared_plan_create(
  p_kind text,
  p_name text,
  p_emoji text default '',
  p_target numeric default null,
  p_event_date date default null,
  p_currency text default 'PHP',
  p_friends uuid[] default '{}',
  p_lines jsonb default '[]'
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  plan uuid;
  f uuid;
  them uuid;
begin
  if me is null or not public.profile_is_active() then
    raise exception 'not signed in' using errcode = '42501';
  end if;
  if (select count(*) from public.shared_plan_members m join public.shared_plans p on p.id = m.plan_id
      where m.member_id = me and p.status = 'active') >= 30 then
    raise exception 'too many plans' using errcode = 'P0001';
  end if;
  if cardinality(coalesce(p_friends, '{}')) > 19 then
    raise exception 'a plan holds up to 20 people' using errcode = 'P0001';
  end if;
  insert into public.shared_plans (created_by, kind, name, emoji, target, event_date, currency)
  values (me, p_kind, btrim(p_name), coalesce(p_emoji, ''), p_target, p_event_date, coalesce(upper(p_currency), 'PHP'))
  returning id into plan;
  insert into public.shared_plan_members (plan_id, member_id, status, invited_by, joined_at) values (plan, me, 'joined', me, now());
  foreach f in array coalesce(p_friends, '{}') loop
    them := public.shared_plan_friend(f);
    if them is not null then
      insert into public.shared_plan_members (plan_id, member_id, invited_by) values (plan, them, me) on conflict do nothing;
    end if;
  end loop;
  if p_kind = 'event' then
    perform public.shared_plan_set_lines(plan, p_lines);
  end if;
  return plan;
end;
$$;

-- Edit the name, emoji, target, date or status (done/active). Any member can.
create or replace function public.shared_plan_update(
  p_plan uuid,
  p_name text,
  p_emoji text,
  p_target numeric,
  p_event_date date,
  p_status text default 'active'
)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  perform public.shared_plan_guard(p_plan);
  update public.shared_plans
  set name = btrim(p_name), emoji = coalesce(p_emoji, ''), target = p_target, event_date = p_event_date, status = coalesce(p_status, 'active')
  where id = p_plan;
end;
$$;

-- Replace the budget lines: [{id?, name, amount}]. Lines left out are removed (their costs stay, unlinked).
create or replace function public.shared_plan_set_lines(p_plan uuid, p_lines jsonb)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  l jsonb;
  i integer := 0;
  keep uuid[] := '{}';
  line uuid;
begin
  perform public.shared_plan_guard(p_plan);
  if jsonb_typeof(coalesce(p_lines, '[]')) <> 'array' or jsonb_array_length(coalesce(p_lines, '[]')) > 30 then
    raise exception 'up to 30 budget lines' using errcode = 'P0001';
  end if;
  for l in select * from jsonb_array_elements(coalesce(p_lines, '[]')) loop
    i := i + 1;
    line := nullif(l->>'id', '')::uuid;
    if line is not null and exists (select 1 from public.shared_plan_lines where id = line and plan_id = p_plan) then
      update public.shared_plan_lines set name = btrim(l->>'name'), amount = (l->>'amount')::numeric, position = i where id = line;
    else
      insert into public.shared_plan_lines (plan_id, name, amount, position) values (p_plan, btrim(l->>'name'), (l->>'amount')::numeric, i) returning id into line;
    end if;
    keep := keep || line;
  end loop;
  delete from public.shared_plan_lines where plan_id = p_plan and not (id = any (keep));
end;
$$;

-- Invite more of my friends to a plan I'm in.
create or replace function public.shared_plan_invite(p_plan uuid, p_friends uuid[])
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := public.shared_plan_guard(p_plan);
  f uuid;
  them uuid;
  added integer := 0;
begin
  if (select count(*) from public.shared_plan_members where plan_id = p_plan) + cardinality(coalesce(p_friends, '{}')) > 20 then
    raise exception 'a plan holds up to 20 people' using errcode = 'P0001';
  end if;
  foreach f in array coalesce(p_friends, '{}') loop
    them := public.shared_plan_friend(f);
    if them is not null then
      insert into public.shared_plan_members (plan_id, member_id, invited_by) values (p_plan, them, me) on conflict do nothing;
      if found then added := added + 1; end if;
    end if;
  end loop;
  return added;
end;
$$;

-- Join (true) or turn down (false) an invite.
create or replace function public.shared_plan_respond(p_plan uuid, p_accept boolean)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
begin
  if me is null or not public.profile_is_active() then
    raise exception 'not signed in' using errcode = '42501';
  end if;
  if p_accept then
    update public.shared_plan_members set status = 'joined', joined_at = now() where plan_id = p_plan and member_id = me and status = 'invited';
  else
    delete from public.shared_plan_members where plan_id = p_plan and member_id = me and status = 'invited';
  end if;
end;
$$;

-- Leave a plan, or take back an invite I sent. You can leave once you're settled up (balance 0) and
-- no one's waiting on you. The last person to leave deletes the plan.
-- Returns 'left', 'deleted' or 'not_settled'.
create or replace function public.shared_plan_leave(p_plan uuid, p_who uuid default null)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := public.shared_plan_guard(p_plan);
  who uuid := coalesce(p_who, me);
begin
  if who <> me then
    -- Only an invite that hasn't been answered can be taken back for someone else.
    delete from public.shared_plan_members where plan_id = p_plan and member_id = who and status = 'invited';
    return 'left';
  end if;
  if coalesce((select b.balance from public.shared_plan_balances(p_plan) b where b.member_id = me), 0) <> 0 then
    return 'not_settled';
  end if;
  -- Their shares stay in the history; everyone's balance is still right because theirs is 0.
  delete from public.shared_plan_members where plan_id = p_plan and member_id = me;
  if not exists (select 1 from public.shared_plan_members where plan_id = p_plan and status = 'joined') then
    delete from public.shared_plans where id = p_plan;
    return 'deleted';
  end if;
  return 'left';
end;
$$;

-- Delete a whole plan. Only the person who started it, and only when everyone is settled up.
create or replace function public.shared_plan_delete(p_plan uuid)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := public.shared_plan_guard(p_plan);
begin
  if not exists (select 1 from public.shared_plans where id = p_plan and created_by = me) then
    raise exception 'only the person who started the plan can delete it' using errcode = '42501';
  end if;
  if exists (select 1 from public.shared_plan_balances(p_plan) b where b.balance <> 0) then
    return 'not_settled';
  end if;
  delete from public.shared_plans where id = p_plan;
  return 'deleted';
end;
$$;

-- Add a saving, a cost, or a settle-up. Returns the entry id.
--   save:    p_paid_by must be me (you only record your own savings).
--   expense: p_paid_by is any member; p_shares = {"<member id>": amount, ...} adding up to p_amount.
--   settle:  me must be p_paid_by or p_paid_to.
create or replace function public.shared_plan_add_entry(
  p_plan uuid,
  p_kind text,
  p_amount numeric,
  p_title text default '',
  p_paid_by uuid default null,
  p_paid_to uuid default null,
  p_shares jsonb default '{}',
  p_line uuid default null,
  p_date date default null
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := public.shared_plan_guard(p_plan);
  payer uuid := coalesce(p_paid_by, me);
  entry uuid;
  k text;
  total numeric := 0;
begin
  if p_amount is null or p_amount <= 0 then
    raise exception 'enter an amount' using errcode = 'P0001';
  end if;
  if not public.shared_plan_is_member(p_plan, payer) or (p_paid_to is not null and not public.shared_plan_is_member(p_plan, p_paid_to)) then
    raise exception 'that person is not in this plan' using errcode = 'P0001';
  end if;
  if p_kind = 'save' and payer <> me then
    raise exception 'you can only add your own savings' using errcode = 'P0001';
  end if;
  if p_kind = 'settle' and (p_paid_to is null or me not in (payer, p_paid_to)) then
    raise exception 'a settle-up must be between you and someone else' using errcode = 'P0001';
  end if;
  if p_kind = 'expense' then
    if jsonb_typeof(coalesce(p_shares, '{}')) <> 'object' or p_shares = '{}'::jsonb then
      raise exception 'pick who this cost is for' using errcode = 'P0001';
    end if;
    for k in select jsonb_object_keys(p_shares) loop
      if not public.shared_plan_is_member(p_plan, k::uuid) then
        raise exception 'that person is not in this plan' using errcode = 'P0001';
      end if;
      if (p_shares->>k)::numeric < 0 then
        raise exception 'a share can''t be negative' using errcode = 'P0001';
      end if;
      total := total + round((p_shares->>k)::numeric, 2);
    end loop;
    if abs(total - round(p_amount, 2)) > 0.009 then
      raise exception 'the shares must add up to the amount' using errcode = 'P0001';
    end if;
  end if;
  if p_line is not null and not exists (select 1 from public.shared_plan_lines where id = p_line and plan_id = p_plan) then
    raise exception 'that budget line is not in this plan' using errcode = 'P0001';
  end if;
  if (select count(*) from public.shared_plan_entries where plan_id = p_plan) >= 2000 then
    raise exception 'this plan is full' using errcode = 'P0001';
  end if;

  insert into public.shared_plan_entries (plan_id, kind, amount, title, line_id, paid_by, paid_to, date, created_by)
  values (p_plan, p_kind, round(p_amount, 2), left(btrim(coalesce(p_title, '')), 60),
          case when p_kind = 'expense' then p_line end,
          payer, case when p_kind = 'settle' then p_paid_to end,
          coalesce(p_date, current_date), me)
  returning id into entry;

  if p_kind = 'expense' then
    insert into public.shared_plan_shares (entry_id, member_id, amount)
    select entry, key::uuid, round(value::numeric, 2) from jsonb_each_text(p_shares) where value::numeric > 0;
  end if;
  update public.shared_plans set updated_at = now() where id = p_plan;
  return entry;
end;
$$;

-- Delete an entry I added.
create or replace function public.shared_plan_delete_entry(p_entry uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  plan uuid;
begin
  select plan_id into plan from public.shared_plan_entries where id = p_entry;
  if plan is null then return; end if;
  perform public.shared_plan_guard(plan);
  delete from public.shared_plan_entries where id = p_entry and created_by = auth.uid();
  if not found then
    raise exception 'only the person who added it can delete it' using errcode = '42501';
  end if;
end;
$$;

do $$
declare
  fn text;
begin
  foreach fn in array array[
    'shared_plans_list()',
    'shared_plan_get(uuid)',
    'shared_plan_create(text, text, text, numeric, date, text, uuid[], jsonb)',
    'shared_plan_update(uuid, text, text, numeric, date, text)',
    'shared_plan_set_lines(uuid, jsonb)',
    'shared_plan_invite(uuid, uuid[])',
    'shared_plan_respond(uuid, boolean)',
    'shared_plan_leave(uuid, uuid)',
    'shared_plan_delete(uuid)',
    'shared_plan_add_entry(uuid, text, numeric, text, uuid, uuid, jsonb, uuid, date)',
    'shared_plan_delete_entry(uuid)'
  ] loop
    execute format('revoke execute on function public.%s from public, anon', fn);
    execute format('grant execute on function public.%s to authenticated', fn);
  end loop;
end;
$$;

notify pgrst, 'reload schema';

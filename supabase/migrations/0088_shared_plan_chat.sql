-- Group chat inside each plan with friends (0086): everyone who has joined the plan can read and write.
--
-- - New members see the whole chat, like the plan's costs and savings: it's the plan's history.
-- - Leaving a plan (or being an invite that was taken back) ends access. Messages you sent stay, under
--   your username, like the costs you added.
-- - Blocking (social_blocks from 0084) works per person: you never see messages from someone you
--   blocked or who blocked you, and they never see yours. Neither of you leaves the plan, because the
--   shared money still has to add up. Muting someone only stops pop-ups and push for their messages.
-- - Each message is pushed to the others in the plan (needs 0087's social_push; skipped without it).
-- Online only (skipped in the on-device database).

create table if not exists public.shared_plan_messages (
  id uuid primary key default gen_random_uuid(),
  plan_id uuid not null references public.shared_plans(id) on delete cascade,
  sender_id uuid not null references public.profiles(id) on delete cascade,
  body text not null check (length(btrim(body)) between 1 and 500),
  created_at timestamptz not null default now()
);
create index if not exists shared_plan_messages_plan_idx on public.shared_plan_messages (plan_id, created_at desc);
create index if not exists shared_plan_messages_sender_idx on public.shared_plan_messages (sender_id, created_at desc);

-- How far each member has read, for the unread count.
create table if not exists public.shared_plan_reads (
  plan_id uuid not null references public.shared_plans(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  read_at timestamptz not null default now(),
  primary key (plan_id, user_id)
);

alter table public.shared_plan_messages enable row level security;
alter table public.shared_plan_reads enable row level security;

-- Read (and so Realtime): joined members, never across a block. Writes go through the functions below.
drop policy if exists shared_plan_messages_select on public.shared_plan_messages;
create policy shared_plan_messages_select on public.shared_plan_messages
  for select using (
    public.profile_is_active()
    and exists (select 1 from public.shared_plan_members m where m.plan_id = shared_plan_messages.plan_id and m.member_id = auth.uid() and m.status = 'joined')
    and not exists (
      select 1 from public.social_blocks b
      where b.kind = 'block'
        and ((b.owner_id = auth.uid() and b.other_id = shared_plan_messages.sender_id) or (b.owner_id = shared_plan_messages.sender_id and b.other_id = auth.uid()))
    )
  );

drop policy if exists shared_plan_reads_own on public.shared_plan_reads;
create policy shared_plan_reads_own on public.shared_plan_reads
  for select using (user_id = auth.uid());

do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime')
     and not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and tablename = 'shared_plan_messages') then
    alter publication supabase_realtime add table public.shared_plan_messages;
  end if;
end;
$$;

-- Send a message to a plan I've joined. At most 20 messages a minute. Returns the message id.
create or replace function public.shared_plan_send_message(p_plan uuid, p_body text)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := public.shared_plan_guard(p_plan);
  clean text := btrim(coalesce(p_body, ''));
  msg uuid;
begin
  if length(clean) = 0 or length(clean) > 500 then
    raise exception 'message must be 1 to 500 characters' using errcode = 'P0001';
  end if;
  if (select count(*) from public.shared_plan_messages where sender_id = me and created_at > now() - interval '1 minute') >= 20 then
    raise exception 'slow down' using errcode = 'P0001';
  end if;
  insert into public.shared_plan_messages (plan_id, sender_id, body) values (p_plan, me, clean) returning id into msg;
  insert into public.shared_plan_reads (plan_id, user_id, read_at) values (p_plan, me, now())
  on conflict (plan_id, user_id) do update set read_at = excluded.read_at;
  return msg;
end;
$$;

-- The latest messages (up to 200, oldest first), with each sender's username.
create or replace function public.shared_plan_messages_list(p_plan uuid)
returns table (id uuid, sender_id uuid, username text, body text, created_at timestamptz)
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  me uuid := public.shared_plan_guard(p_plan);
begin
  return query
  select x.id, x.sender_id, x.username, x.body, x.created_at
  from (
    select msg.id, msg.sender_id, p.username, msg.body, msg.created_at
    from public.shared_plan_messages msg
    join public.profiles p on p.id = msg.sender_id
    where msg.plan_id = p_plan
      and not public.social_blocked_pair(me, msg.sender_id)
    order by msg.created_at desc
    limit 200
  ) x
  order by x.created_at;
end;
$$;

create or replace function public.shared_plan_mark_read(p_plan uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := public.shared_plan_guard(p_plan);
begin
  insert into public.shared_plan_reads (plan_id, user_id, read_at) values (p_plan, me, now())
  on conflict (plan_id, user_id) do update set read_at = excluded.read_at;
end;
$$;

-- Unread messages per plan I've joined (for the plans list and the chat button).
create or replace function public.shared_plan_unread()
returns table (plan_id uuid, unread integer)
language sql
stable
security definer
set search_path = public
as $$
  select m.plan_id,
    (select count(*)::int from public.shared_plan_messages x
     where x.plan_id = m.plan_id and x.sender_id <> auth.uid()
       and not public.social_blocked_pair(auth.uid(), x.sender_id)
       and x.created_at > coalesce((select r.read_at from public.shared_plan_reads r where r.plan_id = m.plan_id and r.user_id = auth.uid()), m.joined_at, '-infinity'))
  from public.shared_plan_members m
  where m.member_id = auth.uid() and m.status = 'joined' and public.profile_is_active()
$$;

-- Block someone in one of my plans, friend or not: their messages disappear for me and mine for them.
-- If we were friends, the friendship goes too (same as blocking on the Friends page).
create or replace function public.shared_plan_block(p_plan uuid, p_member uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := public.shared_plan_guard(p_plan);
  pair uuid;
begin
  if p_member = me or not exists (select 1 from public.shared_plan_members where plan_id = p_plan and member_id = p_member) then
    raise exception 'that person is not in this plan' using errcode = 'P0001';
  end if;
  select id into pair from public.friendships
  where least(requester_id, addressee_id) = least(me, p_member) and greatest(requester_id, addressee_id) = greatest(me, p_member);
  if pair is not null then
    perform public.social_block(pair);
  else
    insert into public.social_blocks (owner_id, other_id, kind) values (me, p_member, 'block')
    on conflict (owner_id, other_id) do update set kind = 'block', created_at = now();
  end if;
end;
$$;

-- Mute or unmute someone in one of my plans (no pop-ups or push for their messages).
create or replace function public.shared_plan_mute(p_plan uuid, p_member uuid, p_mute boolean)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := public.shared_plan_guard(p_plan);
begin
  if p_member = me or not exists (select 1 from public.shared_plan_members where plan_id = p_plan and member_id = p_member) then
    raise exception 'that person is not in this plan' using errcode = 'P0001';
  end if;
  if p_mute then
    insert into public.social_blocks (owner_id, other_id, kind) values (me, p_member, 'mute') on conflict (owner_id, other_id) do nothing;
  else
    delete from public.social_blocks where owner_id = me and other_id = p_member and kind = 'mute';
  end if;
end;
$$;

-- Who in this plan I blocked or muted, so the chat can show it.
create or replace function public.shared_plan_my_blocks(p_plan uuid)
returns table (member_id uuid, kind text)
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  me uuid := public.shared_plan_guard(p_plan);
begin
  return query
  select b.other_id, b.kind from public.social_blocks b
  join public.shared_plan_members m on m.plan_id = p_plan and m.member_id = b.other_id
  where b.owner_id = me;
end;
$$;

-- Push a new message to everyone else in the plan (social_push from 0087 drops the sender, anyone who
-- muted or blocked them, and anyone with the app open). Does nothing until 0087 is there.
create or replace function public.shared_plan_messages_push()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  who text;
  plan_name text;
  members uuid[];
begin
  if to_regprocedure('public.social_push(uuid[],uuid,text,text,text,text)') is null then
    return new;
  end if;
  select username into who from public.profiles where id = new.sender_id;
  select name into plan_name from public.shared_plans where id = new.plan_id;
  select array_agg(member_id) into members from public.shared_plan_members
  where plan_id = new.plan_id and status = 'joined' and member_id <> new.sender_id
    and not public.social_blocked_pair(member_id, new.sender_id);
  if coalesce(cardinality(members), 0) = 0 then
    return new;
  end if;
  begin
    execute 'select public.social_push($1, $2, $3, $4, $5, $6)'
    using members, new.sender_id, '@' || coalesce(who, 'someone') || ' in ' || coalesce(plan_name, 'your plan'),
          case when length(new.body) > 140 then left(new.body, 139) || '…' else new.body end,
          '/together?plan=' || new.plan_id || '&chat=1', 'plan-' || new.plan_id;
  exception when others then
    -- A failed push must never lose the message.
    raise warning 'plan chat push failed: %', sqlerrm;
  end;
  return new;
end;
$$;
revoke all on function public.shared_plan_messages_push() from public, anon, authenticated;
drop trigger if exists shared_plan_messages_push on public.shared_plan_messages;
create trigger shared_plan_messages_push
  after insert on public.shared_plan_messages
  for each row execute function public.shared_plan_messages_push();

do $$
declare
  fn text;
begin
  foreach fn in array array[
    'shared_plan_send_message(uuid, text)',
    'shared_plan_messages_list(uuid)',
    'shared_plan_mark_read(uuid)',
    'shared_plan_unread()',
    'shared_plan_block(uuid, uuid)',
    'shared_plan_mute(uuid, uuid, boolean)',
    'shared_plan_my_blocks(uuid)'
  ] loop
    execute format('revoke execute on function public.%s from public, anon', fn);
    execute format('grant execute on function public.%s to authenticated', fn);
  end loop;
end;
$$;

notify pgrst, 'reload schema';

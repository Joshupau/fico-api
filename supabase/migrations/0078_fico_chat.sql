-- Fico chat: saved conversations and a daily message allowance per user.
-- The app reads threads and messages and may rename or delete its own threads. Only the
-- fico-chat edge function (service role) writes messages and usage, so history and the
-- allowance cannot be edited from the browser. Online only: not part of the offline schema.

create table if not exists public.chat_threads (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  title text not null default 'New chat' check (length(title) between 1 and 120),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index if not exists chat_threads_owner_updated_idx on public.chat_threads (owner_id, updated_at desc);

drop trigger if exists set_chat_threads_updated_at on public.chat_threads;
create trigger set_chat_threads_updated_at
  before update on public.chat_threads
  for each row execute function public.set_updated_at();

create table if not exists public.chat_messages (
  id uuid primary key default gen_random_uuid(),
  thread_id uuid not null references public.chat_threads(id) on delete cascade,
  owner_id uuid not null references public.profiles(id) on delete cascade,
  role text not null check (role in ('user', 'assistant')),
  content text not null check (length(content) <= 8000),
  -- Changes Fico suggested in this reply. The user confirms each one in the app; nothing here
  -- has been saved as a transaction.
  actions jsonb,
  created_at timestamptz not null default now()
);

create index if not exists chat_messages_thread_created_idx on public.chat_messages (thread_id, created_at);

-- One row per user per day (Asia/Manila). messages counts chat turns sent to the model.
create table if not exists public.ai_usage (
  owner_id uuid not null references public.profiles(id) on delete cascade,
  day date not null,
  messages integer not null default 0 check (messages >= 0),
  tokens_in integer not null default 0 check (tokens_in >= 0),
  tokens_out integer not null default 0 check (tokens_out >= 0),
  primary key (owner_id, day)
);

alter table public.chat_threads enable row level security;
alter table public.chat_messages enable row level security;
alter table public.ai_usage enable row level security;

drop policy if exists chat_threads_select_own on public.chat_threads;
create policy chat_threads_select_own on public.chat_threads
  for select using (owner_id = auth.uid() and public.profile_is_active());
drop policy if exists chat_threads_update_own on public.chat_threads;
create policy chat_threads_update_own on public.chat_threads
  for update using (owner_id = auth.uid() and public.profile_is_active())
  with check (owner_id = auth.uid() and public.profile_is_active());
drop policy if exists chat_threads_delete_own on public.chat_threads;
create policy chat_threads_delete_own on public.chat_threads
  for delete using (owner_id = auth.uid() and public.profile_is_active());

drop policy if exists chat_messages_select_own on public.chat_messages;
create policy chat_messages_select_own on public.chat_messages
  for select using (owner_id = auth.uid() and public.profile_is_active());

drop policy if exists ai_usage_select_own on public.ai_usage;
create policy ai_usage_select_own on public.ai_usage
  for select using (owner_id = auth.uid());

-- Spell out what the browser may do instead of relying on Supabase's default grants: read all
-- three, delete threads, and change only a thread's title.
revoke all on public.chat_threads, public.chat_messages, public.ai_usage from anon, authenticated;
grant select, delete on public.chat_threads to authenticated;
grant update (title) on public.chat_threads to authenticated;
grant select on public.chat_messages, public.ai_usage to authenticated;
grant all on public.chat_threads, public.chat_messages, public.ai_usage to service_role;

-- Counts one chat turn (p_delta = 1) if the user is under p_limit today, or gives one back
-- (p_delta = -1) when the model call failed. Returns whether it was allowed and today's count.
create or replace function public.ai_chat_count(p_owner uuid, p_delta integer, p_limit integer)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_day date := (now() at time zone 'Asia/Manila')::date;
  v_used integer;
begin
  if p_delta not in (1, -1) then
    raise exception 'p_delta must be 1 or -1';
  end if;

  if p_delta = -1 then
    update public.ai_usage set messages = greatest(messages - 1, 0)
    where owner_id = p_owner and day = v_day
    returning messages into v_used;
    return jsonb_build_object('allowed', true, 'used', coalesce(v_used, 0), 'limit', p_limit);
  end if;

  insert into public.ai_usage as u (owner_id, day, messages)
  values (p_owner, v_day, 1)
  on conflict (owner_id, day) do update set messages = u.messages + 1
    where u.messages < p_limit
  returning messages into v_used;

  if v_used is null then
    select messages into v_used from public.ai_usage where owner_id = p_owner and day = v_day;
    return jsonb_build_object('allowed', false, 'used', v_used, 'limit', p_limit);
  end if;
  return jsonb_build_object('allowed', true, 'used', v_used, 'limit', p_limit);
end;
$$;

revoke all on function public.ai_chat_count(uuid, integer, integer) from public, anon, authenticated;
grant execute on function public.ai_chat_count(uuid, integer, integer) to service_role;

-- Adds the model's token counts to today's row, for cost per user.
create or replace function public.ai_chat_tokens(p_owner uuid, p_in integer, p_out integer)
returns void
language sql
security definer
set search_path = public
as $$
  update public.ai_usage
  set tokens_in = tokens_in + greatest(p_in, 0), tokens_out = tokens_out + greatest(p_out, 0)
  where owner_id = p_owner and day = (now() at time zone 'Asia/Manila')::date;
$$;

revoke all on function public.ai_chat_tokens(uuid, integer, integer) from public, anon, authenticated;
grant execute on function public.ai_chat_tokens(uuid, integer, integer) to service_role;

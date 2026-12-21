-- Gamified Fico: one pet per user. The app works out XP, levels and streaks from what the user
-- already logs (fico utils/pet.ts); this row only keeps what can't be worked out again: the name,
-- the outfit, which achievements and trophies were earned (so they are never taken away), and the
-- highest level already celebrated. Plain table, so it works offline and syncs like the others.
create table if not exists public.pets (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  name text not null default '' check (length(name) <= 14),
  wearing text[] not null default '{}',
  -- {"<achievement or trophy id>": "<yyyy-mm-dd earned>"}
  earned jsonb not null default '{}'::jsonb,
  level_seen integer not null default 1 check (level_seen between 1 and 12),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (owner_id)
);

drop trigger if exists set_pets_updated_at on public.pets;
create trigger set_pets_updated_at
  before update on public.pets
  for each row execute function public.set_updated_at();

-- Offline sync: inserts made on a device keep the id the device chose (see 0047).
drop trigger if exists a_sync_use_client_id on public.pets;
create trigger a_sync_use_client_id
  before insert on public.pets
  for each row execute function public.sync_use_client_id();

alter table public.pets enable row level security;

drop policy if exists pets_all_own on public.pets;
create policy pets_all_own on public.pets
  for all
  using (owner_id = auth.uid() and public.profile_is_active())
  with check (owner_id = auth.uid() and public.profile_is_active());

-- Fico MCP: let its read-only login read this table too (see 0064).
do $$
declare
  uid uuid;
begin
  if not exists (select 1 from pg_roles where rolname = 'fico_readonly') then
    return;
  end if;
  select substring(qual from '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}')::uuid into uid
  from pg_policies
  where schemaname = 'public' and tablename = 'wallets' and policyname = 'fico_mcp_read';
  grant select on public.pets to fico_readonly;
  if uid is not null then
    drop policy if exists fico_mcp_read on public.pets;
    execute format('create policy fico_mcp_read on public.pets for select to fico_readonly using (owner_id = %L)', uid);
  end if;
end;
$$;

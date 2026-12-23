-- Pet names are unique across Fico. Case and outer spaces don't count: "Mochi" and " mochi" are the
-- same name. Where pets already share a name, the earliest pet keeps it and the others are cleared,
-- so the app asks their owners to pick a new one. Names are claimed through pet_claim_name, which
-- saves on the server first, so an offline change never gets stuck in sync on a taken name.

-- 1. Clear later duplicates (the earliest created pet keeps the name).
with ranked as (
  select id, row_number() over (partition by lower(btrim(name)) order by created_at, id) as n
  from public.pets
  where btrim(name) <> ''
)
update public.pets p set name = ''
from ranked r
where p.id = r.id and r.n > 1;

-- 2. One pet per name from now on. Empty names (not named yet) don't count.
create unique index if not exists pets_name_unique on public.pets (lower(btrim(name))) where btrim(name) <> '';

-- 3. Is this name free for me? 'ok', 'taken' or 'bad' (empty or longer than 14).
create or replace function public.pet_name_status(p_name text)
returns text
language sql
stable
security definer
set search_path = public
as $$
  select case
    when p_name is null or btrim(p_name) = '' or length(btrim(p_name)) > 14 then 'bad'
    when exists (
      select 1 from public.pets
      where lower(btrim(name)) = lower(btrim(p_name)) and owner_id <> auth.uid()
    ) then 'taken'
    else 'ok'
  end
$$;

-- 4. Claim a name for my pet: 'ok', 'taken', 'bad' or 'no_pet'.
create or replace function public.pet_claim_name(p_name text)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  v_name text := btrim(coalesce(p_name, ''));
  v_status text;
begin
  if auth.uid() is null then
    raise exception 'not signed in';
  end if;
  v_status := public.pet_name_status(v_name);
  if v_status <> 'ok' then
    return v_status;
  end if;
  update public.pets set name = v_name where owner_id = auth.uid();
  if not found then
    return 'no_pet';
  end if;
  return 'ok';
exception
  when unique_violation then
    return 'taken';
end;
$$;

revoke all on function public.pet_name_status(text) from public, anon;
revoke all on function public.pet_claim_name(text) from public, anon;
grant execute on function public.pet_name_status(text) to authenticated;
grant execute on function public.pet_claim_name(text) to authenticated;

-- Fixed main categories with stable keys, and the user's own categories as sub-categories.
--
--   * Every default (main) category gets a `key` ('food', 'salary', ...) that never changes, even if
--     the user renames their copy. Code, rules and templates refer to the key, not the uuid, which
--     differs between the server, each device's offline copy and each user's copies.
--   * The user's own categories hang under a main category of the same type (parent_id). Older
--     ones without a parent keep working; the app asks the user to place them.
--   * A main category can be renamed or archived (hidden) but not deleted. Archiving it archives
--     its sub-categories too.
--   * Two new mains: "Debt & Lending" for expenses and for income, so lending, borrowing and
--     repayments have a place that is not spending or earning.

alter table public.categories
  add column if not exists key text,
  add column if not exists parent_id uuid references public.categories(id) on delete restrict;

create unique index if not exists categories_global_key_uniq
  on public.categories (key) where owner_id is null and key is not null;
create unique index if not exists categories_owner_key_uniq
  on public.categories (owner_id, key) where owner_id is not null and key is not null;
create index if not exists categories_parent_idx on public.categories (parent_id);

-- The new defaults (guarded, like 0022).
insert into public.categories (owner_id, name, type, icon, color, is_default, status)
select null, v.name, v.type::category_type, v.icon, v.color, true, 'active'
from (values
  ('Debt & Lending', 'expense', '🤝', '#78909C'),
  ('Debt & Lending', 'income', '🤝', '#78909C')
) as v(name, type, icon, color)
where not exists (
  select 1 from public.categories c
  where c.owner_id is null and c.name = v.name and c.type = v.type::category_type
);

-- Keys for the defaults, by their seeded name and type.
update public.categories c
set key = v.key
from (values
  ('salary', 'Salary', 'income'),
  ('freelance', 'Freelance', 'income'),
  ('business', 'Business', 'income'),
  ('investment', 'Investment', 'income'),
  ('remittance', 'Remittance', 'income'),
  ('gift', 'Gift', 'income'),
  ('other_income', 'Other Income', 'income'),
  ('lending_in', 'Debt & Lending', 'income'),
  ('food', 'Food & Dining', 'expense'),
  ('groceries', 'Groceries', 'expense'),
  ('transport', 'Transportation', 'expense'),
  ('bills', 'Bills & Utilities', 'expense'),
  ('rent', 'Rent', 'expense'),
  ('health', 'Healthcare', 'expense'),
  ('entertainment', 'Entertainment', 'expense'),
  ('shopping', 'Shopping', 'expense'),
  ('education', 'Education', 'expense'),
  ('insurance', 'Insurance', 'expense'),
  ('clothing', 'Clothing', 'expense'),
  ('personal_care', 'Personal Care', 'expense'),
  ('travel', 'Travel', 'expense'),
  ('subscriptions', 'Subscription', 'expense'),
  ('donation', 'Donation', 'expense'),
  ('other_expense', 'Other Expense', 'expense'),
  ('lending_out', 'Debt & Lending', 'expense')
) as v(key, name, type)
where c.owner_id is null and c.key is null and c.name = v.name and c.type = v.type::category_type;

-- Users who already have their own copies get copies of the new defaults, and every copy takes
-- its default's key.
insert into public.categories (owner_id, name, type, icon, color, is_default, status, copied_from)
select p.id, g.name, g.type, g.icon, g.color, true, g.status, g.id
from public.profiles p
cross join public.categories g
where p.owns_categories
  and g.owner_id is null
  and not exists (select 1 from public.categories c where c.owner_id = p.id and c.copied_from = g.id);

update public.categories c
set key = g.key
from public.categories g
where c.copied_from = g.id and c.key is null and g.key is not null;

-- category_check_parent: the main category p_parent as the caller may use it, of type p_type.
create or replace function public.category_check_parent(p_parent uuid, p_type category_type)
returns public.categories
language plpgsql
as $$
declare
  v_uid uuid := auth.uid();
  v_owns boolean := coalesce((select owns_categories from public.profiles where id = v_uid), false);
  v_parent public.categories;
begin
  select * into v_parent from public.categories where id = p_parent;
  if not found
     or v_parent.key is null
     or v_parent.parent_id is not null
     or (v_owns and v_parent.owner_id is distinct from v_uid)
     or (not v_owns and v_parent.owner_id is not null) then
    raise exception 'Pick one of the main categories.' using errcode = 'P0001';
  end if;
  if v_parent.type <> p_type then
    raise exception 'A % category must go under a % main category.', p_type, p_type using errcode = 'P0001';
  end if;
  return v_parent;
end;
$$;

-- category_move_refs also moves sub-categories, so making defaults one's own keeps them in place.
create or replace function public.category_move_refs(p_from uuid, p_to uuid)
returns integer
language plpgsql
as $$
declare
  v_uid uuid := auth.uid();
  v_count integer;
begin
  update public.transactions set category_id = p_to where owner_id = v_uid and category_id = p_from;
  get diagnostics v_count = row_count;

  update public.bills set category_id = p_to where owner_id = v_uid and category_id = p_from;
  update public.obligations set category_id = p_to where owner_id = v_uid and category_id = p_from;
  update public.investments set category_id = p_to where owner_id = v_uid and category_id = p_from;
  update public.planned_items set category_id = p_to where owner_id = v_uid and category_id = p_from;
  update public.categories set parent_id = p_to where owner_id = v_uid and parent_id = p_from;

  update public.budgets b
  set category_ids = x.ids,
      category_id = x.ids[1],
      status = case when cardinality(x.ids) = 0 then 'archived'::budget_status else b.status end
  from (
    select id,
      case
        when p_to is null or p_to = any(category_ids) then array_remove(category_ids, p_from)
        else array_replace(category_ids, p_from, p_to)
      end as ids
    from public.budgets
    where owner_id = v_uid and (p_from = any(category_ids) or category_id = p_from)
  ) x
  where b.id = x.id;

  update public.profiles
  set baseline_excluded_category_ids = case
    when p_to is null or p_to = any(baseline_excluded_category_ids)
      then array_remove(baseline_excluded_category_ids, p_from)
    else array_replace(baseline_excluded_category_ids, p_from, p_to)
  end
  where id = v_uid and p_from = any(baseline_excluded_category_ids);

  return v_count;
end;
$$;

-- categories_make_own: as in 0060, and the copies keep their default's key.
create or replace function public.categories_make_own()
returns boolean
language plpgsql
as $$
declare
  v_uid uuid := auth.uid();
  r record;
  v_new uuid;
begin
  if v_uid is null then
    raise exception 'Not signed in.' using errcode = '28000';
  end if;

  if coalesce((select owns_categories from public.profiles where id = v_uid), false) then
    return false;
  end if;

  for r in select * from public.categories where owner_id is null order by id loop
    insert into public.categories (owner_id, name, type, icon, color, is_default, status, copied_from, key)
    values (v_uid, r.name, r.type, r.icon, r.color, true, r.status, r.id, r.key)
    returning id into v_new;
    perform public.category_move_refs(r.id, v_new);
  end loop;

  update public.profiles set owns_categories = true where id = v_uid;
  return true;
end;
$$;

-- categories_create: p_parent_id puts the new category under a main category. Still optional
-- here so app versions from before this change keep working; the app now always sends it.
drop function if exists public.categories_create(text, category_type, text, text);

create or replace function public.categories_create(
  p_name text,
  p_type category_type,
  p_icon text default null,
  p_color text default null,
  p_parent_id uuid default null
)
returns public.categories
language plpgsql
as $$
declare
  v_category public.categories;
  v_parent public.categories;
begin
  if exists (
    select 1 from public.categories
    where owner_id = auth.uid()
      and type = p_type
      and status = 'active'
      and lower(name) = lower(p_name)
  ) then
    raise exception 'Category with this name already exists.' using errcode = 'P0001';
  end if;

  if p_parent_id is not null then
    v_parent := public.category_check_parent(p_parent_id, p_type);
  end if;

  insert into public.categories (owner_id, name, type, icon, color, is_default, status, parent_id)
  values (auth.uid(), p_name, p_type, coalesce(p_icon, v_parent.icon), coalesce(p_color, v_parent.color), false, 'active', v_parent.id)
  returning * into v_category;

  return v_category;
end;
$$;

grant execute on function public.categories_create(text, category_type, text, text, uuid) to authenticated;

-- categories_set_parent: moves one of the user's own categories under a main category.
create or replace function public.categories_set_parent(p_id uuid, p_parent_id uuid)
returns public.categories
language plpgsql
as $$
declare
  v_category public.categories;
  v_parent public.categories;
begin
  select * into v_category from public.categories where id = p_id and owner_id = auth.uid();
  if not found then
    raise exception 'Category not found.' using errcode = 'P0002';
  end if;
  if v_category.key is not null then
    raise exception 'Main categories stay at the top level.' using errcode = 'P0001';
  end if;
  v_parent := public.category_check_parent(p_parent_id, v_category.type);

  update public.categories set parent_id = v_parent.id where id = v_category.id returning * into v_category;
  return v_category;
end;
$$;

grant execute on function public.categories_set_parent(uuid, uuid) to authenticated;

-- categories_archive: archiving a main category archives its sub-categories too.
create or replace function public.categories_archive(p_id uuid)
returns public.categories
language plpgsql
as $$
declare
  v_category public.categories := public.category_resolve_own(p_id);
begin
  update public.categories set status = 'archived' where id = v_category.id returning * into v_category;
  update public.categories set status = 'archived'
  where owner_id = auth.uid() and parent_id = v_category.id and status = 'active';
  return v_category;
end;
$$;

-- categories_delete: as in 0060, except main categories cannot be deleted.
create or replace function public.categories_delete(
  p_id uuid,
  p_replacement_id uuid default null
)
returns jsonb
language plpgsql
as $$
declare
  v_category public.categories;
  v_replacement public.categories;
  v_moved integer;
begin
  if exists (select 1 from public.categories where id = p_id and key is not null) then
    raise exception 'Main categories can be hidden but not deleted.' using errcode = 'P0001';
  end if;
  v_category := public.category_resolve_own(p_id);

  if p_replacement_id is not null then
    v_replacement := public.category_resolve_own(p_replacement_id);
    if v_replacement.id = v_category.id then
      raise exception 'Pick a different category to move transactions to.' using errcode = 'P0001';
    end if;
    if v_replacement.type <> v_category.type then
      raise exception 'Transactions can only move to a category of the same type.' using errcode = 'P0001';
    end if;
  end if;

  v_moved := public.category_move_refs(v_category.id, v_replacement.id);
  delete from public.categories where id = v_category.id and owner_id = auth.uid();

  return jsonb_build_object('deleted', v_category.id, 'movedTransactions', v_moved, 'replacementId', v_replacement.id);
end;
$$;

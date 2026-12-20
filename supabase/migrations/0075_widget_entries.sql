-- More writes for the `widget` Edge Function (see 0074): income, transfers, a past date, and undo.
-- Same rules as 0074: service_role only, acts as one owner, reuses the app's own RPCs.

-- Adds one income, expense or transfer. p_date is a Manila calendar day: today is saved with the
-- current time, an earlier day at noon. The wallet balance changes now in both cases, the same as
-- adding a past transaction in the app. p_service_fee is for transfers only.
create or replace function public.widget_add_entry(
  p_owner uuid,
  p_op_id uuid,
  p_type text,
  p_amount numeric,
  p_wallet_id uuid,
  p_to_wallet_id uuid default null,
  p_category_id uuid default null,
  p_description text default null,
  p_date date default null,
  p_service_fee numeric default 0,
  p_tz text default 'Asia/Manila'
)
returns jsonb
language plpgsql
as $$
declare
  v_key text := 'widget:' || p_op_id;
  v_today date := (now() at time zone p_tz)::date;
  v_fee numeric := coalesce(p_service_fee, 0);
  v_txn public.transactions;
begin
  perform public.widget_act_as(p_owner);

  if p_op_id is null then
    raise exception 'Missing operation id.' using errcode = 'P0001';
  end if;
  if p_type is null or p_type not in ('income', 'expense', 'transfer') then
    raise exception 'Type must be income, expense or transfer.' using errcode = 'P0001';
  end if;
  if p_amount is null or p_amount <> round(p_amount, 2) or not (p_amount > 0 and p_amount < 1e12) then
    raise exception 'Enter an amount above zero, with at most 2 decimals.' using errcode = 'P0001';
  end if;
  if v_fee <> round(v_fee, 2) or not (v_fee >= 0 and v_fee < 1e12) or (v_fee > 0 and p_type <> 'transfer') then
    raise exception 'A service fee must be zero or more, and only on a transfer.' using errcode = 'P0001';
  end if;
  if (p_type = 'transfer') <> (p_to_wallet_id is not null) then
    raise exception 'Only a transfer has a destination wallet, and it needs one.' using errcode = 'P0001';
  end if;
  if p_date > v_today then
    raise exception 'The date can''t be in the future.' using errcode = 'P0001';
  end if;
  if p_date < v_today - 366 then
    raise exception 'That date is more than a year ago. Add it in Fico.' using errcode = 'P0001';
  end if;
  if p_category_id is not null and (p_type = 'transfer' or not exists (
    select 1 from public.categories
    where id = p_category_id and (owner_id = p_owner or owner_id is null)
      and type::text = p_type and status = 'active'
  )) then
    raise exception 'Category not found for this type.' using errcode = 'P0002';
  end if;

  perform pg_advisory_xact_lock(hashtextextended(v_key, 0));
  select * into v_txn from public.transactions
  where owner_id = p_owner and idempotency_key = v_key limit 1;
  if not found then
    perform 1 from public.wallets
    where id in (p_wallet_id, p_to_wallet_id) and owner_id = p_owner
    order by id for update;

    v_txn := public.transactions_create(
      p_wallet_id => p_wallet_id,
      p_amount => p_amount,
      p_type => p_type::transaction_type,
      p_category_id => p_category_id,
      p_description => nullif(left(btrim(coalesce(p_description, '')), 200), ''),
      p_date => case when coalesce(p_date, v_today) = v_today then now()
                     else (p_date + time '12:00') at time zone p_tz end,
      p_to_wallet_id => p_to_wallet_id,
      p_service_fee => v_fee
    );
    update public.transactions set idempotency_key = v_key where id = v_txn.id;
    return jsonb_build_object('id', v_txn.id, 'type', v_txn.type, 'amount', v_txn.amount,
      'date', (v_txn.date at time zone p_tz)::date, 'duplicate', false);
  end if;

  return jsonb_build_object('id', v_txn.id, 'type', v_txn.type, 'amount', v_txn.amount,
    'date', (v_txn.date at time zone p_tz)::date, 'duplicate', true);
end;
$$;

-- Deletes one entry and puts the wallet balances back. Only entries made through this API in the
-- last 7 days: anything typed in the app, imported, or paid as a bill can't be touched here.
create or replace function public.widget_undo_entry(p_owner uuid, p_id uuid)
returns jsonb
language plpgsql
as $$
declare
  v_txn public.transactions;
begin
  perform public.widget_act_as(p_owner);

  select * into v_txn from public.transactions
  where id = p_id and owner_id = p_owner and idempotency_key like 'widget:%'
    and bill_id is null and created_at > now() - interval '7 days'
  for update;
  if not found then
    raise exception 'Only entries added by Claude or the widget in the last 7 days can be undone here.'
      using errcode = 'P0002';
  end if;

  perform public.transactions_delete(v_txn.id);
  return jsonb_build_object('id', v_txn.id, 'type', v_txn.type, 'amount', v_txn.amount,
    'description', v_txn.description, 'undone', true);
end;
$$;

-- 0074's version, plus what income and transfers can pick from. The old keys stay as they were
-- for the phone script.
create or replace function public.widget_options(p_owner uuid)
returns jsonb
language plpgsql
as $$
begin
  perform public.widget_act_as(p_owner);
  return (
    with cats as (
      select c.id, c.name, c.type::text as type, (
        select count(*) from public.transactions t
        where t.owner_id = p_owner and t.category_id = c.id and t.date > now() - interval '90 days'
      ) as uses
      from public.categories c
      where (c.owner_id = p_owner or c.owner_id is null) and c.status = 'active'
    ), w as (
      select id, name, type::text as type from public.wallets
      where owner_id = p_owner and status = 'active'
    )
    select jsonb_build_object(
      'wallets', coalesce((select jsonb_agg(to_jsonb(w) order by name) from w where type <> 'savings'), '[]'::jsonb),
      'allWallets', coalesce((select jsonb_agg(to_jsonb(w) order by name) from w), '[]'::jsonb),
      'categories', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'name', name) order by uses desc, name)
        from cats where type = 'expense'), '[]'::jsonb),
      'incomeCategories', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'name', name) order by uses desc, name)
        from cats where type = 'income'), '[]'::jsonb)
    )
  );
end;
$$;

revoke all on function public.widget_add_entry(uuid, uuid, text, numeric, uuid, uuid, uuid, text, date, numeric, text) from public, anon, authenticated;
revoke all on function public.widget_undo_entry(uuid, uuid) from public, anon, authenticated;
revoke all on function public.widget_options(uuid) from public, anon, authenticated;
grant execute on function public.widget_add_entry(uuid, uuid, text, numeric, uuid, uuid, uuid, text, date, numeric, text) to service_role;
grant execute on function public.widget_undo_entry(uuid, uuid) to service_role;
grant execute on function public.widget_options(uuid) to service_role;

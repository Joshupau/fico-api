-- Home Screen widget API. Called only by the `widget` Edge Function with the service_role key;
-- nobody signed in to the app can call these directly (see the revokes at the end).
--
-- Each function takes the owner id and sets it as the JWT subject for this transaction, so the
-- existing RPCs (transactions_create, bills_mark_paid, transactions_spent_today) see the right
-- auth.uid() and keep doing the wallet, budget and recurring-bill work.

create or replace function public.widget_act_as(p_owner uuid)
returns void
language plpgsql
as $$
begin
  if not exists (select 1 from public.profiles where id = p_owner and status = 'active') then
    raise exception 'Widget owner not found or inactive.' using errcode = 'P0002';
  end if;
  perform set_config('request.jwt.claims', json_build_object('sub', p_owner, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', p_owner::text, true);
end;
$$;

-- Same maths as the MCP server's safe_to_spend (mcp/src/tools/safe-to-spend.ts): cash on hand
-- minus unpaid bills due before the next salary, spread over the days left. Keep them in step.
create or replace function public.widget_summary(
  p_owner uuid,
  p_buffer_percent numeric default 20,
  p_tz text default 'Asia/Manila'
)
returns jsonb
language plpgsql
as $$
declare
  v_today date := (now() at time zone p_tz)::date;
  v_until date;
  v_until_name text;
  v_days integer;
  v_cash numeric;
  v_bills numeric;
  v_available numeric;
  v_after numeric;
  v_next jsonb;
begin
  perform public.widget_act_as(p_owner);

  select (b.due_date at time zone p_tz)::date, b.name into v_until, v_until_name
  from public.bills b left join public.categories c on c.id = b.category_id
  where b.owner_id = p_owner and b.status = 'active' and b.type = 'income'
    and b.payment_status not in ('paid', 'received')
    and (b.due_date at time zone p_tz)::date > v_today
  order by (b.name ilike '%salary%' or coalesce(c.name, '') ilike '%salary%') desc, b.due_date
  limit 1;

  if v_until is null then
    v_until := (date_trunc('month', v_today) + interval '1 month - 1 day')::date;
    -- On the last day of a month there are no days left to spread over, so look at next month.
    if v_until <= v_today then
      v_until := (date_trunc('month', v_today) + interval '2 months - 1 day')::date;
    end if;
  end if;
  v_days := v_until - v_today;

  select coalesce(sum(balance), 0) into v_cash
  from public.wallets
  where owner_id = p_owner and status = 'active' and type::text not in ('savings', 'credit_card');

  -- Unpaid bills before that day, with recurring ones projected forward.
  with recursive due as (
    select (b.due_date at time zone p_tz)::date as d,
           b.amount - coalesce(b.paid_amount, 0) as amt,
           b.amount as full_amt,
           case when b.is_recurring then b.recurring_frequency::text end as freq,
           1 as n
    from public.bills b
    where b.owner_id = p_owner and b.status = 'active' and b.type = 'bill'
      and b.payment_status not in ('paid', 'received')
      and (b.due_date at time zone p_tz)::date < v_until
    union all
    select s.next_d, due.full_amt, due.full_amt, due.freq, due.n + 1
    from due
    cross join lateral (
      select (due.d + case due.freq
        when 'daily' then interval '1 day'
        when 'weekly' then interval '7 days'
        when 'biweekly' then interval '14 days'
        when 'yearly' then interval '1 year'
        else interval '1 month'
      end)::date as next_d
    ) s
    where due.freq is not null and s.next_d < v_until and due.n < 400
  )
  select coalesce(sum(amt), 0) into v_bills from due;

  v_available := round(v_cash - v_bills, 2);
  v_after := round(v_available - greatest(0, v_available) * p_buffer_percent / 100, 2);

  select coalesce(jsonb_agg(to_jsonb(x) order by x.due, x.name), '[]'::jsonb) into v_next
  from (
    select b.id, b.name, b.amount - coalesce(b.paid_amount, 0) as amount,
           (b.due_date at time zone p_tz)::date as due,
           (b.due_date at time zone p_tz)::date - v_today as days,
           b.payment_status = 'partial' as partial,
           w.name as wallet
    from public.bills b left join public.wallets w on w.id = b.wallet_id
    where b.owner_id = p_owner and b.status = 'active' and b.type = 'bill'
      and b.payment_status not in ('paid', 'received')
    order by b.due_date, b.name
    limit 8
  ) x;

  return jsonb_build_object(
    'today', v_today,
    'until', v_until,
    'untilName', v_until_name,
    'daysLeft', v_days,
    'cashOnHand', round(v_cash, 2),
    'billsTotal', round(v_bills, 2),
    'available', v_available,
    'availableAfterBuffer', v_after,
    'perDay', round(v_after / v_days, 2),
    'bufferPercent', p_buffer_percent,
    'bills', v_next
  );
end;
$$;

-- What the "log expense" form can pick from: active wallets, and expense categories by recent use.
create or replace function public.widget_options(p_owner uuid)
returns jsonb
language plpgsql
as $$
begin
  perform public.widget_act_as(p_owner);
  return jsonb_build_object(
    'wallets', (
      select coalesce(jsonb_agg(jsonb_build_object('id', id, 'name', name, 'type', type) order by name), '[]'::jsonb)
      from public.wallets
      where owner_id = p_owner and status = 'active' and type::text <> 'savings'
    ),
    'categories', (
      select coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'name', c.name) order by c.uses desc, c.name), '[]'::jsonb)
      from (
        select c.id, c.name, (
          select count(*) from public.transactions t
          where t.owner_id = p_owner and t.category_id = c.id and t.date > now() - interval '90 days'
        ) as uses
        from public.categories c
        where (c.owner_id = p_owner or c.owner_id is null) and c.type = 'expense' and c.status = 'active'
      ) c
    )
  );
end;
$$;

-- Adds one expense. p_op_id is made on the phone once per entry: sending it again (a retry after
-- a lost connection) returns the first result and records nothing new.
create or replace function public.widget_add_expense(
  p_owner uuid,
  p_op_id uuid,
  p_amount numeric,
  p_wallet_id uuid,
  p_category_id uuid default null,
  p_description text default null
)
returns jsonb
language plpgsql
as $$
declare
  v_key text := 'widget:' || p_op_id;
  v_txn public.transactions;
begin
  perform public.widget_act_as(p_owner);

  if p_op_id is null then
    raise exception 'Missing operation id.' using errcode = 'P0001';
  end if;
  if p_amount is null or p_amount <> round(p_amount, 2) or not (p_amount > 0 and p_amount < 1e12) then
    raise exception 'Enter an amount above zero, with at most 2 decimals.' using errcode = 'P0001';
  end if;
  if p_category_id is not null and not exists (
    select 1 from public.categories
    where id = p_category_id and (owner_id = p_owner or owner_id is null)
      and type = 'expense' and status = 'active'
  ) then
    raise exception 'Category not found.' using errcode = 'P0002';
  end if;

  -- Two copies of the same request wait for each other here.
  perform pg_advisory_xact_lock(hashtextextended(v_key, 0));
  select * into v_txn from public.transactions
  where owner_id = p_owner and idempotency_key = v_key limit 1;
  if found then
    return jsonb_build_object('id', v_txn.id, 'amount', v_txn.amount, 'duplicate', true);
  end if;

  -- Lock the wallet so the balance check inside transactions_create can't race another write.
  perform 1 from public.wallets where id = p_wallet_id and owner_id = p_owner for update;

  v_txn := public.transactions_create(
    p_wallet_id => p_wallet_id,
    p_amount => p_amount,
    p_type => 'expense'::transaction_type,
    p_category_id => p_category_id,
    p_description => nullif(left(btrim(coalesce(p_description, '')), 200), '')
  );
  update public.transactions set idempotency_key = v_key where id = v_txn.id;

  return jsonb_build_object('id', v_txn.id, 'amount', v_txn.amount, 'duplicate', false);
end;
$$;

-- Marks one unpaid bill as paid in full. bills_mark_paid does not check whether a bill is already
-- paid, so this locks the row and refuses a second payment.
create or replace function public.widget_pay_bill(p_owner uuid, p_bill_id uuid)
returns jsonb
language plpgsql
as $$
declare
  v_bill public.bills;
begin
  perform public.widget_act_as(p_owner);

  select * into v_bill from public.bills
  where id = p_bill_id and owner_id = p_owner and status = 'active' and type = 'bill'
  for update;
  if not found then
    raise exception 'Bill not found.' using errcode = 'P0002';
  end if;
  if v_bill.payment_status in ('paid', 'received') then
    return jsonb_build_object('billId', v_bill.id, 'alreadyPaid', true);
  end if;
  if v_bill.payment_status = 'partial' then
    raise exception 'This bill is partly paid. Finish it in Fico.' using errcode = 'P0001';
  end if;

  perform 1 from public.wallets
  where id in (v_bill.wallet_id, v_bill.pays_wallet_id) and owner_id = p_owner
  order by id for update;

  return public.bills_mark_paid(v_bill.id) || jsonb_build_object('alreadyPaid', false);
end;
$$;

-- Supabase grants new functions to anon and authenticated by default. These take an owner id, so
-- that must never be open: only the Edge Function's service_role may call them.
revoke all on function public.widget_act_as(uuid) from public, anon, authenticated;
revoke all on function public.widget_summary(uuid, numeric, text) from public, anon, authenticated;
revoke all on function public.widget_options(uuid) from public, anon, authenticated;
revoke all on function public.widget_add_expense(uuid, uuid, numeric, uuid, uuid, text) from public, anon, authenticated;
revoke all on function public.widget_pay_bill(uuid, uuid) from public, anon, authenticated;
grant execute on function public.widget_act_as(uuid) to service_role;
grant execute on function public.widget_summary(uuid, numeric, text) to service_role;
grant execute on function public.widget_options(uuid) to service_role;
grant execute on function public.widget_add_expense(uuid, uuid, numeric, uuid, uuid, text) to service_role;
grant execute on function public.widget_pay_bill(uuid, uuid) to service_role;

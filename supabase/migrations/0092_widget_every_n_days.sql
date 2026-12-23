-- The Home Screen widget projects bills that repeat every N days (0091). Otherwise the same as 0074.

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
           coalesce(b.recurring_interval_days, 1) as every,
           1 as n
    from public.bills b
    where b.owner_id = p_owner and b.status = 'active' and b.type = 'bill'
      and b.payment_status not in ('paid', 'received')
      and (b.due_date at time zone p_tz)::date < v_until
    union all
    select s.next_d, due.full_amt, due.full_amt, due.freq, due.every, due.n + 1
    from due
    cross join lateral (
      select (due.d + case due.freq
        when 'daily' then make_interval(days => due.every)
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

revoke all on function public.widget_summary(uuid, numeric, text) from public, anon, authenticated;
grant execute on function public.widget_summary(uuid, numeric, text) to service_role;

-- Bills and income can repeat every N days (say, every 15 days).
-- Stored as frequency 'daily' plus recurring_interval_days. The interval counts only while the
-- frequency is 'daily', so an older copy of the app that switches the bill to monthly still works.

alter table public.bills add column if not exists recurring_interval_days integer
  constraint bills_recurring_interval_days_range check (recurring_interval_days between 1 and 365);

-- A new argument means a new signature. The old one goes, or calls without the argument would be
-- ambiguous. Older apps and queued offline calls leave it out and get the default.
drop function if exists public.bills_create(
  text, numeric, timestamptz, boolean, bill_type, uuid, recurring_frequency, uuid, boolean, integer, text
);

create or replace function public.bills_create(
  p_name text,
  p_amount numeric,
  p_due_date timestamptz,
  p_is_recurring boolean,
  p_type bill_type,
  p_category_id uuid default null,
  p_recurring_frequency recurring_frequency default null,
  p_wallet_id uuid default null,
  p_reminder boolean default true,
  p_reminder_days integer default 3,
  p_notes text default null,
  p_recurring_interval_days integer default null
)
returns public.bills
language plpgsql
as $$
declare
  v_bill public.bills;
  v_txn public.transactions;
begin
  if p_is_recurring and p_recurring_frequency is null then
    raise exception 'Recurring frequency required for recurring bills.' using errcode = 'P0001';
  end if;

  insert into public.bills (
    owner_id, name, amount, category_id, due_date, is_recurring, type,
    recurring_frequency, wallet_id, reminder, reminder_days, notes,
    payment_status, status, recurring_interval_days
  ) values (
    auth.uid(), p_name, p_amount, p_category_id, p_due_date, p_is_recurring, p_type,
    p_recurring_frequency, p_wallet_id, p_reminder, p_reminder_days, p_notes,
    'unpaid', 'active',
    case when p_is_recurring and p_recurring_frequency = 'daily' then p_recurring_interval_days end
  )
  returning * into v_bill;

  if p_wallet_id is not null then
    insert into public.transactions (
      owner_id, wallet_id, category_id, amount, type, description, date,
      attachments, tags, bill_id, status
    ) values (
      auth.uid(), p_wallet_id, p_category_id, p_amount,
      case when p_type::text = 'income' then 'income'::transaction_type else 'expense'::transaction_type end,
      format('Bill: %s', p_name), p_due_date, '{}', '{}', v_bill.id, 'pending'
    )
    returning * into v_txn;

    update public.bills set transaction_id = v_txn.id where id = v_bill.id
    returning * into v_bill;
  end if;

  return v_bill;
end;
$$;

grant execute on function public.bills_create(
  text, numeric, timestamptz, boolean, bill_type, uuid, recurring_frequency, uuid, boolean, integer, text, integer
) to authenticated;

-- Same as 0044, with the next due date and the next bill using the interval.
create or replace function public.bills_mark_paid(
  p_id uuid,
  p_paid_amount numeric default null,
  p_paid_date timestamptz default null,
  p_idempotency_key text default null
)
returns jsonb
language plpgsql
as $$
declare
  v_bill public.bills;
  v_new_txn_id uuid;
  v_amount_paid numeric;
  v_payment_date timestamptz;
  v_wallet public.wallets;
  v_payment_status bill_payment_status;
  v_txn_type transaction_type;
  v_obligation public.obligations;
  v_new_remaining numeric;
  v_new_paid_installments integer;
  v_new_obl_status obligation_status;
  v_next_due_date timestamptz;
  v_next_bill public.bills;
  v_next_txn public.transactions;
begin
  if p_idempotency_key is not null and exists (
    select 1 from public.transactions
    where owner_id = auth.uid()
      and idempotency_key = p_idempotency_key
      and created_at >= now() - interval '24 hours'
      and status = 'completed'
  ) then
    return jsonb_build_object(
      'id', p_id,
      'message', 'Duplicate payment request detected. Original payment processed.'
    );
  end if;

  select * into v_bill from public.bills where id = p_id and owner_id = auth.uid();
  if not found then
    raise exception 'Bill not found or you do not have permission.' using errcode = 'P0002';
  end if;

  v_amount_paid := coalesce(p_paid_amount, v_bill.amount);
  v_payment_date := coalesce(p_paid_date, now());
  v_txn_type := case when v_bill.type::text = 'income' then 'income' else 'expense' end;

  if v_bill.wallet_id is not null then
    select * into v_wallet from public.wallets where id = v_bill.wallet_id and owner_id = auth.uid();
    if not found then
      raise exception 'Linked wallet not found or inactive.' using errcode = 'P0002';
    end if;

    if v_bill.type::text = 'income' then
      -- Income credits the wallet; no balance check.
      perform public.wallet_apply(v_bill.wallet_id, v_amount_paid);
    else
      if not public.wallet_can_afford(v_wallet, v_amount_paid) then
        if v_wallet.type::text = 'credit_card' then
          raise exception 'This payment would go over the card''s credit limit.' using errcode = 'P0001';
        end if;
        raise exception 'Insufficient wallet balance to pay this bill.' using errcode = 'P0001';
      end if;
      perform public.wallet_apply(v_bill.wallet_id, -v_amount_paid);
    end if;
  end if;

  if v_bill.pays_wallet_id is not null then
    perform public.wallet_apply(v_bill.pays_wallet_id, v_amount_paid);
  end if;

  v_payment_status := case when v_amount_paid >= v_bill.amount then 'paid' else 'partial' end;

  if v_bill.transaction_id is not null then
    update public.transactions
    set status = 'completed', amount = v_amount_paid, date = v_payment_date, type = v_txn_type,
        idempotency_key = coalesce(p_idempotency_key, idempotency_key)
    where id = v_bill.transaction_id;
  elsif v_bill.wallet_id is not null then
    insert into public.transactions (
      owner_id, wallet_id, category_id, amount, type, description, date,
      attachments, tags, bill_id, idempotency_key, status
    ) values (
      auth.uid(), v_bill.wallet_id, v_bill.category_id, v_amount_paid, v_txn_type,
      format('Bill: %s', v_bill.name), v_payment_date, '{}', '{}', v_bill.id,
      p_idempotency_key, 'completed'
    )
    returning id into v_new_txn_id;

    update public.bills set transaction_id = v_new_txn_id where id = p_id;
  end if;

  if v_bill.obligation_id is not null then
    select * into v_obligation from public.obligations where id = v_bill.obligation_id;
    if found and v_obligation.status not in ('settled', 'archived') then
      v_new_remaining := round(greatest(0, v_obligation.remaining_balance - v_amount_paid)::numeric, 2);
      v_new_paid_installments := case when v_obligation.is_installment
        then v_obligation.paid_installments + 1 else v_obligation.paid_installments end;
      v_new_obl_status := case
        when v_new_remaining <= 0 then 'settled'
        when v_new_paid_installments > 0 then 'partially_paid'
        else 'active'
      end;

      update public.obligations
      set remaining_balance = v_new_remaining,
          paid_installments = v_new_paid_installments,
          status = v_new_obl_status
      where id = v_obligation.id;
    end if;
  end if;

  if v_bill.is_recurring and v_bill.recurring_frequency is not null then
    v_next_due_date := case
      when v_bill.recurring_frequency = 'daily' and v_bill.recurring_interval_days is not null
        then v_bill.due_date + make_interval(days => v_bill.recurring_interval_days)
      else public.calculate_next_due_date(v_bill.due_date, v_bill.recurring_frequency)
    end;

    insert into public.bills (
      owner_id, name, amount, category_id, due_date, is_recurring, recurring_frequency,
      wallet_id, reminder, reminder_days, notes, payment_status, status, parent_bill_id, type,
      pays_wallet_id, recurring_interval_days
    ) values (
      v_bill.owner_id, v_bill.name, v_bill.amount, v_bill.category_id, v_next_due_date,
      v_bill.is_recurring, v_bill.recurring_frequency, v_bill.wallet_id, v_bill.reminder,
      v_bill.reminder_days, v_bill.notes, 'unpaid', 'active',
      coalesce(v_bill.parent_bill_id, v_bill.id), v_bill.type,
      v_bill.pays_wallet_id, v_bill.recurring_interval_days
    )
    returning * into v_next_bill;

    if v_bill.wallet_id is not null then
      insert into public.transactions (
        owner_id, wallet_id, category_id, amount, type, description, date,
        attachments, tags, bill_id, status
      ) values (
        v_bill.owner_id, v_bill.wallet_id, v_bill.category_id, v_bill.amount, v_txn_type,
        format('Bill: %s', v_bill.name), v_next_due_date, '{}', '{}', v_next_bill.id, 'pending'
      )
      returning * into v_next_txn;

      update public.bills set transaction_id = v_next_txn.id where id = v_next_bill.id;
    end if;
  end if;

  update public.bills
  set paid_amount = v_amount_paid, last_paid_date = v_payment_date, payment_status = v_payment_status
  where id = p_id;

  return jsonb_build_object(
    'billId', p_id,
    'amountPaid', v_amount_paid,
    'nextDueDate', v_next_due_date,
    'isRecurring', v_bill.is_recurring
  );
end;
$$;

grant execute on function public.bills_mark_paid(uuid, numeric, timestamptz, text) to authenticated;

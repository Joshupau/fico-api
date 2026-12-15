-- Income bills (like a salary) can be marked received with the amount that actually came in:
-- more than planned (13th month pay, overtime) or less (an absence). Any amount settles an
-- income bill, so it shows as received instead of "partial" and isn't offered again.
-- Expenses keep the old rule: paying less than the bill leaves it partial.
-- The next recurring copy still uses the planned amount.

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

  v_payment_status := case
    when v_bill.type::text = 'income' or v_amount_paid >= v_bill.amount then 'paid'
    else 'partial'
  end;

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
    v_next_due_date := public.calculate_next_due_date(v_bill.due_date, v_bill.recurring_frequency);

    insert into public.bills (
      owner_id, name, amount, category_id, due_date, is_recurring, recurring_frequency,
      wallet_id, reminder, reminder_days, notes, payment_status, status, parent_bill_id, type,
      pays_wallet_id
    ) values (
      v_bill.owner_id, v_bill.name, v_bill.amount, v_bill.category_id, v_next_due_date,
      v_bill.is_recurring, v_bill.recurring_frequency, v_bill.wallet_id, v_bill.reminder,
      v_bill.reminder_days, v_bill.notes, 'unpaid', 'active',
      coalesce(v_bill.parent_bill_id, v_bill.id), v_bill.type,
      v_bill.pays_wallet_id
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

notify pgrst, 'reload schema';

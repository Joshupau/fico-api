-- Archived wallets: one rule, plus a way to merge or delete them.
--
-- Rule: an archived wallet counts in history only. Its past transactions stay in monthly
-- summaries and category totals, but from the moment it was archived it adds nothing to current
-- balances, net worth, safe-to-spend, runway or budgets. archived_at records that moment so a
-- look-back to an earlier date can still show it.
--
-- Merge moves every transaction and link from one wallet into another, then deletes the first.
-- Delete removes a wallet that has nothing attached to it. Both check ownership themselves.

alter table public.wallets add column if not exists archived_at timestamptz;

-- The AI cache only remembers a wallet; it should never block deleting one (server only).
alter table public.finance_agent_cache drop constraint if exists finance_agent_cache_wallet_id_fkey;
alter table public.finance_agent_cache
  add constraint finance_agent_cache_wallet_id_fkey foreign key (wallet_id) references public.wallets(id) on delete set null;

-- Wallets already archived: the last edit is the best record of when that happened.
update public.wallets set archived_at = updated_at where status = 'archived' and archived_at is null;

create or replace function public.wallets_track_archived_at()
returns trigger
language plpgsql
as $$
begin
  if new.status = 'archived' and (tg_op = 'INSERT' or old.status is distinct from 'archived') then
    new.archived_at := coalesce(new.archived_at, now());
  elsif new.status <> 'archived' then
    new.archived_at := null;
  end if;
  return new;
end;
$$;

drop trigger if exists wallets_track_archived_at on public.wallets;
create trigger wallets_track_archived_at
  before insert or update of status on public.wallets
  for each row execute function public.wallets_track_archived_at();

-- What a merge would do, or does when p_apply is true. Returns the balances before and after and
-- the moved transactions that look like ones the target already has (same type and amount, at
-- most 2 days apart). Those are tagged 'possible duplicate' for review; nothing is dropped.
--
-- p_keep_leftover: money in the source that no transaction explains (an opening balance, say).
-- True adds it to the target; false drops it, for a wallet whose balance was entered again in the
-- target.
create or replace function public.wallets_merge(
  p_source uuid,
  p_target uuid,
  p_keep_leftover boolean default false,
  p_apply boolean default false
)
returns jsonb
language plpgsql
as $$
declare
  v_uid uuid := auth.uid();
  v_src public.wallets;
  v_tgt public.wallets;
  v_sign int;
  v_moved_effect numeric;
  v_leftover numeric;
  v_after numeric;
  v_count int;
  v_between int;
  v_dupes jsonb;
begin
  if v_uid is null then
    raise exception 'Sign in first.' using errcode = '42501';
  end if;
  if p_source is null or p_target is null or p_source = p_target then
    raise exception 'Pick two different wallets.' using errcode = 'P0001';
  end if;

  -- Locked in id order so two merges at once cannot deadlock.
  perform 1 from public.wallets where id in (p_source, p_target) and owner_id = v_uid order by id for update;
  select * into v_src from public.wallets where id = p_source and owner_id = v_uid;
  select * into v_tgt from public.wallets where id = p_target and owner_id = v_uid;
  if v_src.id is null or v_tgt.id is null then
    raise exception 'Wallet not found.' using errcode = 'P0002';
  end if;
  if upper(v_src.currency) <> upper(v_tgt.currency) then
    raise exception 'These wallets use different currencies.' using errcode = 'P0001';
  end if;
  -- A card's balance is what is owed, so it only merges with another card.
  if (v_src.type::text = 'credit_card') <> (v_tgt.type::text = 'credit_card') then
    raise exception 'A credit card can only be merged into another credit card.' using errcode = 'P0001';
  end if;

  select count(*) into v_between
  from public.transactions
  where owner_id = v_uid and type::text = 'transfer'
    and ((wallet_id = p_source and to_wallet_id = p_target) or (wallet_id = p_target and to_wallet_id = p_source));
  if v_between > 0 then
    raise exception '% transfer(s) between these two wallets would become transfers to itself. Delete them first.', v_between
      using errcode = 'P0001';
  end if;

  v_sign := case when v_src.type::text = 'credit_card' then -1 else 1 end;

  select count(distinct t.id), coalesce(sum(e.delta) filter (where e.wallet_id = p_source), 0)
    into v_count, v_moved_effect
  from public.transactions t
  left join lateral public.transaction_balance_effects(t) e on true
  where t.owner_id = v_uid and (t.wallet_id = p_source or t.to_wallet_id = p_source);
  v_moved_effect := round(v_sign * v_moved_effect, 2);

  v_leftover := round(v_src.balance - v_moved_effect, 2);
  v_after := round(v_tgt.balance + v_moved_effect + case when p_keep_leftover then v_leftover else 0 end, 2);

  with moved as (
    select t.id, t.type, t.amount, t.date, t.description
    from public.transactions t
    where t.owner_id = v_uid and (t.wallet_id = p_source or t.to_wallet_id = p_source)
  ), hits as (
    select distinct on (m.id) m.id, m.type::text as type, m.amount, m.date, m.description,
           k.id as match_id, k.description as match_description, k.date as match_date
    from moved m
    join public.transactions k
      on k.owner_id = v_uid
     and (k.wallet_id = p_target or k.to_wallet_id = p_target)
     and k.type = m.type and k.amount = m.amount
     and abs(extract(epoch from (k.date - m.date))) <= 2 * 86400
    order by m.id, abs(extract(epoch from (k.date - m.date)))
  )
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', id, 'type', type, 'amount', amount, 'date', date, 'description', description,
    'matchId', match_id, 'matchDescription', match_description, 'matchDate', match_date
  ) order by date desc), '[]'::jsonb) into v_dupes
  from hits;

  if p_apply then
    update public.transactions set wallet_id = p_target where owner_id = v_uid and wallet_id = p_source;
    update public.transactions set to_wallet_id = p_target where owner_id = v_uid and to_wallet_id = p_source;
    update public.transactions
      set tags = array_append(tags, 'possible duplicate')
      where owner_id = v_uid
        and id in (select (d->>'id')::uuid from jsonb_array_elements(v_dupes) d)
        and not ('possible duplicate' = any(tags));
    update public.bills set wallet_id = p_target where owner_id = v_uid and wallet_id = p_source;
    update public.bills set pays_wallet_id = p_target where owner_id = v_uid and pays_wallet_id = p_source;
    update public.obligations set wallet_id = p_target where owner_id = v_uid and wallet_id = p_source;
    update public.investments set wallet_id = p_target where owner_id = v_uid and wallet_id = p_source;
    update public.rules set set_wallet_id = p_target where owner_id = v_uid and set_wallet_id = p_source;
    update public.goals
      set linked_wallet_ids = array(select distinct unnest(array_replace(linked_wallet_ids, p_source, p_target)))
      where owner_id = v_uid and p_source = any(linked_wallet_ids);
    update public.wallets set balance = v_after where id = p_target;
    delete from public.wallets where id = p_source;
  end if;

  return jsonb_build_object(
    'applied', p_apply,
    'source', jsonb_build_object('id', v_src.id, 'name', v_src.name, 'balance', v_src.balance),
    'target', jsonb_build_object('id', v_tgt.id, 'name', v_tgt.name, 'balanceBefore', v_tgt.balance, 'balanceAfter', v_after),
    'transactions', v_count,
    'movedEffect', v_moved_effect,
    'leftover', v_leftover,
    'keepLeftover', p_keep_leftover,
    'possibleDuplicates', v_dupes
  );
end;
$$;

grant execute on function public.wallets_merge(uuid, uuid, boolean, boolean) to authenticated;

-- Deletes a wallet only when nothing points at it; otherwise says what does, so the app can offer
-- a merge instead. Rules that set this wallet just lose that field.
create or replace function public.wallets_delete(p_id uuid)
returns jsonb
language plpgsql
as $$
declare
  v_uid uuid := auth.uid();
  v_w public.wallets;
  v_txns int;
  v_links int;
begin
  if v_uid is null then
    raise exception 'Sign in first.' using errcode = '42501';
  end if;
  select * into v_w from public.wallets where id = p_id and owner_id = v_uid for update;
  if v_w.id is null then
    raise exception 'Wallet not found.' using errcode = 'P0002';
  end if;

  select count(*) into v_txns from public.transactions
  where owner_id = v_uid and (wallet_id = p_id or to_wallet_id = p_id);
  if v_txns > 0 then
    raise exception 'This wallet has % transaction(s). Merge it into another wallet instead.', v_txns
      using errcode = 'P0001';
  end if;

  select (select count(*) from public.bills where owner_id = v_uid and (wallet_id = p_id or pays_wallet_id = p_id))
       + (select count(*) from public.obligations where owner_id = v_uid and wallet_id = p_id)
       + (select count(*) from public.investments where owner_id = v_uid and wallet_id = p_id)
    into v_links;
  if v_links > 0 then
    raise exception 'Bills, debts or investments still use this wallet. Merge it into another wallet instead.'
      using errcode = 'P0001';
  end if;

  update public.goals set linked_wallet_ids = array_remove(linked_wallet_ids, p_id)
  where owner_id = v_uid and p_id = any(linked_wallet_ids);
  delete from public.wallets where id = p_id;

  return jsonb_build_object('deleted', p_id, 'name', v_w.name, 'balance', v_w.balance);
end;
$$;

grant execute on function public.wallets_delete(uuid) to authenticated;

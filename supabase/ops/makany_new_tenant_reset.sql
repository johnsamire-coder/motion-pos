-- Makany (2026-12): the shop is rented to a new person. Same staff, new stock bought by him. The old owner's data is kept
-- in a full archive (taken by the .sh before this runs) and removed from the live system:
--   removed: sales, orders, payments, shifts, days, cash moves, expenses, journal entries, stock (balances, moves, counts),
--            purchase orders / receipts / supplier invoices / supplier payments and balances, staff ledger (advances,
--            shortages), attendance, payroll, customers, hospitality, audit log;
--   kept:    staff (all, same PINs except the 2 admins below), suppliers (names and prices), menu, prices, recipes,
--            ingredients (definitions, units, packs), tables / QR, settings, chart of accounts, company, branches, stores.
--   admins:  PIN 2710 -> 2810, PIN 0410 -> 0000.   InstaPay number / link: removed from the receipt and the QR menu.
-- Same deletes as the Settings reset (028, pos_system_reset) but the staff and the suppliers stay.
-- Stops and changes nothing if a shift or an order is still open, or the PINs are not as checked.
-- All or nothing, runs once. Run: sudo bash /opt/motionpos/repo/supabase/ops/makany_new_tenant_reset.sh
\set ON_ERROR_STOP 1
\pset footer off
\pset pager off
begin;

\echo '== before'
select (select count(*) from orders) as orders, (select count(*) from pos_shifts) as shifts,
       (select count(*) from journal_entries) as journal, (select count(*) from stock_movements) as stock_moves,
       (select count(*) from purchase_orders) as purchase_orders, (select count(*) from staff) as staff,
       (select count(*) from suppliers) as suppliers, (select count(*) from products) as menu_items,
       (select count(*) from ingredients) as ingredients;

do $fix$
declare
  t text;
  n bigint;
  v_counts jsonb := '{}'::jsonb;
  v_a uuid;
  v_b uuid;
begin
  if length('إكراميات') <> 8 then
    raise exception 'STOP: file read with the wrong encoding, nothing changed';
  end if;
  if (select count(*) from companies) <> 1 then
    raise exception 'STOP: more than one company here, nothing changed';
  end if;
  if exists (select 1 from pos_shifts where closed_at is null) then
    raise exception 'STOP: a shift is still open: close it first (the last shift of the old owner), nothing changed';
  end if;
  if exists (select 1 from orders where status in ('open', 'sent', 'preparing', 'ready', 'served')) then
    raise exception 'STOP: % order(s) still open: close or cancel them first, nothing changed',
      (select count(*) from orders where status in ('open', 'sent', 'preparing', 'ready', 'served'));
  end if;

  -- the 2 admin PINs (checked before anything is deleted)
  if (select count(*) from staff where pin_hash is not null and pin_hash = extensions.crypt('2710', pin_hash)) <> 1
     or (select count(*) from staff where pin_hash is not null and pin_hash = extensions.crypt('0410', pin_hash)) <> 1 then
    raise exception 'STOP: PIN 2710 or 0410 is not exactly one user (already changed?), nothing changed';
  end if;
  if exists (select 1 from staff where pin_hash is not null
              and (pin_hash = extensions.crypt('2810', pin_hash) or pin_hash = extensions.crypt('0000', pin_hash))) then
    raise exception 'STOP: PIN 2810 or 0000 is already used by someone, nothing changed';
  end if;
  select id into v_a from staff where pin_hash is not null and pin_hash = extensions.crypt('2710', pin_hash);
  select id into v_b from staff where pin_hash is not null and pin_hash = extensions.crypt('0410', pin_hash);

  perform set_config('motionpos.system_reset', 'on', true);
  foreach t in array array['order_item_modifiers', 'order_split_items', 'payments', 'order_splits', 'order_station_status',
      'order_logs', 'hospitality_orders', 'order_items', 'customer_ledger', 'customer_followups', 'customer_feedback', 'qr_orders',
      'service_requests', 'tip_payouts', 'pos_cash_moves', 'expenses', 'orders', 'pos_days', 'pos_shifts', 'accounting_audit_logs',
      'journal_entry_lines', 'journal_entries', 'opening_balances', 'custody_ledger', 'staff_ledger', 'staff_attendance',
      'payroll_lines', 'payroll_runs', 'goods_receipt_files', 'goods_receipt_items', 'goods_receipts', 'supplier_invoices',
      'supplier_payments', 'supplier_ledger', 'purchase_order_items', 'purchase_orders', 'stock_movements', 'warehouse_stock',
      'inv_counts', 'inv_transfer_lines', 'inv_transfers', 'stock_adjustments', 'stock_takes', 'stock_transfers', 'waste_logs',
      'variance_investigations', 'ingredient_cost_history', 'customers', 'settings_logs', 'sync_conflicts', 'order_sequences',
      'login_attempts', 'manager_pin_attempts'] loop
    if to_regclass('public.' || quote_ident(t)) is not null then
      execute format('delete from public.%I x where x.ctid is not null', t);
      get diagnostics n = row_count;
      if n > 0 then
        v_counts := v_counts || jsonb_build_object(t, n);
      end if;
    end if;
  end loop;
  update tables set status = 'available' where status is distinct from 'available';
  update ingredients set stock_quantity = 0 where coalesce(stock_quantity, 0) <> 0;
  update fiscal_periods set status = 'open', closed_by = null, closed_at = null where status is distinct from 'open';
  -- suppliers stay, their balance starts at zero (if the table keeps one)
  if exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'suppliers' and column_name = 'current_balance') then
    execute 'update public.suppliers set current_balance = 0 where coalesce(current_balance, 0) <> 0';
  end if;
  if exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'staff' and column_name = 'current_balance') then
    execute 'update public.staff set current_balance = 0 where coalesce(current_balance, 0) <> 0';
  end if;
  perform set_config('motionpos.system_reset', 'off', true);

  -- admins (logged in the audit log, which starts fresh with this)
  update staff set pin_hash = extensions.crypt('2810', extensions.gen_salt('bf', 8)) where id = v_a;
  update staff set pin_hash = extensions.crypt('0000', extensions.gen_salt('bf', 8)) where id = v_b;
  delete from staff_sessions where staff_id in (v_a, v_b);  -- the 2 admins log in again with the new PIN

  -- InstaPay off the receipt and the menu until the new numbers come
  update app_settings set data = data || '{"instapay": "", "instapay_link": ""}'::jsonb, updated_at = now() where section = 'payinfo';

  delete from audit_log where at < now() or at is null;  -- keeps only what this reset itself just changed
  raise notice 'DELETED: %', v_counts;
end;
$fix$;

\echo '== after'
select (select count(*) from orders) as orders, (select count(*) from pos_shifts) as shifts,
       (select count(*) from journal_entries) as journal, (select count(*) from stock_movements) as stock_moves,
       (select count(*) from purchase_orders) as purchase_orders, (select count(*) from staff) as staff,
       (select count(*) from suppliers) as suppliers, (select count(*) from products) as menu_items,
       (select count(*) from ingredients) as ingredients;
\echo '== admins'
select s.name, r.name as role, case when s.pin_hash = extensions.crypt('2810', s.pin_hash) then '2810'
                                    when s.pin_hash = extensions.crypt('0000', s.pin_hash) then '0000' else '-' end as pin
  from staff s join roles r on r.id = s.role_id where r.name = 'owner' order by 1;
\echo '== payment numbers on the receipt'
select coalesce(nullif(data->>'instapay', ''), '(فاضي)') as instapay, coalesce(nullif(data->>'wallet', ''), '(فاضي)') as wallet
  from app_settings where section = 'payinfo';
commit;

-- Makany: how long each part of the dashboard takes (the 504 came from dashboard_secure). READ ONLY.
-- Run: sudo -u postgres psql -X -p 5433 -d motionpos < /opt/motionpos/repo/supabase/ops/makany_dashboard_timing.sql
\pset footer off
\pset pager off
\timing on
begin;
set local statement_timeout = '120s';
select id as co from companies limit 1 \gset
\echo '== sizes'
select (select count(*) from orders) as orders, (select count(*) from order_items) as items,
       (select count(*) from stock_movements) as stock_moves, (select count(*) from journal_entry_lines) as journal_lines,
       (select count(*) from accounts) as accounts, (select count(*) from products) as products;
\echo '== A) monthly P&L block (pos_pnl_month)'
select length(public.pos_pnl_month(:'co', null, public.pos_local_date(now()))::text) as a_pnl_month;
\echo '== B) one day of account balances'
select count(*) as b_balances_one_day from public.pos_account_balances(:'co', current_date, current_date, null);
\echo '== C) orders of this month'
select count(*) as c_orders_month from public.pos_rpt_orders(:'co', null, date_trunc('month', now())::date, current_date);
\echo '== D) stock moves scan'
select count(*) as d_stock_moves from public.stock_movements sm where sm.company_id = :'co'
   and public.pos_local_date(sm.created_at) between current_date - 1 and current_date and sm.movement_type in ('sale', 'waste');
\echo '== E) product cost x products'
select count(*) as e_costs, sum(public.pos_product_cost(p.id)) from products p;
\echo '== F) low stock'
select count(*) as f_low_stock from public.ingredients i where coalesce(i.min_stock_alert, 0) > 0
   and coalesce((select sum(ws.quantity) from public.warehouse_stock ws where ws.ingredient_id = i.id), 0) < i.min_stock_alert;
\echo '== G) dead rows / vacuum'
select relname, n_live_tup, n_dead_tup, last_autovacuum::timestamp(0), last_autoanalyze::timestamp(0)
  from pg_stat_user_tables where relname in ('orders', 'order_items', 'stock_movements', 'journal_entry_lines', 'journal_entries',
                                             'staff_sessions', 'sync_log', 'audit_log', 'order_logs') order by n_dead_tup desc;
rollback;

-- 048_fast_month_pnl.sql
-- The dashboard took 46 s at the end of December (nginx 504 after 60 s, and the waiting calls held the API connections, so
-- the cashier got "Timed out acquiring connection"). The slow part was pos_pnl_month (the month block of the dashboard and of
-- the daily P&L screen): for every day of the month it re-read all the orders, all the stock moves (twice) and all the journal
-- lines, so it got slower each day of the month. Now it reads each table once and groups by business day.
-- Same numbers: the business day is the one of pos_local_date (Cairo time minus the day start hour), orders as pos_rpt_orders
-- (046: closed, not hospitality, on the day paid), expenses as pos_account_balances (posted / reversed, by entry date).
-- Changed: pos_pnl_month (copied from 021_phase15_owner_features.sql, only the day rows rewritten). No tables changed.
-- Rules: begin/commit, preflight (needs 047), version bump to 048, grants loop, rolled-back self-test.

begin;

do $preflight$
begin
  if length('إكراميات') <> 8 then
    raise exception 'file_encoding_broken: read the file as UTF-8';
  end if;
  if public.motionpos_version_public() not in ('047', '048') then
    raise exception 'schema_preflight_failed: run 047 first';
  end if;
end;
$preflight$;

-- pos_pnl_month: copied from 021_phase15_owner_features.sql, the day rows in one pass per table
create or replace function public.pos_pnl_month(p_company_id uuid, p_branch_id uuid, p_month date)
returns jsonb
language plpgsql
stable
security definer
set search_path = public, extensions
as $$
declare
  v_start date := date_trunc('month', coalesce(p_month, public.pos_local_date(now())))::date;
  v_end date := (date_trunc('month', coalesce(p_month, public.pos_local_date(now()))) + interval '1 month - 1 day')::date;
  v_today date := public.pos_local_date(now());
  v_last date;
  v_days int;
  v_elapsed int;
  v_lines jsonb;
  v_fixed numeric;
  v_accounts uuid[];
  v_estimates int;
  v_rows jsonb;
  v_tot record;
  v_h int := public.pos_day_start_hour();
  v_t0 timestamptz;
  v_t1 timestamptz;
begin
  v_days := extract(day from v_end)::int;
  v_last := least(v_today, v_end);
  v_elapsed := greatest(0, v_last - v_start + 1);

  with tpl as (
    select e.account_id, string_agg(distinct coalesce(r.description, e.name), '، ') as name, sum(r.amount) as budget
      from public.expense_recurring r join public.expense_categories e on e.id = r.category_id
     where r.company_id = p_company_id and r.is_active is true and e.account_id is not null
       and (p_branch_id is null or r.branch_id is null or r.branch_id = p_branch_id)
     group by e.account_id
  ), act as (
    select b.account_id, b.balance from public.pos_account_balances(p_company_id, v_start, v_end, p_branch_id) b
     where b.account_id in (select account_id from tpl)
  )
  select coalesce(jsonb_agg(jsonb_build_object('name', t.name, 'account', a2.code || ' - ' || a2.name_ar, 'budget', t.budget,
                                               'actual', coalesce(a.balance, 0),
                                               'used', case when coalesce(a.balance, 0) > 0 then a.balance else t.budget end,
                                               'kind', case when coalesce(a.balance, 0) > 0 then 'actual' else 'estimate' end)
                            order by t.budget desc), '[]'::jsonb),
         coalesce(sum(case when coalesce(a.balance, 0) > 0 then a.balance else t.budget end), 0),
         coalesce(array_agg(t.account_id), '{}'::uuid[]),
         count(*) filter (where coalesce(a.balance, 0) <= 0)
    into v_lines, v_fixed, v_accounts, v_estimates
    from tpl t left join act a on a.account_id = t.account_id left join public.accounts a2 on a2.id = t.account_id;

  -- the business day of a time = (Cairo time - day start hour)::date, as pos_local_date; computed once, then one pass per table
  v_t0 := (v_start::timestamp + make_interval(hours => v_h)) at time zone 'Africa/Cairo';
  v_t1 := ((v_last + 1)::timestamp + make_interval(hours => v_h)) at time zone 'Africa/Cairo';
  with days as (
    select g.d::date as day from generate_series(v_start, v_last, interval '1 day') g(d) where v_elapsed > 0
  ), so as (
    -- as pos_rpt_orders (046): closed, not hospitality, on the day it was paid
    select ((coalesce(o.closed_at, o.created_at) at time zone 'Africa/Cairo') - make_interval(hours => v_h))::date as day,
           sum(o.total_amount - o.tax_amount) as revenue, sum(o.total_amount) as sales
      from public.orders o
     where o.company_id = p_company_id and o.status = 'closed' and coalesce(o.payment_method, '') <> 'hospitality'
       and (p_branch_id is null or o.branch_id = p_branch_id)
       and coalesce(o.closed_at, o.created_at) >= v_t0 and coalesce(o.closed_at, o.created_at) < v_t1
     group by 1
  ), sm as (
    select ((s.created_at at time zone 'Africa/Cairo') - make_interval(hours => v_h))::date as day,
           sum(s.total_cost) filter (where s.movement_type = 'sale') as cogs,
           sum(s.total_cost) filter (where s.movement_type = 'waste') as waste
      from public.stock_movements s
     where s.company_id = p_company_id and s.movement_type in ('sale', 'waste')
       and (p_branch_id is null or s.branch_id = p_branch_id)
       and s.created_at >= v_t0 and s.created_at < v_t1
     group by 1
  ), ex as (
    -- as pos_account_balances per day: expense accounts not in the monthly fixed costs
    select je.entry_date as day,
           sum(case when a.normal_balance = 'debit' then l.debit - l.credit else l.credit - l.debit end) as other_exp
      from public.journal_entry_lines l
      join public.journal_entries je on je.id = l.journal_entry_id
      join public.accounts a on a.id = l.account_id
     where a.company_id = p_company_id and a.account_type = 'expense' and not (a.id = any (v_accounts))
       and je.status in ('posted', 'reversed') and je.entry_date between v_start and v_last
       and (p_branch_id is null or je.branch_id = p_branch_id)
     group by 1
  ), q as (
    select d.day, coalesce(so.revenue, 0) as revenue, coalesce(so.sales, 0) as sales, coalesce(sm.cogs, 0) as cogs,
           coalesce(sm.waste, 0) as waste, coalesce(ex.other_exp, 0) as other_exp
      from days d
      left join so on so.day = d.day
      left join sm on sm.day = d.day
      left join ex on ex.day = d.day
  )
  select coalesce(jsonb_agg(jsonb_build_object('day', q.day, 'sales', q.sales, 'revenue', q.revenue, 'cogs', q.cogs, 'waste', q.waste,
                                               'gross_profit', q.revenue - q.cogs - q.waste, 'other_expenses', q.other_exp,
                                               'fixed_share', round(v_fixed / v_days, 2),
                                               'net', round(q.revenue - q.cogs - q.waste - q.other_exp - v_fixed / v_days, 2))
                            order by q.day), '[]'::jsonb)
    into v_rows from q;

  select coalesce(sum((r->>'revenue')::numeric), 0) as revenue, coalesce(sum((r->>'sales')::numeric), 0) as sales,
         coalesce(sum((r->>'cogs')::numeric), 0) as cogs, coalesce(sum((r->>'waste')::numeric), 0) as waste,
         coalesce(sum((r->>'other_expenses')::numeric), 0) as other_exp
    into v_tot from jsonb_array_elements(v_rows) r;

  return jsonb_build_object('month', to_char(v_start, 'YYYY-MM'), 'from', v_start, 'to', v_end, 'days_in_month', v_days,
    'days_passed', v_elapsed, 'fixed_month', round(v_fixed, 2), 'fixed_daily', round(v_fixed / v_days, 2),
    'estimate_lines', v_estimates, 'fixed_lines', v_lines, 'days', v_rows,
    'mtd', jsonb_build_object('sales', v_tot.sales, 'revenue', v_tot.revenue, 'cogs', v_tot.cogs, 'waste', v_tot.waste,
                              'gross_profit', v_tot.revenue - v_tot.cogs - v_tot.waste, 'other_expenses', v_tot.other_exp,
                              'fixed', round(v_fixed * v_elapsed / v_days, 2),
                              'net', round(v_tot.revenue - v_tot.cogs - v_tot.waste - v_tot.other_exp - v_fixed * v_elapsed / v_days, 2)),
    'forecast', case when v_elapsed = 0 then null else jsonb_build_object(
                  'revenue', round(v_tot.revenue / v_elapsed * v_days, 2),
                  'gross_profit', round((v_tot.revenue - v_tot.cogs - v_tot.waste) / v_elapsed * v_days, 2),
                  'other_expenses', round(v_tot.other_exp / v_elapsed * v_days, 2),
                  'fixed', round(v_fixed, 2),
                  'net', round((v_tot.revenue - v_tot.cogs - v_tot.waste - v_tot.other_exp) / v_elapsed * v_days - v_fixed, 2),
                  'break_even_daily_sales', case when v_tot.revenue > 0
                      then round((v_fixed / v_days) / nullif((v_tot.revenue - v_tot.cogs - v_tot.waste) / v_tot.revenue, 0), 2) end) end);
end;
$$;

create or replace function public.motionpos_version_public()
returns text
language sql
immutable
as $$
  select '048'
$$;

do $grants$
declare
  f record;
begin
  for f in
    select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and (p.proname like 'pos\_%' or p.proname like 'trg\_%')
  loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
  end loop;
  for f in
    select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and (p.proname like '%\_secure' or p.proname like '%\_public')
  loop
    execute format('revoke all on function %s from public', f.sig);
    execute format('grant execute on function %s to anon, authenticated, service_role', f.sig);
  end loop;
end;
$grants$;

do $selftest$
declare
  v_co uuid;
  v_br uuid;
  v_brand uuid;
  v_res jsonb;
  v_day jsonb;
  v_t0 timestamptz;
begin
  begin
    perform set_config('motionpos.sync_apply', 'on', true);
    insert into public.companies (name) values ('selftest048') returning id into v_co;
    insert into public.brands (company_id, name) values (v_co, 'selftest048') returning id into v_brand;
    insert into public.branches (name, brand_id) values ('selftest048', v_brand) returning id into v_br;
    -- 2 sales on the 2nd of the month at 13:00 Cairo, one cancelled, one hospitality; one sale move and one waste move
    v_t0 := ((date_trunc('month', public.pos_local_date(now())) + interval '1 day')::timestamp + interval '13 hours') at time zone 'Africa/Cairo';
    insert into public.orders (company_id, branch_id, status, total_amount, tax_amount, created_at, closed_at, payment_method) values
      (v_co, v_br, 'closed', 100, 10, v_t0, v_t0, 'cash'), (v_co, v_br, 'closed', 50, 0, v_t0, v_t0, 'card'),
      (v_co, v_br, 'cancelled', 70, 0, v_t0, null, 'cash'), (v_co, v_br, 'closed', 30, 0, v_t0, v_t0, 'hospitality');
    insert into public.stock_movements (company_id, branch_id, movement_type, quantity, unit_cost, total_cost, created_at) values
      (v_co, v_br, 'sale', 1, 40, 40, v_t0), (v_co, v_br, 'waste', 1, 5, 5, v_t0), (v_co, v_br, 'purchase', 1, 99, 99, v_t0);
    v_res := public.pos_pnl_month(v_co, v_br, public.pos_local_date(now()));
    select d into v_day from jsonb_array_elements(v_res->'days') d where (d->>'day')::date = public.pos_local_date(v_t0);
    if public.pos_local_date(now()) >= public.pos_local_date(v_t0) and (v_day is null
       or (v_day->>'sales')::numeric <> 150 or (v_day->>'revenue')::numeric <> 140
       or (v_day->>'cogs')::numeric <> 40 or (v_day->>'waste')::numeric <> 5) then
      raise exception 'SELFTEST day row wrong: %', v_day;
    end if;
    if public.motionpos_version_public() <> '048' then raise exception 'SELFTEST version'; end if;
    raise notice 'MOTIONPOS-048-SELFTEST-OK';
    raise exception using errcode = 'P0099', message = 'selftest_rollback';
  exception when sqlstate 'P0099' then
    null;
  end;
end;
$selftest$;

notify pgrst, 'reload schema';

commit;

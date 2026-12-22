-- Makany: everything done by the user whose PIN is 0000 (المالك) since the new-tenant reset (2026-12-15).
-- READ ONLY: changes nothing. Times are Cairo time.
-- Run: sudo -u postgres psql -X -p 5433 -d motionpos < /opt/motionpos/repo/supabase/ops/makany_who_used_0000.sql
\set ON_ERROR_STOP 1
\pset footer off
\pset pager off
begin;

create temp table w_staff on commit drop as
  select s.id, s.name from staff s where s.pin_hash is not null and s.pin_hash = extensions.crypt('0000', s.pin_hash);
create temp table w_since on commit drop as select timestamptz '2026-12-15 07:00:00+00' as t;

\echo '== 1) the user with PIN 0000'
select s.name, r.name as role, s.is_active from staff s join roles r on r.id = s.role_id where s.id in (select id from w_staff);

\echo '== 2) logins of this user (each line = one time the PIN was typed and accepted)'
select to_char(ss.created_at at time zone 'Africa/Cairo', 'YYYY-MM-DD HH24:MI') as login_cairo,
       to_char(ss.revoked_at at time zone 'Africa/Cairo', 'YYYY-MM-DD HH24:MI') as logged_out
  from staff_sessions ss
 where ss.staff_id in (select id from w_staff) and ss.created_at >= (select t from w_since)
 order by ss.created_at;

\echo '== 3) what this user did, by day'
with ev as (
  select a.at as t, a.table_name as what from audit_log a where a.staff_id in (select id from w_staff)
  union all select l.created_at, 'order:' || l.action from order_logs l where l.user_id in (select id from w_staff)
  union all select g.created_at, 'settings' from settings_logs g where g.staff_id in (select id from w_staff)
)
select to_char(t at time zone 'Africa/Cairo', 'YYYY-MM-DD') as day, what, count(*) as times
  from ev where t >= (select t from w_since) group by 1, 2 order by 1, 3 desc;

\echo '== 4) full list of what this user did (latest 300)'
with ev as (
  select a.at as t, a.table_name || ' ' || a.action as what, coalesce(a.label, '') as detail,
         case when a.table_name = 'staff_sessions' then '' else left(coalesce(a.changes::text, ''), 160) end as changes
    from audit_log a where a.staff_id in (select id from w_staff)
  union all
  select l.created_at, 'order ' || l.action, coalesce(o.order_number, '') || ' ' || coalesce(o.total_amount::text, ''),
         left(coalesce(l.details::text, ''), 160)
    from order_logs l left join orders o on o.id = l.order_id where l.user_id in (select id from w_staff)
  union all
  select g.created_at, 'settings ' || g.action, '', left(coalesce(g.details::text, ''), 160)
    from settings_logs g where g.staff_id in (select id from w_staff)
  union all
  select m.created_at, 'cash ' || m.move_type, m.amount::text || ' ' || coalesce(m.reason, ''), ''
    from pos_cash_moves m where m.staff_id in (select id from w_staff) or m.approved_by in (select id from w_staff)
  union all
  select e.created_at, 'expense', e.amount::text || ' ' || coalesce(e.description, ''), ''
    from expenses e where e.created_by::text in (select id::text from w_staff) or e.approved_by::text in (select id::text from w_staff)
  union all
  select sh.opened_at, 'shift opened', '', '' from pos_shifts sh where sh.staff_id in (select id from w_staff)
  union all
  select sh.closed_at, 'shift closed', 'expected ' || coalesce(sh.expected_cash::text, '') || ' counted ' || coalesce(sh.counted_cash::text, ''), ''
    from pos_shifts sh where sh.staff_id in (select id from w_staff) and sh.closed_at is not null
)
select to_char(t at time zone 'Africa/Cairo', 'MM-DD HH24:MI') as cairo, what, detail, changes
  from ev where t >= (select t from w_since) order by t desc limit 300;

\echo '== 5) PIN tries on the login screen since the reset (wrong = someone guessing)'
select to_char(attempted_at at time zone 'Africa/Cairo', 'YYYY-MM-DD') as day, client_ip,
       count(*) filter (where success) as accepted, count(*) filter (where not success) as wrong
  from login_attempts where attempted_at >= (select t from w_since) group by 1, 2 order by 1, 2;

\echo '== 6) all logins since the reset, every user (to compare)'
select s.name, count(*) as logins,
       to_char(min(ss.created_at) at time zone 'Africa/Cairo', 'MM-DD HH24:MI') as first,
       to_char(max(ss.created_at) at time zone 'Africa/Cairo', 'MM-DD HH24:MI') as last
  from staff_sessions ss join staff s on s.id = ss.staff_id
 where ss.created_at >= (select t from w_since) group by s.name order by 2 desc;
rollback;  -- read only: nothing is kept

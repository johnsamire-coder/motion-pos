-- Makany: water does not go to the bar. Needs 047 (the 'none' = بدون تحضير station).
-- Water items = names with the word مية / مياه / مياة / ماء / water (not "كريمية" etc.: whole word only).
-- If the water's menu section has only water -> that section becomes بدون تحضير.
-- If the section has other items too (made at the bar) -> a new section "مية" (بدون تحضير) right after it, and the
-- water items move to it; the other items stay at the bar. Prices, recipes and stock do not change.
-- All or nothing. Run: sudo bash /opt/motionpos/repo/supabase/ops/makany_water_no_prep.sh
\set ON_ERROR_STOP 1
\pset footer off
\pset pager off
begin;

do $fix$
declare
  r record;
  v_new uuid;
  v_n int := 0;
begin
  if length('إكراميات') <> 8 then
    raise exception 'STOP: file read with the wrong encoding, nothing changed';
  end if;
  if public.motionpos_version_public() < '047' then
    raise exception 'STOP: run 047 first (motionpos_server.sh sql .../047_no_prep_items.sql), nothing changed';
  end if;
  create temp table mk_water on commit drop as
    select p.id, p.name, p.category_id from products p
     where p.name ~* '(^|[^[:alpha:]])(مية|ميه|مياه|مياة|ماء|water)([^[:alpha:]]|$)';
  if not exists (select 1 from mk_water) then
    raise exception 'STOP: no water item found in the menu, nothing changed';
  end if;
  for r in select c.id, c.name, c.brand_id, c.sort_order, c.show_in_menu, c.station,
                  (select count(*) from products x where x.category_id = c.id and x.id not in (select id from mk_water)) as others
             from categories c where c.id in (select category_id from mk_water) loop
    if r.others = 0 then
      update categories set station = 'none' where id = r.id;
      raise notice 'section "%" (only water) -> بدون تحضير', r.name;
    else
      insert into categories (name, brand_id, station, sort_order, show_in_menu)
      values ('مية', r.brand_id, 'none', coalesce(r.sort_order, 0) + 1, coalesce(r.show_in_menu, true))
      returning id into v_new;
      update products set category_id = v_new where category_id = r.id and id in (select id from mk_water);
      get diagnostics v_n = row_count;
      raise notice 'section "%" has % other item(s) (stay at %) -> % water item(s) moved to the new section "مية" (بدون تحضير)',
        r.name, r.others, r.station, v_n;
    end if;
  end loop;
end;
$fix$;

\echo '== water items now'
select p.name as item, c.name as section, case c.station when 'none' then 'بدون تحضير' else c.station end as goes_to
  from products p join categories c on c.id = p.category_id
 where p.name ~* '(^|[^[:alpha:]])(مية|ميه|مياه|مياة|ماء|water)([^[:alpha:]]|$)' order by 2, 1;
commit;

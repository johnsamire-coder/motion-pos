-- 047_no_prep_items.sql
-- Water (and anything ready on the shelf: cans, bottles) went to the bar screen to be "prepared" like a coffee.
-- A menu section can now be set to 'none' = بدون تحضير: its items do not go to any preparation screen, they are
-- ready the moment they are sent (prep time 0, never late), and an order of only such items is ready at once.
-- Changed: categories_station_check (+ 'none'); trg_order_items_station (copied from 013, skips 'none');
-- new trg_order_items_no_prep (before insert: ready at once); pos_order_kitchen_sync (copied from 012: an order whose
-- sent items are all 'none' is ready); settings2_secure and menu_admin_secure accept 'none' (only that check changed).
-- Rules: begin/commit, preflight (needs 046), version bump to 047, grants loop, rolled-back self-test.

begin;

do $preflight$
begin
  if length('إكراميات') <> 8 then
    raise exception 'file_encoding_broken: read the file as UTF-8';
  end if;
  if public.motionpos_version_public() not in ('046', '047') then
    raise exception 'schema_preflight_failed: run 046 first';
  end if;
end;
$preflight$;

alter table public.categories drop constraint if exists categories_station_check;
alter table public.categories add constraint categories_station_check check (station in ('kitchen', 'bar', 'shisha', 'none'));

-- trg_order_items_station: copied from 013_phase12_customer_requests.sql, a 'none' item makes no station wait
create or replace function public.trg_order_items_station()
returns trigger
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_station text := public.pos_item_station(new.product_id);
  v_status text := 'ready';
begin
  if coalesce(new.status, 'active') = 'active' and v_station <> 'none' then
    if new.ready_at is null then
      insert into public.order_station_status (order_id, station, status)
      values (new.order_id, v_station, 'pending')
      on conflict (order_id, station)
      do update set status = 'pending', updated_at = now(), ready_at = null
              where public.order_station_status.status in ('ready', 'served');
    else
      if new.served_at is not null then
        v_status := 'served';
      end if;
      insert into public.order_station_status (order_id, station, status, ready_at)
      values (new.order_id, v_station, v_status, new.ready_at)
      on conflict (order_id, station) do nothing;
    end if;
  end if;
  perform public.pos_order_kitchen_sync(new.order_id);
  if tg_op = 'UPDATE' then
    if old.order_id is distinct from new.order_id then
      perform public.pos_order_kitchen_sync(old.order_id);
    end if;
  end if;
  return null;
end;
$$;

-- a no-prep item is ready when it is sent (prep time 0, never counted late)
create or replace function public.trg_order_items_no_prep()
returns trigger
language plpgsql
security definer
set search_path = public, extensions
as $$
begin
  if new.ready_at is null and public.pos_item_station(new.product_id) = 'none' then
    new.sent_at := coalesce(new.sent_at, now());
    new.prep_started_at := coalesce(new.prep_started_at, new.sent_at);
    new.ready_at := new.sent_at;
  end if;
  return new;
end;
$$;

drop trigger if exists trg_order_items_no_prep on public.order_items;
create trigger trg_order_items_no_prep
before insert on public.order_items
for each row execute function public.trg_order_items_no_prep();

-- pos_order_kitchen_sync: copied from 012_phases_8_to_11.sql, an order with sent items but no station to wait for is ready
create or replace function public.pos_order_kitchen_sync(p_order_id uuid)
returns void
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_total int;
  v_ready int;
  v_started int;
begin
  select count(*), count(*) filter (where s.status in ('ready', 'served')),
         count(*) filter (where s.status in ('preparing', 'ready', 'served'))
    into v_total, v_ready, v_started
    from public.order_station_status s
   where s.order_id = p_order_id
     and exists (select 1 from public.order_items oi
                  where oi.order_id = s.order_id and coalesce(oi.status, 'active') = 'active'
                    and public.pos_item_station(oi.product_id) = s.station);
  if v_total = 0 and exists (select 1 from public.order_items oi
                              where oi.order_id = p_order_id and coalesce(oi.status, 'active') = 'active'
                                and oi.ready_at is not null) then
    v_total := 1;
    v_ready := 1;
  end if;
  update public.orders
     set kitchen_status = case when v_total > 0 and v_ready = v_total then 'ready'
                               when v_started > 0 then 'preparing' else 'pending' end
   where id = p_order_id;
end;
$$;

-- settings2_secure (043) and menu_admin_secure (026): the station check also accepts 'none'. Only that text changes.
do $accept_none$
declare
  f regprocedure;
  v_def text;
  v_new text;
begin
  foreach f in array array['public.settings2_secure(text,text,jsonb)'::regprocedure,
                           'public.menu_admin_secure(text,text,jsonb)'::regprocedure] loop
    v_def := pg_get_functiondef(f);
    v_new := replace(v_def, 'not in (''kitchen'', ''bar'', ''shisha'')', 'not in (''kitchen'', ''bar'', ''shisha'', ''none'')');
    if v_new = v_def and position('''shisha'', ''none'')' in v_def) = 0 then
      raise exception 'schema_preflight_failed: station check not found in %', f;
    end if;
    execute v_new;
  end loop;
end;
$accept_none$;

create or replace function public.motionpos_version_public()
returns text
language sql
immutable
as $$
  select '047'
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
  v_cw uuid;
  v_cb uuid;
  v_pw uuid;
  v_pc uuid;
  v_o1 uuid;
  v_o2 uuid;
  v_tok text;
  v_res jsonb;
begin
  begin
    insert into public.companies (name) values ('selftest047') returning id into v_co;
    insert into public.branches (name) values ('selftest047') returning id into v_br;
    insert into public.brands (company_id, name) values (v_co, 'selftest047') returning id into v_brand;
    update public.branches set brand_id = v_brand where id = v_br;
    insert into public.staff (name, company_id, branch_id, is_active, pin_hash, role_id)
    values ('selftest047', v_co, v_br, true, extensions.crypt('4747', extensions.gen_salt('bf')),
            (select id from public.roles where name = 'owner' limit 1));
    v_tok := public.staff_login('4747')->>'session_token';
    insert into public.categories (name, brand_id, station) values ('مشروبات ساخنة ست', v_brand, 'bar') returning id into v_cb;
    insert into public.categories (name, brand_id, station) values ('مياه ست', v_brand, 'kitchen') returning id into v_cw;
    v_res := public.settings2_secure(v_tok, 'set_category_station', jsonb_build_object('category_id', v_cw, 'station', 'none'));
    if not coalesce((v_res->>'ok')::boolean, false) or (select station from public.categories where id = v_cw) <> 'none' then
      raise exception 'SELFTEST set none failed: %', v_res;
    end if;
    insert into public.products (name, price, category_id, brand_id) values ('مية ست', 10, v_cw, v_brand) returning id into v_pw;
    insert into public.products (name, price, category_id, brand_id) values ('قهوة ست', 50, v_cb, v_brand) returning id into v_pc;

    -- water + coffee: only the bar waits, the water is ready at once
    insert into public.orders (company_id, branch_id, status, order_type) values (v_co, v_br, 'open', 'dine_in') returning id into v_o1;
    insert into public.order_items (order_id, product_id, quantity, unit_price, total_price) values (v_o1, v_pw, 1, 10, 10), (v_o1, v_pc, 1, 50, 50);
    if (select string_agg(station, ',') from public.order_station_status where order_id = v_o1) <> 'bar' then
      raise exception 'SELFTEST stations wrong: %', (select string_agg(station, ',') from public.order_station_status where order_id = v_o1);
    end if;
    if (select ready_at from public.order_items where order_id = v_o1 and product_id = v_pw) is null
       or (select ready_at from public.order_items where order_id = v_o1 and product_id = v_pc) is not null then
      raise exception 'SELFTEST ready times wrong';
    end if;
    if (select kitchen_status from public.orders where id = v_o1) = 'ready' then
      raise exception 'SELFTEST order ready before the bar';
    end if;
    v_res := public.kds_station_list_secure(v_tok, 'bar');
    if position('مية ست' in v_res::text) > 0 or position('قهوة ست' in v_res::text) = 0 then
      raise exception 'SELFTEST bar screen wrong: %', v_res;
    end if;

    -- water only: no station, order ready
    insert into public.orders (company_id, branch_id, status, order_type) values (v_co, v_br, 'open', 'dine_in') returning id into v_o2;
    insert into public.order_items (order_id, product_id, quantity, unit_price, total_price) values (v_o2, v_pw, 2, 10, 20);
    if exists (select 1 from public.order_station_status where order_id = v_o2)
       or (select kitchen_status from public.orders where id = v_o2) <> 'ready' then
      raise exception 'SELFTEST water-only order wrong: %', (select kitchen_status from public.orders where id = v_o2);
    end if;

    v_res := public.menu_admin_secure(v_tok, 'save_category', jsonb_build_object('name', 'كانز ست', 'station', 'none'));
    if not coalesce((v_res->>'ok')::boolean, false) then raise exception 'SELFTEST menu category none failed: %', v_res; end if;
    if public.motionpos_version_public() <> '047' then raise exception 'SELFTEST version'; end if;
    raise notice 'MOTIONPOS-047-SELFTEST-OK';
    raise exception using errcode = 'P0099', message = 'selftest_rollback';
  exception when sqlstate 'P0099' then
    null;
  end;
end;
$selftest$;

notify pgrst, 'reload schema';

commit;

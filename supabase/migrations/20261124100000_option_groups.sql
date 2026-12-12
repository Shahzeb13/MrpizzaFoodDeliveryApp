-- Flexible option groups for menu items.
--
-- Backward compatible by design:
--   * menu_items.price and menu_items.sizes are NOT changed or dropped;
--   * old size/crust columns and the floor trigger keep working;
--   * order_items.selected_options is nullable, so old rows stay valid;
--   * an empty selected_options skips the new validator entirely.
--
-- The admin check reused here is public.is_staff(), the same helper the rider
-- and store-settings policies use.

-- ── Tables ──────────────────────────────────────────────────────────────────

create table if not exists public.option_groups (
  id uuid primary key default gen_random_uuid(),
  menu_item_id uuid not null references public.menu_items(id) on delete cascade,
  name text not null,
  is_required boolean not null default false,
  selection_type text not null default 'single'
    check (selection_type in ('single','multiple')),
  min_select integer not null default 0 check (min_select >= 0),
  max_select integer check (max_select is null or max_select >= 1),
  sort_order integer not null default 0,
  created_at timestamptz not null default now()
);

create table if not exists public.option_choices (
  id uuid primary key default gen_random_uuid(),
  group_id uuid not null references public.option_groups(id) on delete cascade,
  name text not null,
  price_delta numeric not null default 0,
  is_default boolean not null default false,
  is_available boolean not null default true,
  sort_order integer not null default 0,
  created_at timestamptz not null default now()
);

create index if not exists option_groups_menu_item_idx
  on public.option_groups (menu_item_id, sort_order);
create index if not exists option_choices_group_idx
  on public.option_choices (group_id, sort_order);

-- ── RLS: public read, staff write ───────────────────────────────────────────

alter table public.option_groups enable row level security;
alter table public.option_choices enable row level security;

drop policy if exists "option groups public read" on public.option_groups;
create policy "option groups public read"
  on public.option_groups for select
  to anon, authenticated
  using (true);

drop policy if exists "option groups staff write" on public.option_groups;
create policy "option groups staff write"
  on public.option_groups for all
  to authenticated
  using (public.is_staff())
  with check (public.is_staff());

drop policy if exists "option choices public read" on public.option_choices;
create policy "option choices public read"
  on public.option_choices for select
  to anon, authenticated
  using (true);

drop policy if exists "option choices staff write" on public.option_choices;
create policy "option choices staff write"
  on public.option_choices for all
  to authenticated
  using (public.is_staff())
  with check (public.is_staff());

grant select on public.option_groups, public.option_choices to anon, authenticated;
grant insert, update, delete on public.option_groups, public.option_choices to authenticated;

-- ── Order item snapshot ─────────────────────────────────────────────────────

-- Kept nullable: every existing order has NULL here and renders from the old
-- size/crust/price_at_order fields exactly as before.
alter table public.order_items
  add column if not exists selected_options jsonb;

comment on column public.order_items.selected_options is
  'Frozen customer choices at order time: [{group_id, group_name, choice_id, choice_name, price_delta}]. NULL means a legacy order.';

-- ── Seeding: only pizza items get Size/Crust ────────────────────────────────

-- Identification is deliberately fuzzy on purpose: there is no item-type
-- column, and matching the category name/slug is the only source of truth the
-- current schema has. Burgers and other items are left untouched.
-- Size deltas are derived from menu_items.sizes when present (absolute prices),
-- otherwise from the multiplier the old Flutter client used. menu_items.price
-- itself is never modified, so cards and the existing floor trigger stay put.

do $$
declare
  v_item record;
  v_size record;
  v_group_id uuid;
  v_multiplier numeric;
  v_delta numeric;
begin
  for v_item in
    select mi.id, mi.price, to_jsonb(mi)->'sizes' as sizes
      from public.menu_items mi
      left join public.categories c on c.id = mi.category_id
     where mi.name ilike '%pizza%'
        or c.name ilike '%pizza%'
        or to_jsonb(c)->>'slug' ilike '%pizza%'
  loop
    if not exists (
      select 1 from public.option_groups og
       where og.menu_item_id = v_item.id and og.name = 'Size'
    ) then
      insert into public.option_groups
        (menu_item_id, name, is_required, selection_type, min_select, max_select, sort_order)
      values
        (v_item.id, 'Size', true, 'single', 1, 1, 0)
      returning id into v_group_id;

      for v_size in
        select t.value->>'label' as label,
               (t.value->>'price')::numeric as absolute_price,
               t.ord::integer as position
          from jsonb_array_elements(coalesce(v_item.sizes, '[]'::jsonb))
               with ordinality as t(value, ord)
      loop
        v_delta := coalesce(v_size.absolute_price - v_item.price, 0);
        if v_delta < 0 then v_delta := 0; end if;
        insert into public.option_choices
          (group_id, name, price_delta, is_default, is_available, sort_order)
        values
          (v_group_id,
           coalesce(v_size.label, 'Regular'),
           v_delta,
           coalesce(v_size.label, '') ilike '%medium%',
           true,
           v_size.position - 1);
      end loop;

      -- Items without a sizes JSON array still need their old four sizes.
      if not exists (select 1 from public.option_choices where group_id = v_group_id) then
        insert into public.option_choices
          (group_id, name, price_delta, is_default, is_available, sort_order)
        values
          (v_group_id, 'Small 8"', 0, false, true, 0),
          (v_group_id, 'Medium 10"', round(coalesce(v_item.price, 0) * 0.35, 0), true, true, 1),
          (v_group_id, 'Large 12"', round(coalesce(v_item.price, 0) * 0.70, 0), false, true, 2),
          (v_group_id, 'Family 14"', round(coalesce(v_item.price, 0) * 1.10, 0), false, true, 3);
      end if;
    end if;

    if not exists (
      select 1 from public.option_groups og
       where og.menu_item_id = v_item.id and og.name = 'Crust'
    ) then
      insert into public.option_groups
        (menu_item_id, name, is_required, selection_type, min_select, max_select, sort_order)
      values
        (v_item.id, 'Crust', true, 'single', 1, 1, 1)
      returning id into v_group_id;

      insert into public.option_choices
        (group_id, name, price_delta, is_default, is_available, sort_order)
      values
        (v_group_id, 'Classic Thin Crust', 0, true, true, 0),
        (v_group_id, 'Hand Tossed Italian', 0, false, true, 1),
        (v_group_id, 'Garlic Butter Stuffed', 180, false, true, 2),
        (v_group_id, 'Double Cheese Burst', 250, false, true, 3);
    end if;
  end loop;
end $$;

-- ── Server-side validation ──────────────────────────────────────────────────

-- The app sends a snapshot, but the price always comes back from the database.
-- A stale price_delta in the snapshot is tolerated (an old cart can still be
-- ordered) while an unavailable choice or an invalid group is rejected.
create or replace function public.validate_selected_options(
  p_menu_item_id uuid,
  p_selected_options jsonb
)
returns numeric
language plpgsql
stable
security definer
set search_path = ''
as $body$
declare
  v_base numeric;
  v_available boolean;
  v_pick record;
  v_group public.option_groups%rowtype;
  v_choice public.option_choices%rowtype;
  v_count integer;
  v_total numeric := 0;
begin
  select mi.price, mi.is_available into v_base, v_available
    from public.menu_items mi where mi.id = p_menu_item_id;
  if v_base is null then
    raise exception 'This menu item no longer exists.';
  end if;
  if v_available is not true then
    raise exception 'This menu item is not on sale right now.';
  end if;

  if p_selected_options is null
     or jsonb_typeof(p_selected_options) <> 'array'
     or jsonb_array_length(p_selected_options) = 0 then
    return v_base;
  end if;

  for v_pick in
    select value from jsonb_array_elements(p_selected_options)
  loop
    select * into v_group
      from public.option_groups og
     where og.id = nullif(v_pick.value->>'group_id', '')::uuid
        or (nullif(v_pick.value->>'group_id', '') is null
            and og.menu_item_id = p_menu_item_id
            and lower(og.name) = lower(coalesce(v_pick.value->>'group_name', '')));
    if not found then
      raise exception 'A selected option group is not part of this menu item.';
    end if;
    if v_group.menu_item_id <> p_menu_item_id then
      raise exception 'A selected option belongs to another menu item.';
    end if;

    select * into v_choice
      from public.option_choices oc
     where oc.id = nullif(v_pick.value->>'choice_id', '')::uuid
        or (nullif(v_pick.value->>'choice_id', '') is null
            and oc.group_id = v_group.id
            and lower(oc.name) = lower(coalesce(v_pick.value->>'choice_name', '')));
    if not found or v_choice.group_id <> v_group.id then
      raise exception 'A selected choice is not part of its option group.';
    end if;
    if v_choice.is_available is not true then
      raise exception 'A selected choice is no longer available: %', v_choice.name;
    end if;

    if (select count(*)
          from jsonb_array_elements(p_selected_options) elem
         where coalesce(nullif(elem->>'choice_id', '')::uuid,
                        (select oc2.id from public.option_choices oc2
                          where oc2.group_id = v_group.id
                            and lower(oc2.name) = lower(coalesce(elem->>'choice_name', ''))
                          limit 1)) = v_choice.id) > 1 then
      raise exception 'A choice can only be selected once in "%".', v_group.name;
    end if;

    v_total := v_total + coalesce(v_choice.price_delta, 0);
  end loop;

  -- Required / min / max are checked per group, independent of duplicates.
  for v_group in
    select * from public.option_groups og where og.menu_item_id = p_menu_item_id
  loop
    select count(distinct coalesce(
             nullif(elem->>'choice_id', '')::uuid,
             (select oc.id from public.option_choices oc
               where oc.group_id = v_group.id
                 and lower(oc.name) = lower(coalesce(elem->>'choice_name', ''))
               limit 1)
           ))
      into v_count
      from jsonb_array_elements(p_selected_options) elem
     where coalesce(nullif(elem->>'group_id', '')::uuid,
                    (select og2.id from public.option_groups og2
                      where og2.menu_item_id = p_menu_item_id
                        and lower(og2.name) = lower(coalesce(elem->>'group_name', ''))
                      limit 1)) = v_group.id;

    if v_group.is_required and v_count < greatest(1, v_group.min_select) then
      raise exception 'Please choose an option from "%".', v_group.name;
    end if;
    if v_count < v_group.min_select then
      raise exception 'Please choose at least % from "%".', v_group.min_select, v_group.name;
    end if;
    if v_group.max_select is not null and v_count > v_group.max_select then
      raise exception 'Too many choices selected in "%".', v_group.name;
    end if;
    if v_group.selection_type = 'single' and v_count > 1 then
      raise exception 'Only one choice is allowed in "%".', v_group.name;
    end if;
  end loop;

  return v_base + v_total;
end;
$body$;

revoke execute on function public.validate_selected_options(uuid, jsonb) from anon;
revoke execute on function public.validate_selected_options(uuid, jsonb) from authenticated;
grant execute on function public.validate_selected_options(uuid, jsonb) to service_role;

-- BEFORE INSERT/UPDATE so the recomputed unit price is written to the row.
-- SELECT-only function means the trigger also works for the service role.
create or replace function public.apply_order_item_options()
returns trigger
language plpgsql
security definer
set search_path = ''
as $body$
begin
  if NEW.selected_options is null
     or jsonb_typeof(NEW.selected_options) <> 'array'
     or jsonb_array_length(NEW.selected_options) = 0 then
    return NEW; -- legacy order line, existing floor trigger still applies
  end if;
  NEW.price_at_order := public.validate_selected_options(
    NEW.menu_item_id, NEW.selected_options
  );
  return NEW;
end;
$body$;

drop trigger if exists trg_apply_order_item_options on public.order_items;
create trigger trg_apply_order_item_options
  before insert or update of selected_options, price_at_order on public.order_items
  for each row execute function public.apply_order_item_options();

-- ── Atomic order creation (used by the create-order Edge Function) ──────────

-- One transaction: either every line passes validation and is inserted, or no
-- order exists at all. The function only accepts a verified caller id, which
-- the Edge Function obtains from the JWT; clients cannot call it directly.
create or replace function public.create_order_with_options(
  p_customer_id uuid,
  p_order jsonb,
  p_items jsonb
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $body$
declare
  v_order_id uuid;
  v_item jsonb;
  v_unit numeric;
  v_declared_price numeric;
  v_has_options boolean;
  v_subtotal numeric := 0;
  v_tax numeric := coalesce((p_order->>'tax')::numeric, 0);
  v_delivery numeric := coalesce((p_order->>'delivery_charges')::numeric, 0);
  v_declared_subtotal numeric := coalesce((p_order->>'subtotal')::numeric, -1);
  v_declared_total numeric := coalesce((p_order->>'total')::numeric, -1);
begin
  if p_customer_id is null or p_customer_id <> nullif(p_order->>'customer_id','')::uuid then
    raise exception 'The order must belong to the signed-in customer.';
  end if;
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'An order needs at least one item.';
  end if;
  if v_tax < 0 or v_delivery < 0 then
    raise exception 'Order charges cannot be negative.';
  end if;

  for v_item in select value from jsonb_array_elements(p_items)
  loop
    if coalesce((v_item->>'quantity')::integer, 0) < 1 then
      raise exception 'Every order line needs a quantity of at least 1.';
    end if;

    v_has_options := v_item->'selected_options' is not null
                     and jsonb_typeof(v_item->'selected_options') = 'array'
                     and jsonb_array_length(v_item->'selected_options') > 0;
    if v_has_options then
      v_unit := public.validate_selected_options(
        (v_item->>'menu_item_id')::uuid,
        v_item->'selected_options'
      );
    else
      -- Legacy lines: size/crust/toppings are still client-only, so the old
      -- floor trigger remains the authority. Keep the declared price here so
      -- the subtotal matches what the customer was shown.
      v_declared_price := nullif(v_item->>'declared_unit_price', '')::numeric;
      v_unit := public.validate_selected_options(
        (v_item->>'menu_item_id')::uuid,
        '[]'::jsonb
      );
      if v_declared_price is null or v_declared_price < v_unit then
        raise exception 'Order line price is below the menu price. Please refresh your cart and try again.';
      end if;
      v_unit := v_declared_price;
    end if;

    v_subtotal := v_subtotal + v_unit * (v_item->>'quantity')::integer;
  end loop;

  if abs(v_subtotal - v_declared_subtotal) > 0.01 then
    raise exception 'The item prices changed. Please review your cart and try again.';
  end if;
  if abs(v_subtotal + v_tax + v_delivery - v_declared_total) > 0.01 then
    raise exception 'The order total does not match its items.';
  end if;

  insert into public.orders (
    customer_id, branch_id, address_id, order_type, status, payment_method,
    subtotal, tax, delivery_charges, total,
    customer_name, customer_phone, delivery_address,
    delivery_latitude, delivery_longitude
  ) values (
    p_customer_id,
    nullif(p_order->>'branch_id','')::uuid,
    nullif(p_order->>'address_id','')::uuid,
    coalesce(p_order->>'order_type', 'delivery'),
    coalesce(p_order->>'status', 'confirmed'),
    nullif(p_order->>'payment_method',''),
    v_subtotal, v_tax, v_delivery, v_declared_total,
    coalesce(p_order->>'customer_name',''),
    coalesce(p_order->>'customer_phone',''),
    coalesce(p_order->>'delivery_address',''),
    nullif(p_order->>'delivery_latitude','')::double precision,
    nullif(p_order->>'delivery_longitude','')::double precision
  ) returning id into v_order_id;

  for v_item in select value from jsonb_array_elements(p_items)
  loop
    v_has_options := v_item->'selected_options' is not null
                     and jsonb_typeof(v_item->'selected_options') = 'array'
                     and jsonb_array_length(v_item->'selected_options') > 0;
    insert into public.order_items (
      order_id, menu_item_id, quantity, price_at_order, selected_options
    ) values (
      v_order_id,
      (v_item->>'menu_item_id')::uuid,
      (v_item->>'quantity')::integer,
      case
        when v_has_options then public.validate_selected_options(
          (v_item->>'menu_item_id')::uuid, v_item->'selected_options')
        else nullif(v_item->>'declared_unit_price', '')::numeric
      end,
      coalesce(v_item->'selected_options', '[]'::jsonb)
    );
  end loop;

  return v_order_id;
end;
$body$;

revoke execute on function public.create_order_with_options(uuid, jsonb, jsonb) from anon;
revoke execute on function public.create_order_with_options(uuid, jsonb, jsonb) from authenticated;
grant execute on function public.create_order_with_options(uuid, jsonb, jsonb) to service_role;

-- ── No duplicate consecutive status rows ────────────────────────────────────

-- Covers every writer (panel, rider, bulk RPC, pickup RPC). A repeated status
-- is not a status change, so the history row is skipped rather than inserted.
create or replace function public.dedupe_order_status_history()
returns trigger
language plpgsql
security definer
set search_path = ''
as $body$
declare
  v_latest_status text;
begin
  perform pg_advisory_xact_lock(hashtext(NEW.order_id::text));

  -- Only the newest row decides whether this is a change. Comparing against
  -- any older row with the same status would erase a real confirmed -> kitchen
  -- -> confirmed regression from the history.
  select h.status into v_latest_status
    from public.order_status_history h
   where h.order_id = NEW.order_id
   order by h.changed_at desc
   limit 1;

  if v_latest_status = NEW.status then
    return null;
  end if;
  return NEW;
end;
$body$;

drop trigger if exists trg_dedupe_order_status_history on public.order_status_history;
create trigger trg_dedupe_order_status_history
  before insert on public.order_status_history
  for each row execute function public.dedupe_order_status_history();

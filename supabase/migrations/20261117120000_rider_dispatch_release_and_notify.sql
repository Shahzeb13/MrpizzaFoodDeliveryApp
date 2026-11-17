-- ═══════════════════════════════════════════════════════════════════════════
-- Rider dispatch release and notifications.
--
-- Mirrors mr-pizza/backend/schema/rider_dispatch_release_and_notify.sql so both
-- the Flutter app and the admin panel agree on the same database behaviour:
--   * a rider can hold any number of active deliveries — no cap
--   * cancelling an order closes its assignments and frees the rider
--   * cancel/unassign send the rider a friendly FCM message
--   * rider_deliveries() exposes order_status + unassigned_by_admin
--   * assignments already stuck on cancelled orders are repaired once
-- ═══════════════════════════════════════════════════════════════════════════

drop index if exists public.rider_assignments_one_active_per_rider;

alter table public.store_settings
  drop column if exists max_active_rider_orders;

create or replace function public.rider_claim_offer(p_assignment_id uuid)
returns public.rider_assignments
language plpgsql
security definer
set search_path = public
as $$
declare
  v_row public.rider_assignments;
begin
  select * into v_row
    from public.rider_assignments
   where id = p_assignment_id
     and rider_id = (select auth.uid())
   for update;

  if not found then
    raise exception 'Delivery not found, or it is not assigned to you'
      using errcode = 'P0002';
  end if;

  if v_row.status <> 'assigned' then
    raise exception 'This delivery is no longer available'
      using errcode = 'P0002';
  end if;

  update public.rider_assignments
     set status = 'accepted'
   where id = v_row.id
  returning * into v_row;

  return v_row;
end;
$$;

revoke all on function public.rider_claim_offer(uuid) from public, anon;
grant execute on function public.rider_claim_offer(uuid) to authenticated, service_role;


create or replace function public.notify_rider_assignment_ended(
  p_assignment_id uuid,
  p_reason text
)
returns void
language plpgsql
security definer
set search_path = public, extensions, pg_temp
as $$
declare
  v_rider_id    uuid;
  v_order_id    uuid;
  v_picked_up   timestamptz;
  v_bill        text;
  v_branch      text;
  v_title       text;
  v_body        text;
begin
  select ra.rider_id, ra.order_id, ra.picked_up_at,
         coalesce(nullif(o.bill_serial_number, ''), left(o.id::text, 8)),
         coalesce(b.name, 'the branch')
    into v_rider_id, v_order_id, v_picked_up, v_bill, v_branch
    from public.rider_assignments ra
    join public.orders o on o.id = ra.order_id
    left join public.branches b on b.id = o.branch_id
   where ra.id = p_assignment_id;

  if not found or v_rider_id is null then
    return;
  end if;

  if p_reason = 'order_cancelled' then
    v_title := 'Order cancelled';
    if v_picked_up is not null then
      v_body := format(
        'Order %s was cancelled by the shop. Please return the food to %s.',
        v_bill, v_branch);
    else
      v_body := format(
        'Order %s was cancelled by the shop. You do not need to deliver it.',
        v_bill);
    end if;
  else
    v_title := 'Order reassigned';
    v_body := format(
      'Order %s was given to another rider. You can take a new delivery.',
      v_bill);
  end if;

  perform net.http_post(
    url := 'https://eytsownrsujphibqpimt.supabase.co/functions/v1/send-push-notification',
    body := jsonb_build_object(
      'user_id', v_rider_id,
      'title', v_title,
      'body', v_body,
      'data', jsonb_build_object(
        'type', 'rider_assignment_update',
        'reason', p_reason,
        'assignment_id', p_assignment_id,
        'order_id', v_order_id
      )
    ),
    headers := '{"Content-Type": "application/json"}'::jsonb
  );
end;
$$;

revoke all on function public.notify_rider_assignment_ended(uuid, text) from public, anon, authenticated;
grant execute on function public.notify_rider_assignment_ended(uuid, text) to service_role;


create or replace function public.close_assignments_on_order_cancel()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_assignment_ids uuid[];
  v_rider_ids      uuid[];
  v_assignment_id  uuid;
begin
  if new.status = 'cancelled'
     and coalesce(old.status, '') is distinct from 'cancelled' then

    with closed as (
      update public.rider_assignments
         set status = 'declined',
             unassigned_by_admin = true
       where order_id = new.id
         and status in ('assigned', 'accepted', 'picked_up')
      returning id, rider_id
    )
    select coalesce(array_agg(id), '{}'), coalesce(array_agg(distinct rider_id), '{}')
      into v_assignment_ids, v_rider_ids
      from closed;

    foreach v_assignment_id in array v_assignment_ids loop
      perform public.notify_rider_assignment_ended(v_assignment_id, 'order_cancelled');
    end loop;

    update public.rider_details rd
       set status = case when rd.status = 'offline' then 'offline' else 'available' end
      where rd.profile_id = any(v_rider_ids)
        and rd.status = 'on_delivery'
        and not exists (
              select 1
                from public.rider_assignments ra
               where ra.rider_id = rd.profile_id
                 and ra.status in ('accepted', 'picked_up')
            );
  end if;

  return new;
end;
$$;

drop trigger if exists trg_close_assignments_on_order_cancel on public.orders;
create trigger trg_close_assignments_on_order_cancel
  after update of status on public.orders
  for each row
  execute function public.close_assignments_on_order_cancel();


create or replace function public.notify_rider_on_assignment_revoked()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_order_status text;
begin
  if new.status is distinct from 'declined'
     or not coalesce(new.unassigned_by_admin, false)
     or (old.status is not distinct from 'declined'
         and old.unassigned_by_admin is not distinct from true) then
    return new;
  end if;

  select o.status into v_order_status
    from public.orders o
   where o.id = new.order_id;

  if v_order_status = 'cancelled' then
    return new;
  end if;

  perform public.notify_rider_assignment_ended(new.id, 'order_reassigned');
  return new;
end;
$$;

drop trigger if exists trg_notify_rider_on_assignment_revoked on public.rider_assignments;
create trigger trg_notify_rider_on_assignment_revoked
  after update of status, unassigned_by_admin on public.rider_assignments
  for each row
  execute function public.notify_rider_on_assignment_revoked();


drop function if exists public.rider_deliveries(integer, integer, boolean);

create or replace function public.rider_deliveries(
  p_limit integer default null,
  p_offset integer default 0,
  p_history_only boolean default false
)
returns table (
  assignment_id      uuid,
  assignment_status  text,
  order_id           uuid,
  bill_number        text,
  customer_name      text,
  customer_phone     text,
  delivery_address   text,
  delivery_latitude  numeric,
  delivery_longitude numeric,
  branch_name        text,
  branch_address     text,
  item_summary       text,
  item_count         bigint,
  assigned_at        timestamptz,
  picked_up_at       timestamptz,
  delivered_at       timestamptz,
  failure_reason     text,
  payment_method     text,
  payment_status     text,
  order_status       text,
  unassigned_by_admin boolean
)
language sql
stable
security definer
set search_path = public
as $$
  select
    ra.id,
    ra.status,
    o.id,
    o.bill_serial_number,
    o.customer_name,
    o.customer_phone,
    o.delivery_address,
    o.delivery_latitude,
    o.delivery_longitude,
    b.name,
    b.address,
    coalesce((
      select string_agg(oi.quantity || 'x ' || mi.name, ', ' order by mi.name)
        from public.order_items oi
        join public.menu_items mi on mi.id = oi.menu_item_id
       where oi.order_id = o.id
    ), ''),
    (select count(*) from public.order_items oi where oi.order_id = o.id),
    ra.assigned_at,
    ra.picked_up_at,
    ra.delivered_at,
    ra.failure_reason,
    o.payment_method,
    o.payment_status,
    o.status,
    coalesce(ra.unassigned_by_admin, false)
  from public.rider_assignments ra
  join public.orders o   on o.id = ra.order_id
  join public.branches b on b.id = o.branch_id
  where ra.rider_id = (select auth.uid())
    and (not coalesce(p_history_only, false)
         or ra.status not in ('assigned', 'accepted', 'picked_up'))
  order by ra.assigned_at desc, ra.id desc
  limit p_limit
  offset greatest(coalesce(p_offset, 0), 0);
$$;

revoke execute on function public.rider_deliveries(integer, integer, boolean) from public, anon;
grant execute on function public.rider_deliveries(integer, integer, boolean) to authenticated, service_role;


do $$
declare
  v_assignment_id uuid;
begin
  for v_assignment_id in
    select ra.id
      from public.rider_assignments ra
      join public.orders o on o.id = ra.order_id
     where ra.status in ('assigned', 'accepted', 'picked_up')
       and o.status = 'cancelled'
  loop
    update public.rider_assignments
       set status = 'declined',
           unassigned_by_admin = true
     where id = v_assignment_id
       and status in ('assigned', 'accepted', 'picked_up');

    perform public.notify_rider_assignment_ended(v_assignment_id, 'order_cancelled');
  end loop;

  update public.rider_details rd
     set status = case when rd.status = 'offline' then 'offline' else 'available' end
    where rd.status = 'on_delivery'
      and not exists (
            select 1
              from public.rider_assignments ra
             where ra.rider_id = rd.profile_id
               and ra.status in ('accepted', 'picked_up')
          );
end $$;

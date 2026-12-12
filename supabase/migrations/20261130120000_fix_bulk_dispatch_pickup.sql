-- Fix: a rider cannot pick up an order that was dispatched with Bulk Assign.
--
-- Root cause
-- ----------
-- `bulk_assign_rider` (backend/schema/bulk_rider_assignment.sql, applied
-- 20261126122237) mirrored the SINGLE assigner but wrote the wrong status:
-- it set `orders.status = 'out_for_delivery'` the moment the dispatcher handed
-- the job to a rider, before the rider had collected the food.
--
-- The rider's own "I've Picked Up" calls `rider_mark_picked_up`, which only
-- accepts `confirmed`, `in_kitchen` or `ready_for_pickup`. So the very next tap
-- after Accept hit:
--
--     raise exception 'This order is no longer being delivered'
--
-- Every bulk-assigned delivery was therefore stuck at assignment: the rider was
-- on the way to the branch, the customer was already told "On The Way", and the
-- app refused to advance.
--
-- What this migration changes
-- ---------------------------
-- 1. `bulk_assign_rider` now mirrors the single assigner exactly: the order is
--    moved to `ready_for_pickup`, NOT `out_for_delivery`. Only the rider's own
--    `rider_mark_picked_up` may put an order on the road.
-- 2. `rider_mark_picked_up` also accepts `out_for_delivery`, so any order that
--    is ALREADY stuck in the bad state can still be picked up and completed
--    (defensive recovery, and it makes the transition idempotent).
-- 3. Orders currently stuck by the old behaviour are repaired back to
--    `ready_for_pickup` so the board and the customer tracking agree again.
--    Customer pushes are suppressed for this one-time repair.
-- 4. `rider_active_order_counts` now counts live assignments instead of
--    `out_for_delivery` orders, so the rider picker still shows real load now
--    that an assigned-but-not-picked-up order is `ready_for_pickup`.


-- ── 1. Bulk dispatch must not put the food on the road ──────────────────────
create or replace function public.bulk_assign_rider(
  p_order_ids uuid[],
  p_rider_id uuid,
  p_actor uuid,
  p_branch_id uuid default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_ids uuid[];
  v_admin public.admin_users%rowtype;
  v_rider public.rider_details%rowtype;
  v_profile public.profiles%rowtype;
  v_updated integer := 0;
  v_requested integer := coalesce(array_length(p_order_ids, 1), 0);
begin
  if not (
    public.is_staff()
    or coalesce(auth.role(), '') = 'service_role'
  ) then
    return jsonb_build_object('ok', false, 'updated', 0, 'requested', v_requested, 'error', 'Not authorized.');
  end if;

  if p_actor is null then
    return jsonb_build_object('ok', false, 'updated', 0, 'requested', v_requested, 'error', 'No admin session.');
  end if;

  select * into v_admin from public.admin_users where id = p_actor;
  if not found or v_admin.role not in ('owner', 'branch_manager', 'staff') then
    return jsonb_build_object('ok', false, 'updated', 0, 'requested', v_requested, 'error', 'Only staff can dispatch riders.');
  end if;

  if p_branch_id is not null and v_admin.role <> 'owner' then
    if v_admin.branch_id is null or v_admin.branch_id <> p_branch_id then
      return jsonb_build_object('ok', false, 'updated', 0, 'requested', v_requested, 'error', 'That branch is outside your scope.');
    end if;
  end if;

  select * into v_rider from public.rider_details where profile_id = p_rider_id;
  if not found then
    return jsonb_build_object('ok', false, 'updated', 0, 'requested', v_requested, 'error', 'That rider cannot be assigned.');
  end if;

  if p_branch_id is not null and v_rider.branch_id <> p_branch_id then
    return jsonb_build_object('ok', false, 'updated', 0, 'requested', v_requested, 'error', 'That rider belongs to another branch.');
  end if;

  select * into v_profile from public.profiles where id = p_rider_id;

  select coalesce(array_agg(q.id), '{}'::uuid[]) into v_ids
  from (
    select o.id
    from public.orders o
    where o.id = any(coalesce(p_order_ids, '{}'::uuid[]))
      and o.status = 'ready_for_pickup'
      and o.order_type = 'delivery'
      and (p_branch_id is null or o.branch_id = p_branch_id)
      and not exists (
        select 1
        from public.rider_assignments ra
        where ra.order_id = o.id
          and ra.status in ('assigned', 'accepted', 'picked_up')
      )
    order by o.id
    for update
  ) q;

  if coalesce(array_length(v_ids, 1), 0) = 0 then
    return jsonb_build_object('ok', true, 'updated', 0, 'requested', v_requested, 'error', null);
  end if;

  update public.orders
  set
    rider_id = p_rider_id,
    rider_name = nullif(trim(coalesce(v_profile.full_name, '')), ''),
    rider_phone = nullif(trim(coalesce(v_profile.phone, '')), ''),
    -- Deliberately ready_for_pickup, never out_for_delivery: the rider has not
    -- collected the food yet, and only rider_mark_picked_up may say they have.
    status = 'ready_for_pickup'
  where id = any(v_ids)
    and status = 'ready_for_pickup';

  get diagnostics v_updated = row_count;

  insert into public.rider_assignments (order_id, rider_id, status)
  select unnest(v_ids), p_rider_id, 'assigned';

  insert into public.order_status_history (order_id, status, changed_by)
  select unnest(v_ids), 'ready_for_pickup', p_actor;

  return jsonb_build_object(
    'ok', true,
    'updated', v_updated,
    'requested', v_requested,
    'error', null
  );
end;
$$;

revoke all on function public.bulk_assign_rider(uuid[], uuid, uuid, uuid) from public, anon, authenticated;
grant execute on function public.bulk_assign_rider(uuid[], uuid, uuid, uuid) to service_role;


-- ── 2. Pickup tolerates an order already marked out_for_delivery ────────────
create or replace function public.rider_mark_picked_up(p_assignment_id uuid)
returns public.rider_assignments
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_row public.rider_assignments;
  v_order_status text;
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

  if v_row.status <> 'accepted' then
    raise exception 'Accept this delivery before marking it picked up'
      using errcode = 'P0002';
  end if;

  select o.status into v_order_status
    from public.orders o
   where o.id = v_row.order_id
     for update;

  -- `out_for_delivery` is included on purpose. It recovers orders that the old
  -- bulk assigner pushed onto the road before the rider collected them; without
  -- it those orders can never advance. A healthy order arrives here as
  -- ready_for_pickup.
  if v_order_status is distinct from 'confirmed'
     and v_order_status is distinct from 'in_kitchen'
     and v_order_status is distinct from 'ready_for_pickup'
     and v_order_status is distinct from 'out_for_delivery' then
    raise exception 'This order is no longer being delivered'
      using errcode = 'P0002';
  end if;

  update public.rider_assignments
     set status      = 'picked_up',
         picked_up_at = now()
   where id = v_row.id
  returning * into v_row;

  update public.orders
     set status = 'out_for_delivery'
   where id = v_row.order_id;

  insert into public.order_status_history (order_id, status, changed_by)
  values (v_row.order_id, 'out_for_delivery', (select auth.uid()));

  return v_row;
end;
$$;

revoke execute on function public.rider_mark_picked_up(uuid) from public, anon;
grant execute on function public.rider_mark_picked_up(uuid) to authenticated, service_role;


-- ── 3. Repair the orders the old bulk assigner already broke ───────────────
-- A delivery whose assignment is still assigned/accepted can never have been
-- collected, so an `out_for_delivery` status on it is the old bug, not the
-- truth. Reverting it restores the correct "ready at counter, rider on the way"
-- state. Customer pushes are muted for this one-time backfill so nobody gets a
-- confusing status notification for a repair.
alter table public.orders disable trigger trg_notify_customer_order_status;

update public.orders o
   set status = 'ready_for_pickup'
  from public.rider_assignments ra
 where ra.order_id = o.id
   and ra.status in ('assigned', 'accepted')
   and o.order_type = 'delivery'
   and o.status = 'out_for_delivery'
   -- Never touch an order another assignment has genuinely picked up.
   and not exists (
     select 1
       from public.rider_assignments ra2
      where ra2.order_id = o.id
        and ra2.status = 'picked_up'
   );

alter table public.orders enable trigger trg_notify_customer_order_status;


-- ── 4. Active load = live assignments, not "orders already on the road" ────
create or replace view public.rider_active_order_counts
with (security_barrier = true)
as
select
  ra.rider_id,
  count(*)::integer as active_order_count
from public.rider_assignments ra
where ra.status in ('assigned', 'accepted', 'picked_up')
group by ra.rider_id;

revoke all on public.rider_active_order_counts from public, anon, authenticated;
grant select on public.rider_active_order_counts to service_role;

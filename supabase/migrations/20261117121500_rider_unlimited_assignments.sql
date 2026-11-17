-- Riders may hold any number of active deliveries; dispatch has no cap.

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

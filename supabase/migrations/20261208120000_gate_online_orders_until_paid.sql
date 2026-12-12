-- ═══════════════════════════════════════════════════════════════════════════
-- Gate online orders: do not alert the branch panel until payment is confirmed.
--
-- Why:
--
-- An online (PayFast) order has to be INSERTED before the customer is sent to
-- the hosted checkout page — `payfast-token` reads `orders.total` off that row
-- so the amount is computed server-side and never trusted from the phone. So a
-- perfectly real-looking order row exists for several minutes while nobody has
-- paid. The order only becomes "real" when `payfast-ipn` receives PayFast's IPN
-- and `apply_payment_result` flips `orders.payment_status` to 'paid'.
--
-- The admin panel already hides a pending online order from its order board
-- (it filters on payment_method / payment_status in the app). This migration
-- closes the OTHER door: the panel's alerts inbox and bell. `order_alerts_on_insert`
-- used to write a 'new_order' alert for EVERY row that landed, including an
-- abandoned checkout, so the inbox filled with orders that were never paid.
--
-- The fix:
--   * `order_alerts_on_insert` now skips an online order that is not paid yet.
--     Cash orders (payment_method='cod') and legacy rows (payment_method NULL)
--     still alert immediately — their money is owed on handover, and waiting
--     for a 'paid' that arrives via `mark_cash_collected` would keep them out
--     of the inbox until the rider finished.
--   * `order_alerts_on_paid` writes the deferred 'new_order' alert the moment
--     an online order's payment_status becomes 'paid'. That is the green signal.
--
-- Nothing about the payments ledger, the IPN, or the order board changes here.
-- ═══════════════════════════════════════════════════════════════════════════

-- ── 0. Make UPDATE events carry the old row ─────────────────────────────────
--
-- The panel decides "was this a genuine pending->paid transition?" by comparing
-- the old and new `payment_status` in the realtime UPDATE payload. By default
-- logical replication sends only the primary key as the old tuple, so that
-- comparison is blind and an already-paid online order would be re-announced on
-- every later status change (in_kitchen, ready, delivered, ...). FULL sends the
-- whole previous row, so the panel can tell a real transition from a later edit.
--
-- This only widens what the ALREADY-subscribed admin clients receive (they can
-- read these rows anyway) and is the same statement documented in
-- backend/schema/rider_failed_delivery_alerts.sql — which was a manual "run
-- once" file and was never actually applied here, so we set it for real now.
-- Idempotent: safe to re-run.
alter table public.orders replica identity full;

-- ── 1. Do not alert on an unpaid online order ───────────────────────────────
create or replace function public.order_alerts_on_insert()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  -- Online order, money not in yet: the branch must not be told about it.
  -- `order_alerts_on_paid` files the alert when the IPN confirms the payment.
  if new.payment_method = 'online' and new.payment_status <> 'paid' then
    return new;
  end if;

  insert into public.order_alerts (order_id, kind, title, body, token)
  values (
    new.id,
    'new_order',
    'New order received',
    coalesce(new.customer_name, 'Customer')
      || ' - PKR ' || coalesce(new.total, 0)::text,
    coalesce(new.bill_serial_number, left(new.id::text, 8))
  );
  return new;
end;
$$;

-- The trigger itself is unchanged; CREATE OR REPLACE above swapped the body.
-- Re-created here only so a project that somehow lacks it gets it.
drop trigger if exists trg_order_alerts_on_insert on public.orders;
create trigger trg_order_alerts_on_insert
  after insert on public.orders
  for each row
  execute function public.order_alerts_on_insert();

-- ── 2. File the alert once payment is confirmed ─────────────────────────────
create or replace function public.order_alerts_on_paid()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  -- Only the pending->paid transition on an online order, and only if no
  -- 'new_order' alert exists yet (so a re-run or a duplicate IPN cannot
  -- produce two inbox rows for the same order).
  if new.payment_status = 'paid'
     and old.payment_status is distinct from 'paid'
     and new.payment_method = 'online'
     and not exists (
       select 1 from public.order_alerts a
        where a.order_id = new.id and a.kind = 'new_order'
     )
  then
    insert into public.order_alerts (order_id, kind, title, body, token)
    values (
      new.id,
      'new_order',
      'New order received',
      coalesce(new.customer_name, 'Customer')
        || ' - PKR ' || coalesce(new.total, 0)::text,
      coalesce(new.bill_serial_number, left(new.id::text, 8))
    );
  end if;
  return new;
end;
$$;

drop trigger if exists trg_order_alerts_on_paid on public.orders;
create trigger trg_order_alerts_on_paid
  after update of payment_status on public.orders
  for each row
  execute function public.order_alerts_on_paid();

-- ── 3. Clean up alerts already filed for still-unpaid online orders ──────────
--
-- These are the rows the old trigger wrote for checkouts nobody completed.
-- A paid online order already has its alert, so it is left alone. An abandoned
-- order that is later discarded has its alerts cascade-deleted with the order,
-- but this removes the noise that is already sitting in the inbox today.
delete from public.order_alerts a
 using public.orders o
 where a.order_id = o.id
   and a.kind = 'new_order'
   and o.payment_method = 'online'
   and o.payment_status <> 'paid';

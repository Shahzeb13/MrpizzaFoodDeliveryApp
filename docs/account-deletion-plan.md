# MrPizza Account Deletion Plan (Apple 5.1.1(v))

Status: PHASE 1 analysis complete. NO code/DB changes made. Awaiting approval.

## Context (verified)
- App: Flutter + Supabase (`G:\ElectronApps\mrpizza`, project `foodApp` / `eytsownrsujphibqpimt`).
- Auth: email/password only (`signInWithPassword`/`signUp`); no Google/Apple/OAuth/OTP.
- Roles: `profiles.role` customer/rider; `admin_users` owner/staff; `rider_details` for riders.
- Existing fake deletion screen: `lib/features/profile/screens/account_deletion_screen.dart` routed at `/delete-account` (snackbar + logout only, no real deletion).
- Storage: only `menu-images` (public). No user-owned files/paths.
- Edge Functions: `create-order`, `payfast-token`, `payfast-ipn`, `send/broadcast-push-notification`, `create-rider-account`. No `delete-account`.

## Data handling plan
| Table / bucket | Action | Reason |
|---|---|---|
| `public.profiles` (name/phone/role/fcm_token) | DELETE (via auth user delete; FK CASCADE) | Personal account data. |
| `public.addresses` | DELETE | Personal PII/address; FK CASCADE. |
| `public.user_fcm_tokens` (+ `profiles.fcm_token`) | DELETE | Device/push token; personal. |
| `public.favorites` | DELETE | Personal preference. |
| `public.loyalty_ledger` | DELETE user rows | Personal reward data; NOT NULL/NO ACTION FK (won't cascade). |
| `public.voucher_redemptions` | DELETE user rows | Personal redemption history; NOT NULL/NO ACTION FK. |
| `public.orders` | KEEP + ANONYMIZE | Tax/accounting record. Keep amount/items/date/order number/payment ref/branch/status. NULL `customer_id`, clear `customer_name/phone/delivery_address/latitude/longitude`, set `address_id=NULL`. |
| `public.order_items` | KEEP | Order line/tax record; no PII. |
| `public.payments` | KEEP | Payment attempt/ref record; no PII columns. |
| `public.transactions` | KEEP | Payment/gateway record; no PII columns. |
| `public.order_status_history` | KEEP; `changed_by` NULL for deleted user | Operational history; remove actor PII ref. |
| `public.order_alerts` | KEEP | No user ref. |
| `public.rider_details` / rider / admin / owner | BLOCK self-delete (v1) | Rider has ops/assignment ties; admin privileged. Customer-only self-delete. |
| `public.rider_assignments` | KEEP | Operational record. |
| `storage.menu-images` | NO-OP | Public menu assets only. |

## Phase 2 implementation (after approval)

### 1) New migration only (do not run destructive SQL live)
`supabase/migrations/20261211120000_account_deletion_anonymize_orders.sql`
- `ALTER TABLE public.orders ALTER COLUMN customer_id DROP NOT NULL;`
- Replace `orders_customer_id_fkey` (NO ACTION) with FK to `profiles(id) ON DELETE SET NULL`.
- Replace `orders_address_id_fkey` with FK to `addresses(id) ON DELETE SET NULL`.
- No soft delete. No purge job. (Future purge note: scheduled job over anonymized orders > 6 years.)

### 2) New Edge Function `supabase/functions/delete-account/index.ts`
- `verify_jwt: true`, POST only, CORS.
- Service-role admin client server-side only (`SUPABASE_SERVICE_ROLE_KEY` never in Flutter).
- Verify bearer token via `admin.auth.getUser(token)`; user id from token ONLY (ignore body).
- Allow only customer role; block admin/owner/staff/rider.
- Block if active order exists for customer where status NOT IN (`delivered`,`cancelled`) (confirm). Return clear 409.
- Order: no-op storage check (menu-images only) -> delete/anonymize user rows (`user_fcm_tokens`,`favorites`,`addresses`,`voucher_redemptions`,`loyalty_ledger` as needed) -> anonymize orders (NULL customer_id/address_id + clear PII snapshot fields) -> NULL `order_status_history.changed_by` / `loyalty_ledger.created_by` for user -> `admin.auth.admin.deleteUser(userId)`.
- Return `{ok:true}`.

### 3) Flutter (minimal/surgical)
- Replace fake `lib/features/profile/screens/account_deletion_screen.dart` with real flow: explicit warning ("order/payment records kept without personal details for tax reasons"), extra confirm, loading/error states, call `supabase.functions.invoke('delete-account')`, then sign out and show "Your account was deleted".
- Add Delete Account entry in `lib/widgets/app_drawer.dart` (signed-in customer).
- Reuse existing sign-out/token-unregister behavior where appropriate; keep local sign-out after success.
- Keep `/delete-account` route (`lib/core/routing/router.dart`, `lib/core/routing/route_guard.dart`) signed-in.

### 4) Will NOT touch
- Payfast/payment logic, existing migrations, rider tracking, unrelated UI/theme, admin dashboard (will flag if NULL `customer_id` breaks a query).
- No service role key in Flutter. No destructive live SQL.

## Risks / confirmations needed before Phase 2
1. Customer-only self-delete (block rider/admin/owner)? Recommended.
2. Active order = status not in (`delivered`,`cancelled`) blocks deletion?
3. Delete `loyalty_ledger` and `voucher_redemptions` rows (personal data) instead of anonymizing?
4. NULL `order_status_history.changed_by` / `loyalty_ledger.created_by` for deleted user (no FK currently)?
5. `orders.customer_id` becomes nullable; admin/dashboard queries assuming non-null will be checked and flagged before touching.

## Test plan (after implementation)
- Customer with no active orders: delete succeeds, auth user removed, can no longer log in, personal rows gone, orders remain but PII nulled.
- Customer with active order: deletion blocked with clear message.
- Rider/admin: blocked.
- Invalid/missing JWT: rejected.
- Sign out + "Your account was deleted" shown.

## App Store review note (draft)
- "Delete Account is available in-app: open Drawer/Profile > Delete Account > confirm. The account and personal data are deleted; order/payment records required for tax/accounting are retained without personal details."

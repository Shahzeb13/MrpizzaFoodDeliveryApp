-- Fix cross-account push notification leaks.
--
-- Symptom
-- -------
-- Log in on phone A, log out, log in with the same account on phone B: phone A
-- keeps receiving that account's notifications.
--
-- Root cause
-- ----------
-- `user_fcm_tokens` is keyed by (user_id, token), so the same physical device
-- can hold a token row for every account ever signed into on it. Two failures
-- keep those rows alive:
--
--   1. The app's logout only clears the row from the Supabase auth stream's
--      `signedOut` event. That event fires AFTER the session is cleared, so the
--      DELETE runs as `anon` and the RLS policy (`user_id = auth.uid()`) refuses
--      it — silently. The row survives and the logged-out phone keeps getting
--      pushes.
--   2. Nothing claims a token when a new account logs in on the same device, so
--      the token ends up pointing at several accounts at once.
--
-- Live data showed 18 rows across only 5 device tokens; one token was attached
-- to 7 different accounts.
--
-- What this migration does
-- ------------------------
-- 1. Collapse existing duplicate rows to the newest row per device token
--    (last-login-wins), so one device can only receive for one account.
-- 2. Enforce that with a UNIQUE index on `token`.
-- 3. `register_fcm_token()` claims the caller's token atomically: it moves the
--    token to the signed-in user and removes it from anyone else.
-- 4. `unregister_fcm_token()` lets a still-signed-in device remove its token.
--    The Flutter app calls this BEFORE signOut, while RLS still allows it.


-- ── 1. Keep only the newest row per device token ────────────────────────────
with ranked as (
  select id,
         row_number() over (
           partition by token
           order by updated_at desc, created_at desc, id desc
         ) as rn
  from public.user_fcm_tokens
)
delete from public.user_fcm_tokens t
using ranked r
where t.id = r.id
  and r.rn > 1;


-- ── 2. One device token belongs to exactly one account ──────────────────────
create unique index if not exists user_fcm_tokens_token_key
  on public.user_fcm_tokens (token);


-- ── 3. Register = claim this device token for the caller ────────────────────
create or replace function public.register_fcm_token(
  p_token    text,
  p_platform text default null
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid   uuid := auth.uid();
  v_token text := nullif(trim(p_token), '');
begin
  if v_uid is null then
    raise exception 'Not signed in' using errcode = '42501';
  end if;

  if v_token is null then
    return;
  end if;

  -- The upsert below moves the token to this user. The explicit delete is kept
  -- so an older deployment without the unique index still cannot leave the
  -- token attached to a previous account.
  delete from public.user_fcm_tokens
   where token = v_token
     and user_id <> v_uid;

  insert into public.user_fcm_tokens (user_id, token, platform, updated_at)
  values (v_uid, v_token, p_platform, now())
  on conflict (token) do update
    set user_id    = excluded.user_id,
        platform   = excluded.platform,
        updated_at = now();
end;
$$;

revoke all on function public.register_fcm_token(text, text) from public, anon;
grant execute on function public.register_fcm_token(text, text) to authenticated, service_role;


-- ── 4. Unregister = remove this device token for the caller ─────────────────
create or replace function public.unregister_fcm_token(p_token text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid   uuid := auth.uid();
  v_token text := nullif(trim(p_token), '');
begin
  if v_uid is null or v_token is null then
    return;
  end if;

  delete from public.user_fcm_tokens
   where user_id = v_uid
     and token = v_token;
end;
$$;

revoke all on function public.unregister_fcm_token(text) from public, anon;
grant execute on function public.unregister_fcm_token(text) to authenticated, service_role;

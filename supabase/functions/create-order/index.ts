// Order creation with server-side option validation.
//
// Deploy with:
//   supabase functions deploy create-order
//
// This function verifies the caller's JWT, then asks the database to reprice
// every option-backed line from option_groups/option_choices and insert the
// order + items in one transaction. Legacy lines without options keep their
// declared price (size/crust/toppings are still app-only there) and are checked
// against the existing menu-price floor trigger.

import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "jsr:@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers":
    "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }
  if (req.method !== "POST") {
    return json({ ok: false, error: "Method not allowed" }, 405);
  }

  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!supabaseUrl || !serviceKey) {
    return json({ ok: false, error: "Server is not configured" }, 500);
  }

  const authorization = req.headers.get("Authorization") ?? "";
  const token = authorization.replace(/^Bearer\s+/i, "").trim();
  if (!token) return json({ ok: false, error: "Please sign in again" }, 401);

  const admin = createClient(supabaseUrl, serviceKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const { data: userData, error: userError } = await admin.auth.getUser(token);
  if (userError || !userData.user) {
    return json({ ok: false, error: "Please sign in again" }, 401);
  }

  let payload: { order?: Record<string, unknown>; items?: unknown[] };
  try {
    payload = await req.json();
  } catch {
    return json({ ok: false, error: "Invalid request body" }, 400);
  }
  if (!payload.order || !Array.isArray(payload.items) || payload.items.length === 0) {
    return json({ ok: false, error: "Your cart is empty" }, 400);
  }

  const { data: orderId, error } = await admin.rpc("create_order_with_options", {
    p_customer_id: userData.user.id,
    p_order: payload.order,
    p_items: payload.items,
  });

  if (error) {
    return json({ ok: false, error: friendlyError(error.message) }, 400);
  }
  return json({ ok: true, order_id: orderId }, 200);
});

function friendlyError(message: string): string {
  if (/option group|selected choice|no longer available|quantity|menu item|total|prices changed/i.test(message)) {
    return message;
  }
  return "We could not place your order. Please review your cart and try again.";
}

function json(body: Record<string, unknown>, status: number): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}

// Flint Racing & STEM: turns a live-race gift (race_gifts row) into a Square checkout page
// with the donor's amount already filled in. Square's checkout shows Apple Pay on iPhone Safari
// and Google Pay on Android/Chrome automatically, plus card and Cash App Pay.
//
// How it is protected:
//  - The website only sends a gift id. The amount comes from the database, never from the browser.
//  - Only a gift that is under 30 minutes old and still unpaid ("new") gets a checkout; one per gift
//    (Square's idempotency key is the gift id, and the link is saved and reused).
//  - The Square access token lives in this function's secrets (SQUARE_ACCESS_TOKEN), never in the website.
//  - Without that secret the function answers { url: null } and the website falls back to the
//    saved Square donation link, where the donor types the amount.
import "jsr:@supabase/functions-js/edge-runtime.d.ts";

const SUPABASE_URL = Deno.env.get("SUPABASE_URL") ?? "";
const SERVICE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
const SQ_TOKEN = (Deno.env.get("SQUARE_ACCESS_TOKEN") ?? "").trim();
const SQ_LOCATION = (Deno.env.get("SQUARE_LOCATION_ID") ?? "").trim();
const SQ_BASE = Deno.env.get("SQUARE_SANDBOX") === "1"
  ? "https://connect.squareupsandbox.com" : "https://connect.squareup.com";
const RETURN_URL = Deno.env.get("RACE_RETURN_URL") ?? "https://flintracing.org/#race-watch";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { ...CORS, "Content-Type": "application/json" } });

async function rest(path: string, init: RequestInit = {}) {
  const r = await fetch(`${SUPABASE_URL}/rest/v1/${path}`, {
    ...init,
    headers: { "Content-Type": "application/json", apikey: SERVICE_KEY, Authorization: `Bearer ${SERVICE_KEY}`, ...(init.headers ?? {}) },
  });
  if (!r.ok) throw new Error(`db ${r.status}: ${(await r.text()).slice(0, 200)}`);
  const t = await r.text();
  return t ? JSON.parse(t) : null;
}

async function square(path: string, body?: unknown) {
  const r = await fetch(`${SQ_BASE}/v2/${path}`, {
    method: body ? "POST" : "GET",
    headers: { Authorization: `Bearer ${SQ_TOKEN}`, "Square-Version": "2025-01-23", "Content-Type": "application/json" },
    body: body ? JSON.stringify(body) : undefined,
  });
  const d = await r.json().catch(() => ({}));
  if (!r.ok) throw new Error(`square ${r.status}: ${JSON.stringify(d.errors ?? d).slice(0, 300)}`);
  return d;
}

let cachedLocation = SQ_LOCATION;
async function locationId() {
  if (cachedLocation) return cachedLocation;
  const d = await square("locations");
  const loc = (d.locations ?? []).find((l: { status?: string }) => l.status === "ACTIVE") ?? (d.locations ?? [])[0];
  if (!loc) throw new Error("no Square location");
  cachedLocation = loc.id;
  return cachedLocation;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ error: "POST only" }, 405);
  let id = "";
  try { id = String((await req.json()).id ?? ""); } catch { /* bad body */ }
  if (!/^[0-9a-f-]{36}$/i.test(id)) return json({ error: "Missing gift." }, 400);
  if (!SQ_TOKEN) return json({ url: null, reason: "square-not-connected" });

  try {
    const rows = await rest(`race_gifts?id=eq.${id}&select=id,created_at,name,email,amount,message,status,checkout_url`);
    const g = rows?.[0];
    if (!g) return json({ error: "We couldn’t find that gift. Please try again." }, 404);
    if (g.checkout_url) return json({ url: g.checkout_url });
    if (g.status !== "new" || Date.now() - Date.parse(g.created_at) > 30 * 60 * 1000) return json({ error: "That gift has expired. Please start again." }, 410);
    const cents = Math.round(Number(g.amount) * 100);
    if (!(cents >= 100)) return json({ error: "Donations start at $1." }, 400);

    const body: Record<string, unknown> = {
      idempotency_key: g.id,
      description: g.message ? "Live race shout-out donation" : "Live race donation",
      quick_pay: {
        name: g.message ? "Race day shout-out · Flint Racing & STEM" : "Race day donation · Flint Racing & STEM",
        price_money: { amount: cents, currency: "USD" },
        location_id: await locationId(),
      },
      checkout_options: {
        redirect_url: RETURN_URL,
        ask_for_shipping_address: false,
        accepted_payment_methods: { apple_pay: true, google_pay: true, cash_app_pay: true },
      },
      payment_note: `Live race gift ${g.id}${g.name ? " · " + String(g.name).slice(0, 60) : ""}`,
    };
    if (g.email) body.pre_populated_data = { buyer_email: g.email };
    const d = await square("online-checkout/payment-links", body);
    const url = d.payment_link?.long_url || d.payment_link?.url;
    if (!url) throw new Error("square returned no link");
    await rest(`race_gifts?id=eq.${g.id}`, {
      method: "PATCH", headers: { Prefer: "return=minimal" },
      body: JSON.stringify({ checkout_url: url, square_order_id: d.payment_link?.order_id ?? null }),
    });
    return json({ url });
  } catch (e) {
    console.error(e);
    return json({ url: null, reason: "square-error" });
  }
});

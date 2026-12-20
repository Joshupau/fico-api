// API for the iPhone Home Screen widget (Scriptable) and the MCP write tools. One owner, one secret token.
//
// POST { "action": "summary" }                                  safe to spend and next bills
// POST { "action": "options" }                                  wallets and categories to pick from
// POST { "action": "add_expense", opId, amount, walletId, categoryId?, description? }
// POST { "action": "add_entry", opId, type, amount, walletId, toWalletId?, categoryId?, description?, date?, serviceFee? }
// POST { "action": "undo_entry", id }                           only entries made through this API, 7 days
// POST { "action": "pay_bill", billId }
//
// Header: Authorization: Bearer <WIDGET_TOKEN>
// Secrets: WIDGET_TOKEN (32+ characters), WIDGET_OWNER_ID (your Fico user id),
//          WIDGET_MAX_EXPENSE (optional, largest single expense, default 20000),
//          WIDGET_MAX_OTHER (optional, largest single income or transfer, default 200000).
//
// The token can only do these things. Deploy with verify_jwt = false (see config.toml).
import { supabaseAdmin } from "../_shared/supabase-admin.ts";

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

// No CORS headers on purpose: no web page should call this.
const reply = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json", "Cache-Control": "no-store" },
  });

async function sameSecret(given: string, expected: string): Promise<boolean> {
  const digest = async (s: string) =>
    new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s)));
  const [a, b] = await Promise.all([digest(given), digest(expected)]);
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a[i] ^ b[i];
  return diff === 0;
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return reply({ error: "Method not allowed" }, 405);

  const token = Deno.env.get("WIDGET_TOKEN") ?? "";
  const owner = Deno.env.get("WIDGET_OWNER_ID") ?? "";
  if (token.length < 32 || !UUID.test(owner)) {
    console.error("Set WIDGET_TOKEN (32+ characters) and WIDGET_OWNER_ID (a UUID)");
    return reply({ error: "Widget API is not set up" }, 500);
  }
  const given = (req.headers.get("authorization") ?? "").replace(/^Bearer\s+/i, "");
  if (!(await sameSecret(given, token))) return reply({ error: "Wrong widget token" }, 401);

  const body = await req.json().catch(() => null);
  if (!body || typeof body !== "object") return reply({ error: "Send a JSON body" }, 400);

  let fn: string;
  let args: Record<string, unknown> = { p_owner: owner };
  switch (body.action) {
    case "summary":
      fn = "widget_summary";
      break;
    case "options":
      fn = "widget_options";
      break;
    case "add_expense": {
      const max = Number(Deno.env.get("WIDGET_MAX_EXPENSE") ?? 20000);
      const { opId, amount, walletId, categoryId = null, description = null } = body;
      if (!UUID.test(opId) || !UUID.test(walletId) || (categoryId !== null && !UUID.test(categoryId))) {
        return reply({ error: "Bad id" }, 400);
      }
      if (typeof amount !== "number" || !(amount > 0)) return reply({ error: "Enter an amount above zero" }, 400);
      if (amount > max) return reply({ error: `The widget only logs up to ₱${max}. Use Fico for this one.` }, 400);
      if (description !== null && typeof description !== "string") return reply({ error: "Bad note" }, 400);
      fn = "widget_add_expense";
      args = { ...args, p_op_id: opId, p_amount: amount, p_wallet_id: walletId, p_category_id: categoryId, p_description: description };
      break;
    }
    case "add_entry": {
      const { opId, type, amount, walletId, toWalletId = null, categoryId = null, description = null, date = null, serviceFee = 0 } = body;
      if (!["income", "expense", "transfer"].includes(type)) return reply({ error: "Bad type" }, 400);
      if (!UUID.test(opId) || !UUID.test(walletId)) return reply({ error: "Bad id" }, 400);
      if ([toWalletId, categoryId].some((id) => id !== null && !UUID.test(id))) return reply({ error: "Bad id" }, 400);
      if (typeof amount !== "number" || !(amount > 0)) return reply({ error: "Enter an amount above zero" }, 400);
      if (typeof serviceFee !== "number" || !(serviceFee >= 0)) return reply({ error: "Bad service fee" }, 400);
      const max = type === "expense"
        ? Number(Deno.env.get("WIDGET_MAX_EXPENSE") ?? 20000)
        : Number(Deno.env.get("WIDGET_MAX_OTHER") ?? 200000);
      if (amount + serviceFee > max) return reply({ error: `The limit here is ₱${max} for one ${type}. Use Fico for this one.` }, 400);
      if (description !== null && typeof description !== "string") return reply({ error: "Bad note" }, 400);
      if (date !== null && (!/^\d{4}-\d{2}-\d{2}$/.test(date) || new Date(date + "T00:00:00Z").toJSON()?.slice(0, 10) !== date)) {
        return reply({ error: "Use a real date, YYYY-MM-DD" }, 400);
      }
      fn = "widget_add_entry";
      args = {
        ...args, p_op_id: opId, p_type: type, p_amount: amount, p_wallet_id: walletId, p_to_wallet_id: toWalletId,
        p_category_id: categoryId, p_description: description, p_date: date, p_service_fee: serviceFee,
      };
      break;
    }
    case "undo_entry":
      if (!UUID.test(body.id)) return reply({ error: "Bad id" }, 400);
      fn = "widget_undo_entry";
      args = { ...args, p_id: body.id };
      break;
    case "pay_bill":
      if (!UUID.test(body.billId)) return reply({ error: "Bad id" }, 400);
      fn = "widget_pay_bill";
      args = { ...args, p_bill_id: body.billId };
      break;
    default:
      return reply({ error: "Unknown action" }, 400);
  }

  const { data, error } = await supabaseAdmin().rpc(fn, args);
  if (error) {
    // P0001 and P0002 are Fico's own messages ("Insufficient wallet balance..."), safe to show.
    if (error.code === "P0001" || error.code === "P0002") return reply({ error: error.message }, 400);
    console.error(fn, error.code, error.message);
    return reply({ error: "Something went wrong in Fico" }, 500);
  }
  return reply(data);
});

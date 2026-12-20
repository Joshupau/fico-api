import { z } from "zod";
import type { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";

// Write tools. This server's database login stays read-only: these call Fico's `widget` Edge
// Function (../supabase/functions/widget), which can only add entries, undo its own recent ones
// and mark a bill paid, and only for one owner. Without WIDGET_URL and WIDGET_TOKEN the tools are not registered.

type WriteDeps = {
  url: string;
  token: string;
  safe: <A>(fn: (args: A) => Promise<unknown>) => (args: A) => Promise<any>;
};

type Named = { id: string; name: string };

// Exact name first, then a single partial match. Anything unclear is an error, never a guess.
function findOne<T extends Named>(list: T[], name: string, what: string): T {
  const q = name.trim().toLowerCase();
  const exact = list.filter((x) => x.name.trim().toLowerCase() === q);
  const hits = exact.length ? exact : list.filter((x) => x.name.toLowerCase().includes(q));
  if (q && hits.length === 1) return hits[0];
  const names = (hits.length ? hits : list).map((x) => x.name).join(", ");
  throw new Error(`${hits.length ? `More than one ${what} matches` : `No ${what} matches`} "${name}". Choose from: ${names}`);
}

export function registerWriteTools(server: McpServer, { url, token, safe }: WriteDeps) {
  const call = async (action: string, extra: Record<string, unknown> = {}): Promise<any> => {
    const res = await fetch(url, {
      method: "POST",
      headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
      body: JSON.stringify({ action, ...extra }),
      signal: AbortSignal.timeout(15000),
    });
    const data: any = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(data.error ?? `Fico answered with ${res.status}`);
    return data;
  };

  const opId = z
    .string()
    .uuid()
    .describe("A new random UUID for each entry. If a call fails or times out, retry with the SAME id so it is never recorded twice.");
  const amountArg = z.number().positive().describe("Amount in PHP, at most 2 decimals");
  const dateArg = z
    .string()
    .regex(/^\d{4}-\d{2}-\d{2}$/)
    .optional()
    .describe("Day it happened in Manila time, YYYY-MM-DD, up to a year back. Leave out for today.");
  const walletArg = (what: string) => z.string().min(1).max(100).describe(`${what}, such as GCash`);
  const categoryArg = z.string().min(1).max(100).optional();
  const noteArg = z.string().max(200).optional();
  const hints = { readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false };
  const undoNote = "To take it back, use undo_entry with this transaction_id.";

  server.tool(
    "log_expense",
    "WRITES to Fico: records one expense and takes it out of the wallet's balance in Fico (no real money moves). Use only when the user asks to log an expense, with the amount and wallet they gave. If the wallet is not clear, ask. For money moved between the user's own wallets use log_transfer instead.",
    {
      operation_id: opId,
      amount: amountArg,
      wallet: walletArg("Wallet it was paid from"),
      category: categoryArg.describe("Expense category name"),
      note: noteArg,
      date: dateArg,
    },
    hints,
    safe(async ({ operation_id, amount, wallet, category, note, date }) => {
      const options = await call("options");
      const w = findOne(options.wallets as Named[], wallet, "wallet");
      const c = category ? findOne(options.categories as Named[], category, "category") : null;
      const r = await call("add_entry", {
        opId: operation_id, type: "expense", amount, walletId: w.id, categoryId: c?.id ?? null, description: note ?? null, date: date ?? null,
      });
      return {
        saved: true, already_recorded: r.duplicate, transaction_id: r.id, amount: r.amount, date: r.date,
        wallet: w.name, category: c?.name ?? null, undo: undoNote,
      };
    })
  );

  server.tool(
    "log_income",
    "WRITES to Fico: records money received and adds it to the wallet's balance in Fico (no real money moves). Use only when the user asks to log income. If it is an expected income on the Bills page (see upcoming_bills), tell the user to mark it received in Fico instead, so it is not counted twice.",
    {
      operation_id: opId,
      amount: amountArg,
      wallet: walletArg("Wallet that received it"),
      category: categoryArg.describe("Income category name"),
      note: noteArg,
      date: dateArg,
    },
    hints,
    safe(async ({ operation_id, amount, wallet, category, note, date }) => {
      const options = await call("options");
      // A card takes no income here: paying one off is a transfer.
      const w = findOne((options.allWallets as (Named & { type: string })[]).filter((x) => x.type !== "credit_card"), wallet, "wallet");
      const c = category ? findOne(options.incomeCategories as Named[], category, "category") : null;
      const r = await call("add_entry", {
        opId: operation_id, type: "income", amount, walletId: w.id, categoryId: c?.id ?? null, description: note ?? null, date: date ?? null,
      });
      return {
        saved: true, already_recorded: r.duplicate, transaction_id: r.id, amount: r.amount, date: r.date,
        wallet: w.name, category: c?.name ?? null, undo: undoNote,
      };
    })
  );

  server.tool(
    "log_transfer",
    "WRITES to Fico: records money the user already moved between two of their own wallets and updates both balances in Fico (no real money moves). Use only when the user says they moved it. If the same message has expenses from the receiving wallet, record the transfer first.",
    {
      operation_id: opId,
      amount: amountArg.describe("Amount that arrived, in PHP, without the fee"),
      from_wallet: walletArg("Wallet it came from"),
      to_wallet: walletArg("Wallet it went to"),
      service_fee: z.number().min(0).default(0).describe("Transfer fee, taken from from_wallet on top of the amount. Only if the user gives one."),
      note: noteArg,
      date: dateArg,
    },
    hints,
    safe(async ({ operation_id, amount, from_wallet, to_wallet, service_fee, note, date }) => {
      const { allWallets } = await call("options");
      const from = findOne(allWallets as Named[], from_wallet, "wallet");
      const to = findOne(allWallets as Named[], to_wallet, "wallet");
      const r = await call("add_entry", {
        opId: operation_id, type: "transfer", amount, walletId: from.id, toWalletId: to.id, serviceFee: service_fee,
        description: note ?? null, date: date ?? null,
      });
      return {
        saved: true, already_recorded: r.duplicate, transaction_id: r.id, amount: r.amount, service_fee, date: r.date,
        from: from.name, to: to.name, undo: undoNote,
      };
    })
  );

  server.tool(
    "undo_entry",
    "WRITES to Fico: deletes one expense, income or transfer that was added by these tools or the phone widget in the last 7 days, and puts the wallet balances back. Nothing else can be deleted. Use only when the user asks to undo or correct that entry. To correct one, undo it, then record it again with a new operation_id.",
    { transaction_id: z.string().uuid().describe("transaction_id that the log tool returned") },
    { readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: false },
    safe(async ({ transaction_id }) => call("undo_entry", { id: transaction_id }))
  );

  server.tool(
    "mark_bill_paid",
    "WRITES to Fico: marks one unpaid bill as paid in full and takes it out of its wallet's balance in Fico (no real money moves). A recurring bill gets its next due date. Only the next 8 unpaid bills can be marked. Use only when the user says they paid that bill.",
    {
      bill: z.string().min(1).max(200).describe("Bill name"),
      due_date: z
        .string()
        .regex(/^\d{4}-\d{2}-\d{2}$/)
        .describe("The bill's due date, YYYY-MM-DD, from upcoming_bills. Makes sure a retry can't pay the next month's bill."),
    },
    { readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false },
    safe(async ({ bill, due_date }) => {
      const { bills } = await call("summary");
      const due = (bills as (Named & { due: string; amount: number; wallet: string | null })[]).filter((b) => b.due === due_date);
      if (!due.length) {
        throw new Error(
          `No unpaid bill is due on ${due_date}. It may already be paid. Next unpaid: ` +
            (bills.map((b: any) => `${b.name} (${b.due})`).join(", ") || "none")
        );
      }
      const b = findOne(due, bill, "bill");
      const r = await call("pay_bill", { billId: b.id });
      return {
        saved: true,
        already_paid: r.alreadyPaid,
        bill: b.name,
        due_date: b.due,
        amount: r.amountPaid ?? b.amount,
        wallet: b.wallet,
        next_due_date: r.nextDueDate ?? null,
      };
    })
  );
}

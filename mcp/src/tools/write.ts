import { z } from "zod";
import type { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";

// Write tools. This server's database login stays read-only: these call Fico's `widget` Edge
// Function (../supabase/functions/widget), which can only add an expense or mark a bill paid,
// and only for one owner. Without WIDGET_URL and WIDGET_TOKEN the tools are not registered.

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

  server.tool(
    "log_expense",
    "WRITES to Fico: records one expense dated now and takes it out of the wallet's balance in Fico (no real money moves). Use only when the user asks to log an expense, with the amount and wallet they gave. If the wallet is not clear, ask.",
    {
      operation_id: z
        .string()
        .uuid()
        .describe("A new random UUID for each expense. If a call fails or times out, retry with the SAME id so it is never recorded twice."),
      amount: z.number().positive().describe("Amount in PHP, at most 2 decimals"),
      wallet: z.string().min(1).max(100).describe("Wallet name, such as GCash"),
      category: z.string().min(1).max(100).optional().describe("Expense category name"),
      note: z.string().max(200).optional(),
    },
    { readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false },
    safe(async ({ operation_id, amount, wallet, category, note }) => {
      const options = await call("options");
      const w = findOne(options.wallets as Named[], wallet, "wallet");
      const c = category ? findOne(options.categories as Named[], category, "category") : null;
      const r = await call("add_expense", {
        opId: operation_id,
        amount,
        walletId: w.id,
        categoryId: c?.id ?? null,
        description: note ?? null,
      });
      return {
        saved: true,
        already_recorded: r.duplicate,
        transaction_id: r.id,
        amount: r.amount,
        wallet: w.name,
        category: c?.name ?? null,
      };
    })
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

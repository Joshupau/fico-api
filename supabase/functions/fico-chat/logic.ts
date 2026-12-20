// Pure helpers for fico-chat: no network, no Deno APIs, so they run under Node tests too.
// Amounts arrive from Postgres numeric columns as decimal pesos; sums are done in centavos.

export type Named = { id: string; name: string };

export type ProposedTransaction = {
  kind: "transaction";
  type: "expense" | "income" | "transfer";
  amount: number;
  wallet_id: string;
  wallet_name: string;
  to_wallet_id: string | null;
  to_wallet_name: string | null;
  category_id: string | null;
  category_name: string | null;
  description: string;
  date: string; // YYYY-MM-DD
};

export const MAX_MESSAGE = 2000;
export const MAX_AMOUNT = 10_000_000;

const norm = (s: string) => s.toLowerCase().replace(/[^a-z0-9]+/g, " ").trim();

/** Exact name first, then a single name that contains the query (or the query contains it). */
export function matchByName<T extends Named>(items: T[], query: string | null | undefined): T | null {
  if (!query) return null;
  const q = norm(query);
  if (!q) return null;
  const exact = items.filter((i) => norm(i.name) === q);
  if (exact.length >= 1) return exact[0];
  const loose = items.filter((i) => norm(i.name).includes(q) || q.includes(norm(i.name)));
  return loose.length === 1 ? loose[0] : null;
}

export const toCents = (n: unknown) => Math.round(Number(n ?? 0) * 100);
export const fromCents = (c: number) => c / 100;

/** Sums amounts per key in centavos, largest first. */
export function totalsBy<T>(rows: T[], key: (r: T) => string, amount: (r: T) => unknown) {
  const map = new Map<string, number>();
  for (const r of rows) map.set(key(r), (map.get(key(r)) ?? 0) + toCents(amount(r)));
  return [...map.entries()]
    .map(([name, cents]) => ({ name, total: fromCents(cents) }))
    .sort((a, b) => b.total - a.total);
}

export function isDate(s: unknown): s is string {
  return typeof s === "string" && /^\d{4}-\d{2}-\d{2}$/.test(s) && !Number.isNaN(Date.parse(`${s}T00:00:00Z`));
}

/** Today's date in Manila as YYYY-MM-DD. */
export function manilaToday(now = new Date()): string {
  return new Date(now.getTime() + 8 * 3600_000).toISOString().slice(0, 10);
}

/**
 * Checks a change the model wants to suggest and resolves names to ids. Returns either the
 * suggestion (which the user still has to confirm in the app) or a reason the model can read.
 */
export function buildProposal(
  args: Record<string, unknown>,
  wallets: Named[],
  categories: (Named & { type?: string })[],
  today: string,
): { ok: true; action: ProposedTransaction } | { ok: false; reason: string } {
  const type = args.type;
  if (type !== "expense" && type !== "income" && type !== "transfer") {
    return { ok: false, reason: "type must be expense, income or transfer" };
  }
  const amount = Number(args.amount);
  if (!Number.isFinite(amount) || amount <= 0 || amount > MAX_AMOUNT) {
    return { ok: false, reason: "amount must be a positive number" };
  }
  const wallet = matchByName(wallets, args.wallet as string);
  if (!wallet) {
    return { ok: false, reason: `no single wallet matches "${args.wallet ?? ""}". Wallets: ${wallets.map((w) => w.name).join(", ")}` };
  }
  let toWallet: Named | null = null;
  if (type === "transfer") {
    toWallet = matchByName(wallets, args.to_wallet as string);
    if (!toWallet) return { ok: false, reason: "a transfer needs to_wallet, one of: " + wallets.map((w) => w.name).join(", ") };
    if (toWallet.id === wallet.id) return { ok: false, reason: "a transfer needs two different wallets" };
  }
  const category = type === "transfer"
    ? null
    : matchByName(categories.filter((c) => !c.type || c.type === type), args.category as string);
  const date = isDate(args.date) && (args.date as string) <= today ? (args.date as string) : today;
  const description = String(args.description ?? "").trim().slice(0, 200);
  return {
    ok: true,
    action: {
      kind: "transaction",
      type,
      amount: fromCents(toCents(amount)),
      wallet_id: wallet.id,
      wallet_name: wallet.name,
      to_wallet_id: toWallet?.id ?? null,
      to_wallet_name: toWallet?.name ?? null,
      category_id: category?.id ?? null,
      category_name: category?.name ?? null,
      description,
      date,
    },
  };
}

/** A short thread title from the first message. */
export function titleFrom(message: string): string {
  const t = message.replace(/\s+/g, " ").trim();
  return (t.length > 60 ? `${t.slice(0, 57)}...` : t) || "New chat";
}

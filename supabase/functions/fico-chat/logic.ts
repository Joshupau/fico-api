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

// Letters and digits of any script count; everything else separates words.
const norm = (s: string) => s.toLowerCase().replace(/[^\p{L}\p{N}]+/gu, " ").trim();

/**
 * Exact name first. Otherwise a single name where every query word starts one of its words
 * ("bank sav" fits "Test Bank Savings"), or whose words all appear in the query
 * ("pocket cash wallet" fits "Pocket Cash"). Whole words only, so "tax" never fits "taxi"
 * the other way round, and names with no letters or digits never match.
 */
export function matchByName<T extends Named>(items: T[], query: string | null | undefined): T | null {
  if (!query) return null;
  const q = norm(query);
  if (!q) return null;
  const named = items.map((item) => ({ item, n: norm(item.name) })).filter((x) => x.n);
  const exact = named.filter((x) => x.n === q);
  if (exact.length >= 1) return exact[0].item;
  const qWords = q.split(" ");
  const loose = named.filter(({ n }) => {
    const words = n.split(" ");
    return qWords.every((w) => words.some((nw) => nw.startsWith(w))) || words.every((nw) => qWords.includes(nw));
  });
  return loose.length === 1 ? loose[0].item : null;
}

/** Cuts to at most max characters without splitting an emoji or other surrogate pair. */
export function clip(s: string, max: number): string {
  if (s.length <= max) return s;
  return Array.from(s.slice(0, max + 1)).reduce((out, ch) => (out.length + ch.length <= max ? out + ch : out), "");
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
  if (typeof s !== "string" || !/^\d{4}-\d{2}-\d{2}$/.test(s)) return false;
  // Date.parse rolls 2026-11-31 over to Dec 1, so check the day survives the round trip.
  const d = new Date(`${s}T00:00:00Z`);
  return !Number.isNaN(d.getTime()) && d.toISOString().slice(0, 10) === s;
}

/** Today's date in Manila as YYYY-MM-DD. */
export function manilaToday(now = new Date()): string {
  return new Date(now.getTime() + 8 * 3600_000).toISOString().slice(0, 10);
}

/** The Manila calendar date of a stored value: timestamps are converted, plain dates kept. */
export function manilaDate(value: unknown): string {
  if (value == null || value === "") return "";
  const s = String(value);
  if (/^\d{4}-\d{2}-\d{2}$/.test(s)) return s;
  const t = Date.parse(s);
  return Number.isNaN(t) ? s.slice(0, 10) : manilaToday(new Date(t));
}

/** YYYY-MM-DD plus n days, done on the calendar date itself. */
export function addDays(day: string, n: number): string {
  return new Date(Date.parse(`${day}T00:00:00Z`) + n * 86400_000).toISOString().slice(0, 10);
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
  const description = clip(String(args.description ?? "").trim(), 200);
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
  return (t.length > 60 ? `${clip(t, 57)}...` : t) || "New chat";
}

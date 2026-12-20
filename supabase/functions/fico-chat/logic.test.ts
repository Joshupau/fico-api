// Run from the fico app folder: npx tsx ../fico-api/supabase/functions/fico-chat/logic.test.ts
import { addDays, buildProposal, clip, isDate, manilaDate, manilaToday, matchByName, titleFrom, totalsBy } from "./logic.ts";

let failures = 0;
const check = (label: string, ok: boolean, extra?: unknown) => {
  if (!ok) failures++;
  console.log(ok ? "ok  " : "FAIL", label, ok ? "" : JSON.stringify(extra));
};

const wallets = [
  { id: "w1", name: "Test Bank" },
  { id: "w2", name: "Pocket Cash" },
  { id: "w3", name: "E-Wallet" },
  { id: "w4", name: "Test Bank Savings" },
];
const categories = [
  { id: "c1", name: "Food & Dining", type: "expense" },
  { id: "c2", name: "Salary", type: "income" },
  { id: "c3", name: "Transport", type: "expense" },
];

check("exact name wins over a longer one", matchByName(wallets, "test bank")?.id === "w1");
check("loose single match", matchByName(wallets, "cash")?.id === "w2");
check("punctuation treated as a space", matchByName(wallets, "e wallet")?.id === "w3" && matchByName(wallets, "ewallet") === null);
check("ambiguous loose match gives none", matchByName(wallets, "bank") === null);
check("a longer query picks the one it fits", matchByName(wallets, "bank sav")?.id === "w4");
check("empty query gives none", matchByName(wallets, "") === null && matchByName(wallets, undefined) === null);

const t = totalsBy([{ c: "A", a: "0.10" }, { c: "A", a: "0.20" }, { c: "B", a: 5 }], (r) => r.c, (r) => r.a);
check("sums in centavos (0.1 + 0.2 = 0.3)", t.find((x) => x.name === "A")?.total === 0.3, t);
check("largest first", t[0].name === "B", t);

const today = "2026-12-20";
const ok = buildProposal({ type: "expense", amount: 150.555, wallet: "cash", category: "food", description: " Lunch " }, wallets, categories, today);
check("valid expense becomes a suggestion", ok.ok && ok.action.wallet_id === "w2" && ok.action.category_id === "c1", ok);
check("amount rounded to centavos", ok.ok && ok.action.amount === 150.56, ok);
check("defaults to today, trims description", ok.ok && ok.action.date === today && ok.action.description === "Lunch", ok);

const future = buildProposal({ type: "expense", amount: 10, wallet: "cash", date: "2027-01-05" }, wallets, categories, today);
check("future dates fall back to today", future.ok && future.action.date === today, future);
const past = buildProposal({ type: "income", amount: 10, wallet: "test bank", category: "salary", date: "2026-12-01" }, wallets, categories, today);
check("past date kept, income category", past.ok && past.action.date === "2026-12-01" && past.action.category_id === "c2", past);
const wrongType = buildProposal({ type: "income", amount: 10, wallet: "test bank", category: "food" }, wallets, categories, today);
check("expense category not used for income", wrongType.ok && wrongType.action.category_id === null, wrongType);

check("negative amount refused", !buildProposal({ type: "expense", amount: -5, wallet: "cash" }, wallets, categories, today).ok);
check("zero refused", !buildProposal({ type: "expense", amount: 0, wallet: "cash" }, wallets, categories, today).ok);
check("huge amount refused", !buildProposal({ type: "expense", amount: 1e9, wallet: "cash" }, wallets, categories, today).ok);
check("text amount refused", !buildProposal({ type: "expense", amount: "lots", wallet: "cash" }, wallets, categories, today).ok);
check("unknown wallet refused", !buildProposal({ type: "expense", amount: 5, wallet: "Nope" }, wallets, categories, today).ok);
check("bad type refused", !buildProposal({ type: "delete", amount: 5, wallet: "cash" }, wallets, categories, today).ok);

const tr = buildProposal({ type: "transfer", amount: 500, wallet: "test bank", to_wallet: "e wallet", category: "food" }, wallets, categories, today);
check("transfer resolves both wallets, no category", tr.ok && tr.action.to_wallet_id === "w3" && tr.action.category_id === null, tr);
check("transfer to same wallet refused", !buildProposal({ type: "transfer", amount: 5, wallet: "cash", to_wallet: "pocket cash" }, wallets, categories, today).ok);
check("transfer without destination refused", !buildProposal({ type: "transfer", amount: 5, wallet: "cash" }, wallets, categories, today).ok);

check("Manila date rolls over at 16:00 UTC", manilaToday(new Date("2026-12-20T16:30:00Z")) === "2026-12-21");
check("title shortened", titleFrom("x".repeat(100)).length === 60 && titleFrom("  hi  there ") === "hi there");

check("names with no letters never match", matchByName([{ id: "e", name: "💵" }, { id: "b", name: "BDO" }], "cash") === null);
check("whole words: tax does not fit taxi", matchByName([{ id: "t", name: "Tax" }, { id: "x", name: "Taxi" }], "taxi")?.id === "x"
  && matchByName([{ id: "t", name: "Tax" }], "taxi fare") === null);
check("longer query containing a name", matchByName(wallets, "pocket cash wallet")?.id === "w2");
check("non-English names match", matchByName([{ id: "k", name: "Kape ☕" }, { id: "p", name: "Pamasahe" }], "kape")?.id === "k");
check("impossible dates rejected", !isDate("2026-11-31") && !isDate("2026-02-30") && isDate("2028-02-29") && isDate("2026-12-20"));
check("timestamps read as Manila dates", manilaDate("2026-12-19T22:30:00+00:00") === "2026-12-20" && manilaDate("2026-12-20") === "2026-12-20" && manilaDate(null) === "");
check("addDays on the calendar", addDays("2026-12-20", 1) === "2026-12-21" && addDays("2026-12-31", 14) === "2027-01-14");
const emojiTitle = titleFrom("a".repeat(56) + "🍔" + "b".repeat(20));
check("titles never split an emoji", !/[\uD800-\uDBFF](?![\uDC00-\uDFFF])/.test(emojiTitle) && emojiTitle.length <= 60);
check("clip keeps whole characters", clip("ab🍔", 3) === "ab" && clip("ab🍔", 4) === "ab🍔" && clip("hello", 10) === "hello");

console.log(failures ? `\n${failures} FAIL` : "\nall fico-chat logic checks passed");
if (failures) throw new Error(`${failures} failed`);

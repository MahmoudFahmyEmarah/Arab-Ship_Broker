// A sender key in words. Sender keys are the alias keys of lib/sync/identity.ts — d:<mail domain>,
// e:<address>, p:<phone digits>, n:<name reduced to letters and digits>. This file imports nothing, so the
// Manual Review screens can use it in the browser without pulling the staging code in.

const KIND: Record<string, string> = { d: "Mail domain", e: "Email address", p: "Phone number", n: "Name as written" };
const SCOPE: Record<string, string> = {
  d: "every address at this domain",
  e: "this address only",
  p: "this number only",
  n: "this spelling of the name",
};

/** "d:firm.example" → { kind: "Mail domain", value: "firm.example", scope: "every address at this domain" }. */
export function describeSenderKey(key: string): { kind: string; value: string; scope: string } {
  const prefix = key.slice(0, 1);
  const value = prefix === "p" ? `+${key.slice(2)}` : key.slice(2);
  return { kind: KIND[prefix] ?? "Sender", value, scope: SCOPE[prefix] ?? "this sender" };
}

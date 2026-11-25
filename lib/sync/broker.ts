// One broker across the three sources.
//
// A cargo's identity includes who circulates it (lib/sync/identity.ts). Email names that party by a mail
// domain, WhatsApp by a phone number, the workbook by whatever was typed in the BROKER cell — so the same
// broker's cargo had three identities and never matched across sources. The controlled broker list
// (public.broker_entities, migration 20261124140000) and its aliases settle it: every way a broker is written
// resolves to one broker id, and the identity is built on that id.
//
// Rulings of 25 Nov 2026: the list starts from the vault's controlled brokers; brokers the vault does not know
// are kept and consolidated into new entries; a sender no alias knows is NOT held — its row is staged under a
// provisional sender and the sender is queued for linking. Matching at run time is by EXACT alias only; the
// looser rules below (a longer name that starts with a known one) are used once, by the load planner, to
// propose aliases a person can read before they are applied.
//
// Broker names are personal data: nothing here, and nothing committed, carries one.

import type { SupabaseClient } from "@supabase/supabase-js";
import { senderKey } from "./identity";
import { parseSender } from "./sender";

const alnum = (s: string) => s.toLowerCase().replace(/[^\p{L}\p{N}]+/gu, "");
const EMAIL = /[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/g;
const FREEMAIL = /^(gmail|googlemail|hotmail|outlook|yahoo|ymail|icloud|me|live|msn|aol|proton|protonmail|mail|yandex|gmx|zoho)\./i;
const NOBODY = /^(anonymous|anon\.?|unknown|n\/?a|tbn|-+|)$/i;

/** The name part of a workbook BROKER cell: "Northwind (Tasos) 2.5% here — DNR" → "Northwind". */
export function brokerHead(text: string | null | undefined): string {
  let s = String(text ?? "").replace(EMAIL, " ").replace(/[<>]/g, " ").replace(/\s+/g, " ").trim();
  s = s.split("(")[0];
  s = s.replace(/(\d+([.,]\d+)?\s*%.*|—.*|←.*|<-.*)$/u, "");
  s = s.replace(/\s+(here|past us|direct|dnr|first hand|1st hand|ttl)\s*$/i, "");
  return s.replace(/[\s/\-–,;:]+$/u, "").trim();
}

/** Alias keys a piece of broker text can be known by, most specific first: its addresses, then its whole name. */
export function brokerTextKeys(text: string | null | undefined): string[] {
  const out: string[] = [];
  const raw = String(text ?? "");
  for (const m of raw.match(EMAIL) ?? []) {
    const email = m.toLowerCase();
    const domain = email.split("@")[1];
    if (domain && !FREEMAIL.test(domain)) out.push(`d:${domain}`);
    out.push(`e:${email}`);
  }
  const head = brokerHead(raw);
  if (head && !NOBODY.test(head)) {
    const k = alnum(head);
    if (k) out.push(`n:${k}`);
  }
  return [...new Set(out)];
}

/** The parts of a name written as "Person / Firm" or "Firm - Person" — each a possible known name. */
export function brokerNameParts(text: string | null | undefined): string[] {
  const head = brokerHead(text);
  const parts = head.split(/\s*\/\s*|\s+[-–]\s+/u).map((p) => alnum(p)).filter((p) => p.length >= 3);
  return parts.length > 1 ? [...new Set(parts.map((p) => `n:${p}`))] : [];
}

export interface SenderFacts {
  /** the message's From header (email) or the sender's number (WhatsApp) */
  from?: string | null;
  /** WhatsApp push name */
  name?: string | null;
  /** the firm as the source resolved it (source_company) */
  company?: string | null;
  /** the workbook's BROKER cell */
  brokerText?: string | null;
}

/** Every alias key a row's sender can be known by, in the order they are tried. */
export function senderCandidates(f: SenderFacts): string[] {
  const out: string[] = [];
  const info = parseSender(f.from, f.name);
  if (info.domain && !FREEMAIL.test(info.domain)) out.push(`d:${info.domain.toLowerCase()}`);
  if (info.email) out.push(`e:${info.email}`);
  const digits = String(f.from ?? "").replace(/\D/g, "");
  if (!info.email && digits.length >= 7) out.push(`p:${digits}`);
  for (const t of [f.company, f.brokerText]) out.push(...brokerTextKeys(t));
  for (const t of [f.company, f.brokerText]) out.push(...brokerNameParts(t));
  return [...new Set(out)];
}

/** The key an unlinked sender waits under in the queue: the same provisional key its identity is built on. */
export function provisionalSender(f: SenderFacts): string {
  if (f.from || f.name) return senderKey(f.from, f.name, f.company ?? null);
  const keys = brokerTextKeys(f.brokerText ?? f.company);
  return keys[0] ?? "";
}

export interface BrokerIndex { byAlias: Map<string, string> }

export function resolveBroker(index: BrokerIndex | null, candidates: string[]): { brokerId: string | null; via: string | null } {
  if (index) for (const k of candidates) { const id = index.byAlias.get(k); if (id) return { brokerId: id, via: k }; }
  return { brokerId: null, via: null };
}

/** Load the alias table once per batch; an alias of a merged broker resolves to the broker it was merged into. */
export async function fetchBrokerIndex(supabase: SupabaseClient): Promise<BrokerIndex> {
  const [{ data: aliases, error: aErr }, { data: ents, error: eErr }] = await Promise.all([
    supabase.from("broker_aliases").select("alias_key, broker_id").limit(20000),
    supabase.from("broker_entities").select("id, merged_into, is_active").limit(5000),
  ]);
  if (aErr || eErr) throw new Error(`the broker list could not be read (${(aErr ?? eErr)!.message}) — nothing was staged; is migration 20261124140000 applied?`);
  const target = new Map<string, string | null>();
  for (const e of (ents ?? []) as { id: string; merged_into: string | null }[]) target.set(e.id, e.merged_into);
  const follow = (id: string): string => { let cur = id; for (let i = 0; i < 5; i += 1) { const next = target.get(cur); if (!next) break; cur = next; } return cur; };
  const byAlias = new Map<string, string>();
  for (const a of (aliases ?? []) as { alias_key: string; broker_id: string }[]) byAlias.set(a.alias_key, follow(a.broker_id));
  return { byAlias };
}

export async function queueUnknownSenders(supabase: SupabaseClient, rows: { sender_key: string; raw: string | null; source: string; sample_ref: string | null }[]): Promise<void> {
  const seen = new Set<string>();
  const unique = rows.filter((r) => r.sender_key && !seen.has(r.sender_key) && !!seen.add(r.sender_key));
  if (unique.length === 0) return;
  // advisory: a queue hiccup must never fail a batch — the sender is simply queued by the next one
  try { await supabase.rpc("fn_broker_queue_senders", { p_rows: unique }); } catch { /* next batch queues it */ }
}

// ── the one-time load: a plan a person can read before it is applied ──────────

export interface VaultBrokerRow { ref: string; broker: string; contact?: string | null }
export interface PlatformBrokerRow { ref: string | null; broker: string | null; sourceCompany?: string | null; from?: string | null }
export interface BrokerPlan {
  label: string;
  entities: { name: string; source: string; note?: string }[];
  aliases: { alias_key: string; broker: string; raw: string; source: string }[];
  report: { vaultEntities: number; platformEntities: number; aliases: number; byReference: number; byRule: number; conflicts: string[]; unlinkedDomains: string[] };
}

/**
 * Plan the controlled broker list from the vault's rows and the platform's own listings. Pure.
 *   1 · every vault broker is an entry, known by its own name;
 *   2 · a platform listing that shares a vault reference teaches how the platform wrote that broker;
 *   3 · a vault contact name that belongs to exactly one broker is an alias of it;
 *   4 · every other platform spelling is consolidated: onto a known broker when a part of it IS a known name
 *       or one name starts with the other, otherwise onto a NEW entry (the listing is kept — ruling);
 *   5 · a mail domain whose first label is a broker's name is that broker's.
 * An alias is never taken from a broker that already has it; such cases are listed, not resolved.
 */
export function planBrokerLoad(label: string, vault: VaultBrokerRow[], platform: PlatformBrokerRow[]): BrokerPlan {
  const entities = new Map<string, { name: string; source: string; note?: string }>();   // by lower name
  const aliasTo = new Map<string, string>();                                             // alias key → entity name
  const aliasRows: BrokerPlan["aliases"] = [];
  const conflicts: string[] = [];
  let byReference = 0, byRule = 0;
  const add = (key: string, broker: string, raw: string, source: string): boolean => {
    const cur = aliasTo.get(key);
    if (cur && cur.toLowerCase() !== broker.toLowerCase()) { conflicts.push(`${key} is ${cur}; not given to ${broker}`); return false; }
    if (cur) return false;
    aliasTo.set(key, broker); aliasRows.push({ alias_key: key, broker, raw, source }); return true;
  };

  // 1 · the vault's brokers
  const vaultSource = `vault:${label}`;
  for (const v of vault) {
    const name = v.broker?.trim();
    if (!name || NOBODY.test(name)) continue;
    if (!entities.has(name.toLowerCase())) entities.set(name.toLowerCase(), { name, source: vaultSource });
    add(`n:${alnum(name)}`, name, name, vaultSource);
  }
  const vaultEntities = entities.size;
  const brokerByRef = new Map(vault.filter((v) => v.ref && v.broker && !NOBODY.test(v.broker.trim())).map((v) => [v.ref, v.broker.trim()]));

  // 2 · the platform's spelling of a vault broker, learned by reference (whole name and addresses only)
  for (const p of platform) {
    const broker = p.ref ? brokerByRef.get(p.ref) : undefined;
    if (!broker || !p.broker) continue;
    for (const k of brokerTextKeys(p.broker)) if (add(k, broker, p.broker, `${vaultSource}:by-reference`)) byReference += 1;
  }

  // 3 · a contact that belongs to one broker only
  const contactOf = new Map<string, Set<string>>();
  for (const v of vault) {
    const c = v.contact?.trim(); const b = v.broker?.trim();
    if (!c || !b || NOBODY.test(b)) continue;
    const k = alnum(c);
    if (k.length < 6 || !/\s/.test(c)) continue;      // a first name alone is not an identity
    (contactOf.get(k) ?? contactOf.set(k, new Set()).get(k)!).add(b);
  }
  for (const [k, owners] of contactOf) if (owners.size === 1) add(`n:${k}`, [...owners][0], k, `${vaultSource}:contact`);

  // 4 · every other platform spelling
  const names = () => [...entities.values()].map((e) => ({ name: e.name, key: alnum(e.name) })).filter((e) => e.key.length >= 6);
  const known = (keys: string[]): string | null => { for (const k of keys) { const b = aliasTo.get(k); if (b) return b; } return null; };
  for (const p of platform) {
    for (const text of [p.broker, p.sourceCompany]) {
      if (!text) continue;
      const keys = brokerTextKeys(text);
      const nameKey = keys.find((k) => k.startsWith("n:"));
      if (!nameKey || aliasTo.has(nameKey)) continue;
      let broker = known(keys) ?? known(brokerNameParts(text));
      if (!broker) {
        const k = nameKey.slice(2);
        const near = names().filter((e) => k.startsWith(e.key) || e.key.startsWith(k));
        if (near.length === 1 && k.length >= 6) broker = near[0].name;
      }
      if (broker) { if (add(nameKey, broker, text, "platform:consolidated")) byRule += 1; continue; }
      // a broker the vault does not know: kept, as a new entry under its own name
      const head = brokerHead(text);
      if (!entities.has(head.toLowerCase())) entities.set(head.toLowerCase(), { name: head, source: "platform", note: "not in the vault's broker list — kept from the platform's listings" });
      add(nameKey, entities.get(head.toLowerCase())!.name, text, "platform");
    }
  }

  // 5 · mail domains
  const unlinked = new Set<string>();
  for (const p of platform) {
    const info = parseSender(p.from ?? null);
    if (!info.domain || FREEMAIL.test(info.domain)) continue;
    const dk = `d:${info.domain.toLowerCase()}`;
    if (aliasTo.has(dk)) continue;
    const label0 = alnum(info.domain.split(".")[0]);
    const hit = names().filter((e) => e.key === label0 || (label0.length >= 6 && (e.key.startsWith(label0) || label0.startsWith(e.key))));
    const viaCompany = known(brokerTextKeys(p.sourceCompany)) ?? known(brokerNameParts(p.sourceCompany));
    const broker = hit.length === 1 ? hit[0].name : viaCompany;
    if (broker) { if (add(dk, broker, info.domain, "platform:mail-domain")) byRule += 1; } else unlinked.add(info.domain.toLowerCase());
  }

  return {
    label, entities: [...entities.values()], aliases: aliasRows,
    report: { vaultEntities, platformEntities: entities.size - vaultEntities, aliases: aliasRows.length, byReference, byRule, conflicts, unlinkedDomains: [...unlinked].sort() },
  };
}

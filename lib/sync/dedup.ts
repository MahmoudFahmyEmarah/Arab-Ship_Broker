// Duplicate control at staging — where a cargo's identity meets what is already live.
//
// Runs on the RAW cargo rows after ports and commodities are resolved and before the diff, so the reference a
// row carries into the diff is already the right one:
//   · every row that says enough gets its identity key (lib/sync/identity.ts), whatever its source;
//   · a circular's row (no broker reference of its own) whose identity is already live and was seen inside the
//     recirculation window CONTINUES that record: same reference, revision + 1, last-seen moved, a note;
//   · otherwise it is a new order and its reference is minted from the identity, not from the model's wording;
//   · the same order twice in one batch is one row;
//   · a NEW order that looks like another one from the same sender (same commodity and load side, about the same
//     size and window) is HELD: staged as invalid with the twin's reference until a reviewer chooses Merge or
//     Keep both (owner ruling, 24 Nov 2026). Nothing is merged without a person.
// The planning is pure (planCargoIdentity); applyCargoIdentity only reads the live twins and the settings.

import type { SupabaseClient } from "@supabase/supabase-js";
import type { RawRow, SheetSpec } from "./types";
import { mapRow } from "./diff";
import { fetchBrokerIndex, provisionalSender, queueUnknownSenders, resolveBroker, senderCandidates, type BrokerIndex, type SenderFacts } from "./broker";
import {
  DEDUP_DEFAULTS, identityFromPayload, isNearDuplicate, mintRef, nearKey, parseIdentityKey, pickRecirculated, withinWindow,
  type CargoIdentity, type DedupSettings,
} from "./identity";

/** A reference minted by the pipeline for a circular (to-rows.ts / mintRef), as opposed to a broker's own. */
const PROVISIONAL = /^(EM|WA)-[0-9A-F]{6,}$/;

export interface LiveTwin {
  ref: string;
  identity_key: string | null;
  identity_near: string | null;
  /** last_seen_at, else refreshed_at, else created_at */
  last_seen: string | null;
  laycan_from: string | null;
  rev_no: number | null;
  notes: string | null;
}

export interface DedupOutcome {
  /** rows given an identity key */
  keyed: number;
  /** circular rows that continue a live record */
  recirculated: number;
  /** circular rows that are new orders */
  minted: number;
  /** rows dropped because the same order was already in this batch */
  collapsed: number;
  /** new orders held as a possible duplicate */
  held: number;
}

export interface DedupOptions extends DedupSettings {
  nowIso: string;
  holdNear: boolean;
  resolve?: (token: string) => string | null;
  /** references of this batch that are already live — a row carrying one updates its own listing and is never held */
  liveRefs?: Set<string>;
}

const str = (v: unknown): string | null => (typeof v === "string" && v.trim() ? v.trim() : null);
const MONTHS = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
const RECIRC_NOTE = /(?:\s*·\s*)?Recirculated \d{1,2} [A-Z][a-z]{2} \d{4}/g;

/** The note of a record that was circulated again: its text with ONE "Recirculated DD Mon YYYY" marker, the latest. */
export function recirculatedNote(notes: string | null | undefined, nowIso: string): string {
  const d = new Date(nowIso);
  const stamp = `Recirculated ${d.getUTCDate()} ${MONTHS[d.getUTCMonth()]} ${d.getUTCFullYear()}`;
  const base = String(notes ?? "").replace(RECIRC_NOTE, "").trim();
  return base ? `${base} · ${stamp}` : stamp;
}

const isoDay = (v: unknown): string | null => {
  const t = Date.parse(String(v ?? ""));
  return Number.isNaN(t) ? null : new Date(t).toISOString().slice(0, 10);
};

/**
 * Decide, for every raw cargo row, which record it belongs to. Mutates the kept rows' raw keys (REF,
 * IDENTITY_KEY, IDENTITY_NEAR, ASB_REV_NO, LAST_SEEN_AT, REFRESHED_AT, NOTES, and the reserved _RECIRCULATED /
 * _DUP_OF) and returns the rows to stage, in their original order. Pure.
 */
export function planCargoIdentity(rows: RawRow[], spec: SheetSpec, live: LiveTwin[], o: DedupOptions): { rows: RawRow[]; outcome: DedupOutcome } {
  const outcome: DedupOutcome = { keyed: 0, recirculated: 0, minted: 0, collapsed: 0, held: 0 };
  const kept: RawRow[] = [];
  const seen = new Set<string>();          // identity + laycan start, within this batch
  const claimed = new Set<string>();       // live references already continued by an earlier row of this batch
  const fresh: { ref: string; identity: CargoIdentity; laycanFrom: string | null }[] = [];   // new orders of this batch
  const liveByKey = new Map<string, LiveTwin[]>();
  for (const l of live) { if (!l.identity_key) continue; const g = liveByKey.get(l.identity_key); if (g) g.push(l); else liveByKey.set(l.identity_key, [l]); }

  for (const raw of rows) {
    const payload = mapRow(spec, raw).payload;
    const identity = identityFromPayload(payload, raw, o.resolve);
    if (!identity) { kept.push(raw); continue; }
    const near = nearKey(identity);
    raw["IDENTITY_KEY"] = identity.key;
    raw["IDENTITY_NEAR"] = near;
    outcome.keyed += 1;

    const ref = str(payload["ref"]);
    // A row carrying the broker's own reference (the workbook, or a circular that quotes one) keeps it. If it
    // would CREATE a listing while the same cargo — same broker, ports, commodity, quantity — is already live
    // under another reference and was seen inside the window, it is held for Merge / Keep both (owner ruling,
    // 25 Nov 2026: the workbook must not silently double a cargo the mail sync already listed).
    if (ref && !PROVISIONAL.test(ref)) {
      if (o.holdNear && !(o.liveRefs?.has(ref)) && raw["_DUP_DECISION"] !== "keep") {
        const same = (liveByKey.get(identity.key) ?? []).find((l) => l.ref !== ref && withinWindow(l.last_seen, o.nowIso, o.windowDays));
        if (same) { raw["_DUP_OF"] = same.ref; raw["_DUP_WHERE"] = "live"; raw["_DUP_KIND"] = "same"; outcome.held += 1; }
      }
      kept.push(raw);
      continue;
    }

    const laycanFrom = str(payload["laycan_from"]);
    const inBatch = `${identity.key}#${laycanFrom ?? ""}`;
    if (seen.has(inBatch)) { outcome.collapsed += 1; continue; }
    seen.add(inBatch);

    const cands = (liveByKey.get(identity.key) ?? []).filter((l) => !claimed.has(l.ref));
    const pick = pickRecirculated(cands.map((l) => ({ ref: l.ref, lastSeen: l.last_seen, laycanFrom: l.laycan_from })), laycanFrom, o.nowIso, o.windowDays);
    if (pick) {
      const twin = cands.find((l) => l.ref === pick.ref)!;
      claimed.add(twin.ref);
      raw["REF"] = twin.ref;
      raw["ASB_REV_NO"] = (twin.rev_no ?? 1) + 1;
      raw["LAST_SEEN_AT"] = o.nowIso;
      raw["REFRESHED_AT"] = o.nowIso;
      raw["NOTES"] = recirculatedNote(str(payload["notes"]) ?? twin.notes, o.nowIso);
      raw["_RECIRCULATED"] = twin.ref;
      outcome.recirculated += 1;
      kept.push(raw);
      continue;
    }

    const prefix = ref ? ref.split("-")[0] : "EM";
    const minted = mintRef(prefix, identity.key, isoDay(raw["_SRC_DATE"]) ?? o.nowIso.slice(0, 10), laycanFrom);
    raw["REF"] = minted;
    raw["ASB_REV_NO"] = 1;
    raw["LAST_SEEN_AT"] = o.nowIso;
    outcome.minted += 1;

    if (o.holdNear && near && raw["_DUP_DECISION"] !== "keep") {
      const me = { identity, laycanFrom };
      const liveTwin = live.find((l) => {
        if (l.identity_near !== near || !l.identity_key || l.identity_key === identity.key) return false;
        if (!withinWindow(l.last_seen, o.nowIso, o.windowDays)) return false;
        const other = parseIdentityKey(l.identity_key);
        return !!other && isNearDuplicate(me, { identity: other, laycanFrom: l.laycan_from }, o);
      });
      const batchTwin = liveTwin ? null : fresh.find((f) => isNearDuplicate(me, { identity: f.identity, laycanFrom: f.laycanFrom }, o));
      const twinRef = liveTwin?.ref ?? batchTwin?.ref ?? null;
      if (twinRef) {
        raw["_DUP_OF"] = twinRef;
        raw["_DUP_WHERE"] = liveTwin ? "live" : "batch";
        outcome.held += 1;
      }
    }
    fresh.push({ ref: minted, identity, laycanFrom });
    kept.push(raw);
  }
  return { rows: kept, outcome };
}

export async function fetchDedupSettings(supabase: SupabaseClient): Promise<DedupSettings & { holdNear: boolean }> {
  const fallback = { ...DEDUP_DEFAULTS, holdNear: true };
  try {
    const { data, error } = await supabase.from("sync_dedup_settings").select("window_days, qty_pct, laycan_days, hold_near_duplicates").maybeSingle();
    if (error || !data) return fallback;
    const r = data as { window_days?: number; qty_pct?: number | string; laycan_days?: number; hold_near_duplicates?: boolean };
    const num = (v: unknown, d: number) => (Number.isFinite(Number(v)) && v !== null && v !== undefined ? Number(v) : d);
    return {
      windowDays: num(r.window_days, DEDUP_DEFAULTS.windowDays), qtyPct: num(r.qty_pct, DEDUP_DEFAULTS.qtyPct),
      laycanDays: num(r.laycan_days, DEDUP_DEFAULTS.laycanDays), holdNear: r.hold_near_duplicates !== false,
    };
  } catch {
    return fallback;
  }
}

const CHUNK = 200;
const SELECT = "ref, identity_key, identity_near, last_seen_at, refreshed_at, created_at, laycan_from, rev_no, notes";

/**
 * Give every cargo row its identity and settle its reference against what is live. Reading the live twins fails
 * CLOSED: minting references without knowing what already exists is exactly how duplicates were made, so a
 * failed read fails the staging (the batch is marked failed; the message ledger stages the same extraction
 * again on the next run, without a model call).
 */
export async function applyCargoIdentity(
  supabase: SupabaseClient,
  spec: SheetSpec,
  rows: RawRow[],
  opts: { resolve?: (token: string) => string | null; now?: Date; source?: string } = {},
): Promise<{ rows: RawRow[]; outcome: DedupOutcome }> {
  const nowIso = (opts.now ?? new Date()).toISOString();
  const settings = await fetchDedupSettings(supabase);

  // WHO circulates the cargo, settled before the identity is built: the controlled broker when an alias knows
  // the sender (so email, WhatsApp and the workbook agree), else a provisional key — the row goes through and
  // the sender is queued for linking (owner ruling, 25 Nov 2026). A row with a message header is judged on the
  // header only; the model's `broker` field is never an identity. A workbook row has its BROKER cell.
  const brokers = await fetchBrokerIndex(supabase);
  for (const raw of rows) settleSender(raw, mapRow(spec, raw).payload, brokers);

  const keys = new Set<string>(), nears = new Set<string>(), ownRefs = new Set<string>();
  for (const raw of rows) {
    const ownRef = str(mapRow(spec, raw).payload["ref"]);
    if (ownRef && !PROVISIONAL.test(ownRef)) ownRefs.add(ownRef);
    const id = identityFromPayload(mapRow(spec, raw).payload, raw, opts.resolve);
    if (!id) continue;
    keys.add(id.key);
    const n = nearKey(id);
    if (n) nears.add(n);
  }
  const live = new Map<string, LiveTwin>();
  const read = async (column: "identity_key" | "identity_near", values: string[]) => {
    for (let i = 0; i < values.length; i += CHUNK) {
      const { data, error } = await supabase.from("cargo_listings").select(SELECT).in(column, values.slice(i, i + CHUNK));
      if (error) throw new Error(`duplicate control could not read the live listings (${error.message}) — nothing was staged; is migration 20261124100000 applied?`);
      for (const r of (data ?? []) as { ref: string | null; identity_key: string | null; identity_near: string | null; last_seen_at: string | null; refreshed_at: string | null; created_at: string | null; laycan_from: string | null; rev_no: number | null; notes: string | null }[]) {
        if (!r.ref) continue;
        live.set(r.ref, { ref: r.ref, identity_key: r.identity_key, identity_near: r.identity_near, last_seen: r.last_seen_at ?? r.refreshed_at ?? r.created_at, laycan_from: r.laycan_from, rev_no: r.rev_no, notes: r.notes });
      }
    }
  };
  if (keys.size) await read("identity_key", [...keys]);
  if (nears.size && settings.holdNear) await read("identity_near", [...nears]);
  // which of the batch's own references are already live (those rows update their listing; they are never held)
  const liveRefs = new Set<string>();
  const own = [...ownRefs];
  for (let i = 0; i < own.length; i += CHUNK) {
    const { data, error } = await supabase.from("cargo_listings").select("ref").in("ref", own.slice(i, i + CHUNK));
    if (error) throw new Error(`duplicate control could not read the live listings (${error.message}) — nothing was staged`);
    for (const r of (data ?? []) as { ref: string | null }[]) if (r.ref) liveRefs.add(r.ref);
  }
  const planned = planCargoIdentity(rows, spec, [...live.values()], { ...settings, nowIso, resolve: opts.resolve, liveRefs });
  await queueUnknownSenders(supabase, planned.rows
    .filter((raw) => !str(raw["BROKER_ENTITY_ID"]) && /^[depn]:.+/.test(String(raw["_SENDER_KEY"] ?? "")))
    .map((raw) => ({ sender_key: String(raw["_SENDER_KEY"]), raw: str(raw["_SENDER_RAW"]), source: opts.source ?? "sync", sample_ref: str(raw["REF"]) })));
  return planned;
}

/**
 * Settle one row's sender onto its raw keys: BROKER_ENTITY_ID + _SENDER_KEY "b:<id>" when an alias knows it,
 * else _SENDER_KEY = the provisional key it is queued under (empty when the row names nobody). Pure.
 */
export function settleSender(raw: RawRow, payload: RawRow, brokers: BrokerIndex | null): void {
  const from = str(raw["_SRC_FROM"]), name = str(raw["_SRC_NAME"]);
  const facts: SenderFacts = from || name
    ? { from, name, company: str(payload["source_company"]) }
    : { brokerText: str(payload["broker"]), company: str(payload["source_company"]) };
  const { brokerId, via } = resolveBroker(brokers, senderCandidates(facts));
  if (brokerId) {
    raw["BROKER_ENTITY_ID"] = brokerId;
    raw["_SENDER_KEY"] = `b:${brokerId}`;
    // which alias answered: stored on the listing (sender_key), so the link can be undone for exactly its rows
    raw["SENDER_KEY"] = via;
  } else {
    raw["_SENDER_KEY"] = provisionalSender(facts);
    raw["_SENDER_RAW"] = from ?? name ?? str(payload["broker"]) ?? str(payload["source_company"]);
    raw["SENDER_KEY"] = str(raw["_SENDER_KEY"]);
  }
}

export function dedupSummary(o: DedupOutcome): string {
  return `${o.minted} new order(s) · ${o.recirculated} recirculated (continue a live record) · ${o.collapsed} repeated in this batch · ${o.held} held as a possible duplicate`;
}

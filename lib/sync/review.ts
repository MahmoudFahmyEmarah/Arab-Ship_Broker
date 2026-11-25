// Manual Review — the two holds that had no way out (owner rulings, 25 Nov 2026).
//
//   • a sender no broker alias knows: its rows are staged under a provisional sender and the sender waits in
//     broker_sender_queue. Linking it to a broker re-keys its listings onto the broker (the database does that,
//     migration 20261125100000); this file only names the keys the screen shows and sends.
//   • a commodity name the catalogue does not know: a NEW row under it is held. Mapping the name (an alias of a
//     commodity already held, or a new commodity) relinks the live listings in the database; the rows still held
//     in open batches are released here, by asking the resolver again and re-validating them exactly as staging
//     would — nothing is classified in this file.
//
// Pure functions first (covered by scripts/sync-review-check.ts), then the one database helper.

import type { SupabaseClient } from "@supabase/supabase-js";
import { brokerTextKeys } from "./broker";
import { resolveCargoRows } from "./classify";
import { commodityKey, splitPackaging } from "./commodity";
import { fetchDedupSettings } from "./dedup";
import { classify, mapRow } from "./diff";
import { swapIdentityPart, withinWindow } from "./identity";
import { specById } from "./sheets";
import type { Cell, Flag, RawRow } from "./types";

const str = (v: unknown): string | null => (typeof v === "string" && v.trim() ? v.trim() : null);

/** The key a commodity NAME has inside a cargo identity ("N:<this>") — the one definition, shared with staging. */
export function commodityNameKey(raw: string | null | undefined): string {
  return commodityKey(splitPackaging(String(raw ?? "")).name);
}

/** The alias key of a broker's own name ("n:<name reduced to letters and digits>"), or null when it has none. */
export function brokerNameAlias(name: string | null | undefined): string | null {
  return brokerTextKeys(name).find((k) => k.startsWith("n:")) ?? null;
}

export { describeSenderKey } from "./sender-key";

/** The columns a mapping changes on a staged cargo row: what the resolver derives, and the identity built on it. */
export const RELEASE_COLUMNS = [
  "commodity_id", "commodity_name", "cargo_type", "commodity_category", "css_category", "is_grain_cargo",
  "packing", "asb_regime", "asb_code", "hazard_group", "packaging_type",
] as const;

/**
 * What a held row becomes once the resolver knows its commodity. `rawAfter` is the row's raw record AFTER
 * applyResolved wrote the resolver's answer onto it. Only the classification columns are taken from it — an
 * edit the reviewer made to any other field of the staged payload is kept — and the commodity part of the
 * row's identity moves from the name ("N:<key>") to the commodity ("C:<id>"), as it does on the live listings.
 * Pure. Returns null when the resolver still does not know the name.
 */
export function releasedRow(payload: RawRow, rawAfter: RawRow, nameKey: string): { payload: RawRow; raw: RawRow } | null {
  const spec = specById("cargo");
  const commodityId = str(rawAfter["COMMODITY_ID"]);
  if (!spec || rawAfter["_UNMAPPED"] !== false || !commodityId) return null;
  const mapped = mapRow(spec, rawAfter).payload;
  const next: RawRow = { ...payload };
  for (const col of RELEASE_COLUMNS) if (mapped[col] !== undefined) next[col] = mapped[col];
  // the row's OWN name part ("N:…"), as the database does for the live listings (fn_commodity_review_resolve):
  // a row found by its wording and one found by its key both end up naming the commodity. `nameKey` is the
  // fallback for a key that carries no name part of its own.
  const to = `C:${commodityId.toLowerCase()}`;
  const own = (k: string | null, pos: number): string | null => {
    const part = k ? k.split("|")[pos - 1] : undefined;
    return part && part.startsWith("N:") ? part : nameKey ? `N:${nameKey}` : null;
  };
  const raw: RawRow = { ...rawAfter };
  const key = swapIdentityPart(str(payload["identity_key"]), 4, own(str(payload["identity_key"]), 4), to);
  const near = swapIdentityPart(str(payload["identity_near"]), 2, own(str(payload["identity_near"]), 2), to);
  if (key) { next["identity_key"] = key; raw["IDENTITY_KEY"] = key; }
  if (near) { next["identity_near"] = near; raw["IDENTITY_NEAR"] = near; }
  return { payload: next, raw };
}

/** A held row the mapping of `rawName` could release: an uncommitted cargo row that carries the name unmapped. */
export function isHeldUnder(row: { payload: RawRow; raw: RawRow | null }, rawName: string): boolean {
  if ((row.raw ?? {})["_UNMAPPED"] !== true) return false;
  const mine = str(row.payload["commodity_name"]);
  if (!mine) return false;
  return mine.toLowerCase() === rawName.trim().toLowerCase() || (commodityNameKey(mine) !== "" && commodityNameKey(mine) === commodityNameKey(rawName));
}

export interface HeldRow { id: string; batch_id: string; business_key: string | null; classification: string | null; diff: unknown; payload: RawRow; raw: RawRow | null; flags: Flag[] | null; source: string | null }

const OPEN = ["draft", "gated", "gate_failed", "partial", "failed"];

/** The uncommitted cargo rows of open batches that are held under `rawName`. */
export async function findHeldRows(supabase: SupabaseClient, rawName: string): Promise<HeldRow[]> {
  const { data, error } = await supabase
    .from("sync_staged_row")
    .select("id, batch_id, business_key, classification, diff, payload, raw, flags, sync_batch!inner ( source, status )")
    .eq("sheet", "cargo").eq("committed", false).eq("raw->>_UNMAPPED", "true")
    .in("sync_batch.status", OPEN)
    .limit(2000);
  if (error) throw new Error(`the held rows could not be read (${error.message})`);
  const out: HeldRow[] = [];
  for (const r of (data ?? []) as unknown as (Omit<HeldRow, "source"> & { sync_batch: { source?: string } | { source?: string }[] | null })[]) {
    if (!isHeldUnder({ payload: r.payload ?? {}, raw: r.raw }, rawName)) continue;
    const b = Array.isArray(r.sync_batch) ? r.sync_batch[0] : r.sync_batch;
    out.push({ id: r.id, batch_id: r.batch_id, business_key: r.business_key, classification: r.classification, diff: r.diff ?? null, payload: r.payload ?? {}, raw: r.raw, flags: r.flags, source: b?.source ?? null });
  }
  return out;
}

export interface ReleaseOutcome { released: number; stillHeld: number; heldAsDuplicate: number; batches: string[] }

/**
 * Release the rows held under `rawName` after it was mapped: the resolver answers again, the row takes its
 * answer and its new identity, a live listing that already carries that identity inside the recirculation window
 * holds the row as a possible duplicate (Merge / Keep both — nothing is doubled silently), and the row is
 * validated and gated exactly as an edited staged row is. Each released row keeps what it was (`_HELD_BEFORE`) and
 * which mapping released it (`_RELEASED_BY`), so undoing that mapping holds it again exactly as it was
 * (fn_commodity_review_undo).
 */
export async function releaseHeldRows(supabase: SupabaseClient, rawName: string, queueId: string, nowIso = new Date().toISOString()): Promise<ReleaseOutcome> {
  const spec = specById("cargo");
  const rows = await findHeldRows(supabase, rawName);
  const out: ReleaseOutcome = { released: 0, stillHeld: 0, heldAsDuplicate: 0, batches: [] };
  if (!spec || rows.length === 0) return out;

  const clones = rows.map((r) => ({ ...(r.raw ?? {}) }) as RawRow);
  await resolveCargoRows(supabase, clones);
  const nameKey = commodityNameKey(rawName);
  const next = rows.map((r, i) => releasedRow(r.payload, clones[i], nameKey));

  // live listings that already carry one of the new identities
  const keys = [...new Set(next.map((n) => (n ? str(n.payload["identity_key"]) : null)).filter((k): k is string => !!k))];
  const liveByKey = new Map<string, { ref: string; last_seen: string | null }[]>();
  const settings = await fetchDedupSettings(supabase);
  for (let i = 0; i < keys.length; i += 200) {
    const { data, error } = await supabase.from("cargo_listings").select("ref, identity_key, last_seen_at, refreshed_at, created_at").in("identity_key", keys.slice(i, i + 200));
    if (error) throw new Error(`the live listings could not be read (${error.message})`);
    for (const l of (data ?? []) as { ref: string | null; identity_key: string; last_seen_at: string | null; refreshed_at: string | null; created_at: string | null }[]) {
      if (!l.ref) continue;
      (liveByKey.get(l.identity_key) ?? liveByKey.set(l.identity_key, []).get(l.identity_key)!).push({ ref: l.ref, last_seen: l.last_seen_at ?? l.refreshed_at ?? l.created_at });
    }
  }

  const batches = new Set<string>();
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i], n = next[i];
    if (!n) { out.stillHeld += 1; continue; }
    const { payload, raw } = n;
    const ref = str(payload[spec.keyColumn]);
    const twin = settings.holdNear && raw["_DUP_DECISION"] !== "keep"
      ? (liveByKey.get(str(payload["identity_key"]) ?? "") ?? []).find((l) => l.ref !== ref && withinWindow(l.last_seen, nowIso, settings.windowDays))
      : undefined;
    if (twin) { raw["_DUP_OF"] = twin.ref; raw["_DUP_WHERE"] = "live"; raw["_DUP_KIND"] = "same"; out.heldAsDuplicate += 1; }
    raw["_RELEASED_BY"] = queueId;
    (raw as Record<string, unknown>)["_HELD_BEFORE"] = { payload: row.payload, raw: row.raw, flags: row.flags ?? [], diff: row.diff ?? null, classification: row.classification ?? "invalid" };

    // the same validation as staging: key → classify against live → required → the sheet's own checks
    const flags: Flag[] = [];
    let classification = "invalid";
    let diff: unknown = null;
    if (!ref) {
      flags.push({ level: "error", field: spec.keyColumn, msg: `missing ${spec.keyColumn} — cannot sync without a business key` });
    } else {
      const { data: existing } = await supabase.from(spec.targetTable).select("*").eq(spec.keyColumn, ref).maybeSingle();
      const res = classify(payload, (existing ?? undefined) as Record<string, Cell> | undefined);
      classification = res.classification;
      diff = res.diff;
      if (classification === "new") {
        for (const col of spec.columns) {
          if (col.required && (payload[col.column] == null || payload[col.column] === ""))
            flags.push({ level: "error", field: col.column, msg: `${col.column} is required for a new row` });
        }
      }
      flags.push(...(spec.validate?.(payload, raw) ?? []));
      // staging's port-registry check is not part of the sheet's own validation: keep what it found
      flags.push(...(row.flags ?? []).filter((f) => f.level === "error" && /^port code /.test(f.msg)));
      if (flags.some((f) => f.level === "error")) classification = "invalid";
    }
    const { error: uErr } = await supabase.from("sync_staged_row").update({ payload, raw, flags, diff, classification }).eq("id", row.id);
    if (uErr) throw new Error(`a held row could not be released (${uErr.message})`);
    const { error: gErr } = await supabase.rpc("fn_dq_gate_batch", { p_batch_id: row.batch_id, p_channel: row.source === "upload" ? "sync" : "pipeline", p_actor: "commodity mapped", p_row_id: row.id });
    if (gErr) console.error("[data-sync] gate re-check:", gErr.message);
    if (!twin) out.released += 1;
    batches.add(row.batch_id);
  }
  out.batches = [...batches];
  return out;
}

export interface StagedRef { id: string; batch_id: string; source: string | null }

/**
 * Run the data-quality gate again on staged rows whose payload a re-key changed (a link, an unlink, a merge):
 * the commit refuses a row whose payload differs from the one the gate judged. Returns how many rows it could
 * NOT re-check — those stay refused by the commit until the gate is run on their batch, which is the safe side.
 */
export async function regateStagedRows(supabase: SupabaseClient, rows: StagedRef[], actor: string): Promise<{ rechecked: number; failed: number }> {
  let rechecked = 0, failed = 0;
  for (const r of rows) {
    const { error } = await supabase.rpc("fn_dq_gate_batch", { p_batch_id: r.batch_id, p_channel: r.source === "upload" ? "sync" : "pipeline", p_actor: actor, p_row_id: r.id });
    if (error) { failed += 1; console.error("[data-sync] gate re-check:", error.message); } else rechecked += 1;
  }
  return { rechecked, failed };
}

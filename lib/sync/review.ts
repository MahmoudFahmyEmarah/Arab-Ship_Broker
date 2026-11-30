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
import type { Cell, Flag, RawRow, SheetSpec } from "./types";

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

/**
 * The same validation as staging, for a staged cargo row whose payload was rewritten after staging (a release,
 * a re-classification): key → classify against the live listing AND against what the same source said at its
 * last committed sync → required fields → the sheet's own checks. The baseline matters: without it a cell the
 * workbook has not changed, but an admin has since edited in the database, would turn the row into an update
 * and the commit would write the workbook's old value over the edit (owner ruling, 9 Sep 2026 — see classify()).
 * Staging's port-registry check is not part of the sheet's own validation, so what it found is kept.
 */
async function judgeStagedRow(supabase: SupabaseClient, spec: SheetSpec, payload: RawRow, raw: RawRow, before: Flag[] | null, sourceKind: string | null): Promise<{ flags: Flag[]; classification: string; diff: unknown }> {
  const flags: Flag[] = [];
  let classification = "invalid";
  let diff: unknown = null;
  const ref = str(payload[spec.keyColumn]);
  if (!ref) {
    flags.push({ level: "error", field: spec.keyColumn, msg: `missing ${spec.keyColumn} — cannot sync without a business key` });
    return { flags, classification, diff };
  }
  const { data: existing } = await supabase.from(spec.targetTable).select("*").eq(spec.keyColumn, ref).maybeSingle();
  let previous: RawRow | null = null;
  if (existing && sourceKind) {
    const { data: prev, error: pErr } = await supabase.rpc("fn_sync_previous_payloads", { p_table: spec.targetTable, p_source: sourceKind, p_keys: [ref] });
    if (pErr) throw new Error(`the previous sync of ${ref} could not be read (${pErr.message})`);
    previous = ((prev ?? []) as { business_key: string; payload: RawRow }[])[0]?.payload ?? null;
  }
  const res = classify(payload, (existing ?? undefined) as Record<string, Cell> | undefined, previous);
  classification = res.classification;
  diff = res.diff;
  if (res.kept.length)
    flags.push({ level: "info", msg: `kept the database value for ${res.kept.join(", ")} — the workbook did not change ${res.kept.length === 1 ? "this cell" : "these cells"} since its last sync` });
  if (classification === "new") {
    for (const col of spec.columns) {
      if (col.required && (payload[col.column] == null || payload[col.column] === ""))
        flags.push({ level: "error", field: col.column, msg: `${col.column} is required for a new row` });
    }
  }
  flags.push(...(spec.validate?.(payload, raw) ?? []));
  flags.push(...(before ?? []).filter((f) => f.level === "error" && /^port code /.test(f.msg)));
  if (flags.some((f) => f.level === "error")) classification = "invalid";
  // A row the reviewer parked as a duplicate of another ("merged into …": class 'unchanged', never committed)
  // stays parked. Re-validating it must not bring it back — only its own Restore does — or the duplicate the
  // reviewer merged away would be committed after all.
  const parked = (before ?? []).filter((f) => f.msg.startsWith("merged into"));
  if (parked.length) return { flags: [...flags, ...parked], classification: "unchanged", diff };
  return { flags, classification, diff };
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

    const { flags, classification, diff } = await judgeStagedRow(supabase, spec, payload, raw, row.flags, row.source);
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

/**
 * A staged row's raw record with what the RESOLVER wrote taken out again, so that asking the resolver a second
 * time is not answered with its own first answer. The packing it derived (PACKING) always goes — the evidence a
 * source stated lives in PACKAGING. The cargo type goes unless the resolver had kept the stated one, which it
 * does only when the tables could not decide (VERIFY_PACKING, MULTI_PARCEL) or did not know the name (UNMAPPED) —
 * the rule fn_cl_stated_cargo_type applies to a live listing. Pure; the row is not mutated.
 */
export function evidenceOnly(raw: RawRow): RawRow {
  if (raw["_RESOLVED"] !== true) return { ...raw };
  const next: RawRow = { ...raw };
  delete next["PACKING"];
  const flags = String(raw["_RESOLVE_FLAGS"] ?? "").split(",").map((f) => f.trim());
  if (!flags.some((f) => f === "VERIFY_PACKING" || f === "MULTI_PARCEL" || f === "UNMAPPED")) {
    delete next["CARGO_TYPE"];
    delete next["TYPE"];
  }
  return next;
}

/**
 * What the resolver is asked about a staged cargo row after a rule change. The PAYLOAD is what the reviewer
 * sees, edits and commits (editStagedRow writes the payload only), so the commodity, the packing wording and a
 * cargo type the reviewer set by hand are taken from it; the raw record supplies the rest and may be missing
 * altogether (a row held again by a revert has none). A cargo type counts as evidence when the source or the
 * reviewer stated it: the row was never resolved, the resolver had kept it (see evidenceOnly), or the payload no
 * longer says what the resolver answered. Pure.
 */
export function resolverEvidence(payload: RawRow, raw: RawRow | null): RawRow {
  const src = raw ?? {};
  const ask = evidenceOnly(src);
  const id = str(payload["commodity_id"]), name = str(payload["commodity_name"]), wording = str(payload["packaging_type"]), type = str(payload["cargo_type"]);
  if (id) ask["COMMODITY_ID"] = id; else delete ask["COMMODITY_ID"];
  if (name) { ask["COMMODITY"] = name; delete ask["COMMODITY_NAME"]; }
  delete ask["PACKAGING_TYPE"];
  if (wording) ask["PACKAGING"] = wording; else delete ask["PACKAGING"];
  const answered = src["_RESOLVED"] === true ? str(src["CARGO_TYPE"]) : null;
  const kept = ask["CARGO_TYPE"] !== undefined || ask["TYPE"] !== undefined;
  delete ask["TYPE"];
  if (type && (src["_RESOLVED"] !== true || kept || type !== answered)) ask["CARGO_TYPE"] = type; else delete ask["CARGO_TYPE"];
  return ask;
}

/** What the resolver writes on a raw cargo row (applyResolved) — the only keys a re-classification changes in it. */
const RESOLVER_KEYS = ["PACKING", "ASB_REGIME", "ASB_CODE", "HAZARD_GROUP", "_RESOLVED", "_RESOLVE_FLAGS", "COMMODITY_ID", "COMMODITY", "CARGO_TYPE", "COMMODITY_CATEGORY", "CSS_CATEGORY", "_IS_GRAIN", "_UNMAPPED"] as const;
/** Resolver columns that a new answer can leave EMPTY (a commodity moved out of CSS has no CSS category any more). */
const CLEARABLE = ["css_category", "hazard_group", "commodity_category", "asb_code", "packing"] as const;

/**
 * What a rule change makes of a staged cargo row. `asked` is the evidence AFTER the resolver wrote its answer
 * onto it. The payload takes the resolver's columns — one the new answer leaves empty is removed, not kept from
 * the old rule — and nothing else; the stored raw record takes the resolver's keys and keeps everything the
 * source wrote. Pure. Null when the resolver does not know the commodity or nothing changes.
 */
export function reclassifiedRow(payload: RawRow, raw: RawRow | null, asked: RawRow): { payload: RawRow; raw: RawRow } | null {
  const spec = specById("cargo");
  if (!spec || asked["_UNMAPPED"] !== false) return null;
  const mapped = mapRow(spec, asked).payload;
  const next: RawRow = { ...payload };
  let changed = false;
  for (const col of RELEASE_COLUMNS) {
    if (mapped[col] === undefined) {
      if ((CLEARABLE as readonly string[]).includes(col) && next[col] != null && next[col] !== "") { delete next[col]; changed = true; }
      continue;
    }
    if (JSON.stringify(mapped[col] ?? null) === JSON.stringify(payload[col] ?? null)) continue;
    next[col] = mapped[col];
    changed = true;
  }
  if (!changed) return null;
  const stored: RawRow = { ...(raw ?? {}) };
  for (const k of RESOLVER_KEYS) if (asked[k] !== undefined) stored[k] = asked[k];
  return { payload: next, raw: stored };
}

/** The uncommitted cargo rows of open batches that carry one of these commodities — what a rule change must revisit. */
export async function findStagedRowsOf(supabase: SupabaseClient, commodityIds: string[]): Promise<StagedRef[]> {
  if (commodityIds.length === 0) return [];
  const { data, error } = await supabase
    .from("sync_staged_row")
    .select("id, batch_id, sync_batch!inner ( source, status )")
    .eq("sheet", "cargo").eq("committed", false).in("payload->>commodity_id", commodityIds)
    .in("sync_batch.status", OPEN)
    .limit(5000);
  if (error) throw new Error(`the rows of open batches could not be read (${error.message})`);
  return ((data ?? []) as unknown as { id: string; batch_id: string; sync_batch: { source?: string } | { source?: string }[] | null }[]).map((r) => {
    const b = Array.isArray(r.sync_batch) ? r.sync_batch[0] : r.sync_batch;
    return { id: r.id, batch_id: r.batch_id, source: b?.source ?? null };
  });
}

export interface ReclassifyOutcome {
  rows: number; changed: number;
  /** rows the gate could not judge again, and rows that could not be brought to the new rule at all */
  notRechecked: number; failed: number; firstError: string | null;
}

type StagedSnapshot = { id: string; batch_id: string; payload: RawRow; raw: RawRow | null; flags: Flag[] | null; committed?: boolean };
const sameJson = (a: unknown, b: unknown) => JSON.stringify(a ?? null) === JSON.stringify(b ?? null);

/**
 * After a rule change (an edit, a merge, a revert): the uncommitted cargo rows of open batches that carry the
 * commodity were classified under the OLD rule when they were staged, and their commit would write that answer
 * back — the listing trigger reads a new listing's cargo type as what the source stated. Each row is asked of
 * the resolver again (resolverEvidence), takes the new answer, is validated as staging would and is judged by
 * the gate again. `refs` is what the database function returned (`staged`), or findStagedRowsOf.
 *
 * Nothing is left committable on the old rule: the gate's mark is taken off EVERY row first (the commit refuses
 * a row the gate has not judged as it stands), and a row gets it back only by being re-classified and re-gated
 * here. One row that fails does not stop the others; it is counted, and the same call can be made again.
 * A row a reviewer changed while this ran is asked again on what it says now, never overwritten from a stale read.
 */
export async function reclassifyStagedRows(supabase: SupabaseClient, refs: StagedRef[], actor: string): Promise<ReclassifyOutcome> {
  const spec = specById("cargo");
  const out: ReclassifyOutcome = { rows: refs.length, changed: 0, notRechecked: 0, failed: 0, firstError: null };
  if (!spec || refs.length === 0) return out;
  const source = new Map(refs.map((r) => [r.id, r.source]));
  const ids = refs.map((r) => r.id);
  const rows: StagedSnapshot[] = [];
  for (let i = 0; i < ids.length; i += 200) {
    const part = ids.slice(i, i + 200);
    const { error: hErr } = await supabase.from("sync_staged_row").update({ gate_payload_hash: null }).in("id", part).eq("committed", false);
    if (hErr) throw new Error(`the rows of open batches could not be held back from the commit (${hErr.message})`);
    const { data, error } = await supabase.from("sync_staged_row").select("id, batch_id, payload, raw, flags").in("id", part).eq("committed", false);
    if (error) throw new Error(`the rows of open batches could not be read (${error.message})`);
    rows.push(...((data ?? []) as unknown as StagedSnapshot[]));
  }
  const asked = rows.map((r) => resolverEvidence(r.payload ?? {}, r.raw));
  if (asked.length) await resolveCargoRows(supabase, asked);

  for (let i = 0; i < rows.length; i += 1) {
    const kind = source.get(rows[i].id) ?? null;
    try {
      let row = rows[i], ask = asked[i];
      const { data: now, error: nErr } = await supabase.from("sync_staged_row").select("id, batch_id, payload, raw, flags, committed").eq("id", row.id).maybeSingle();
      if (nErr) throw new Error(nErr.message);
      const fresh = now as unknown as StagedSnapshot | null;
      if (!fresh || fresh.committed) continue;
      if (!sameJson(fresh.payload, row.payload) || !sameJson(fresh.raw, row.raw)) {
        row = fresh;
        ask = resolverEvidence(row.payload ?? {}, row.raw);
        await resolveCargoRows(supabase, [ask]);
      }
      const next = reclassifiedRow(row.payload ?? {}, row.raw, ask);
      if (next) {
        const j = await judgeStagedRow(supabase, spec, next.payload, next.raw, row.flags, kind);
        const { data: done, error: uErr } = await supabase.from("sync_staged_row")
          .update({ payload: next.payload, raw: next.raw, flags: j.flags, diff: j.diff, classification: j.classification })
          .eq("id", row.id).eq("committed", false).select("id");
        if (uErr) throw new Error(uErr.message);
        if ((done ?? []).length) out.changed += 1;
      }
      // judged again either way: its mark was taken off above, and a merge has already rewritten its payload
      const g = await regateStagedRows(supabase, [{ id: row.id, batch_id: row.batch_id, source: kind }], actor);
      out.notRechecked += g.failed;
    } catch (e) {
      out.failed += 1;
      out.firstError ??= e instanceof Error ? e.message : "a row of an open batch could not be re-classified";
    }
  }
  return out;
}

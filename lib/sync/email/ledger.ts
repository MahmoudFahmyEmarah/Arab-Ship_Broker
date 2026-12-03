// The message ledger — a source message is read by the model ONCE.
//
// Before 24 Nov 2026 nothing remembered which mail had been classified: a backfill, a cut run or a second click
// sent the same messages to the model again (115 of 190 were read more than once, some eight times), each read
// could come back worded differently, and each wording minted its own reference. The ledger keeps, per message,
// the extraction the model returned and the batch it was staged into, so on a later read the message is
//   · SKIPPED   while its rows sit in an open batch or are committed — nothing to do, and no model call;
//   · RESTAGED  from the stored extraction when its batch failed or was undone — again no model call;
//   · CLASSIFIED only when it is new, or the admin ticked "re-extract" (a new prompt or model).
// Owner ruling, 24 Nov 2026: processed mail is skipped. Everything here fails OPEN: a ledger that cannot be read
// or written never stops a sync, it only costs the model call it would have saved.

import { createHash } from "node:crypto";
import type { SupabaseClient } from "@supabase/supabase-js";
import type { CargoRecord, EmailMsg, EmailSource, VesselRecord } from "./types";

/** Bump when the prompt or the extraction schema changes in a way that makes stored extractions stale. Recorded
 *  with every ledger row; a change never re-reads mail by itself — that takes the explicit re-extract switch. */
export const EXTRACTOR_VERSION = "2026-11-24.1";

export type LedgerDecision = "classify" | "skip" | "restage";

export interface LedgerEntry {
  message_key: string;
  extraction: { cargo?: CargoRecord[]; vessels?: VesselRecord[] } | null;
  cargo_count: number;
  vessel_count: number;
  last_batch_id: string | null;
  /** status of last_batch_id, or null when the batch is gone or was never set */
  batch_status: string | null;
}

/** Statuses in which a batch still holds the message's rows: under review, being committed, or committed. */
const HOLDING = new Set(["draft", "gated", "gate_failed", "committing", "committed", "partial"]);

/** The stable identity of a message: its RFC Message-ID, else a hash of what it says. Never the IMAP UID, which
 *  changes when the folder's UIDVALIDITY does. */
export function messageKey(e: Pick<EmailMsg, "from" | "subject" | "date" | "text"> & { messageId?: string | null }): string {
  const mid = (e.messageId ?? "").trim().replace(/^<|>$/g, "").toLowerCase();
  if (mid) return `mid:${mid}`;
  return `sha:${contentSha(e)}`;
}

export function contentSha(e: Pick<EmailMsg, "from" | "subject" | "date" | "text">): string {
  return createHash("sha1").update([e.from, e.subject, e.date ?? "", e.text].join("\u0000")).digest("hex");
}

/** What to do with one fetched message. Pure. */
export function ledgerDecision(entry: LedgerEntry | null | undefined, opts: { reextract?: boolean; skipProcessed?: boolean } = {}): LedgerDecision {
  if (!entry || opts.reextract || opts.skipProcessed === false) return "classify";
  // it was read and held nothing: reading it again finds nothing again
  if ((entry.cargo_count ?? 0) + (entry.vessel_count ?? 0) === 0) return "skip";
  if (entry.batch_status && HOLDING.has(entry.batch_status)) return "skip";
  // failed, undone, deleted, or classified but never staged: the records are owed to a batch
  return "restage";
}

export interface LedgerPlan {
  /** messages the model must read */
  toClassify: EmailMsg[];
  skipped: number;
  /** records of restaged messages, with their source re-attached */
  restagedCargo: CargoRecord[];
  restagedVessels: VesselRecord[];
  restaged: number;
  /** message key of every fetched message, by EmailMsg.id */
  keyById: Map<string, string>;
}

const srcOf = (e: EmailMsg): EmailSource => ({ from: e.from, subject: e.subject, date: e.date, text: e.text.slice(0, 4000), msgId: e.id });

/** Split a fetched page into what is read by the model, what is skipped and what is staged from the ledger. Pure. */
export function planPage(emails: EmailMsg[], ledger: Map<string, LedgerEntry>, opts: { reextract?: boolean; skipProcessed?: boolean } = {}): LedgerPlan {
  const plan: LedgerPlan = { toClassify: [], skipped: 0, restagedCargo: [], restagedVessels: [], restaged: 0, keyById: new Map() };
  for (const e of emails) {
    const key = messageKey(e);
    plan.keyById.set(e.id, key);
    const d = ledgerDecision(ledger.get(key), opts);
    if (d === "classify") { plan.toClassify.push(e); continue; }
    if (d === "skip") { plan.skipped += 1; continue; }
    const ex = ledger.get(key)?.extraction ?? {};
    plan.restagedCargo.push(...(ex.cargo ?? []).map((c) => ({ ...c, __src: srcOf(e) })));
    plan.restagedVessels.push(...(ex.vessels ?? []).map((v) => ({ ...v, __src: srcOf(e) })));
    plan.restaged += 1;
  }
  return plan;
}

/** The EmailMsg.id a record came from: its source id without the long-digest part suffix ("1234#p2" → "1234"). */
export const baseMsgId = (id: string | null | undefined): string => String(id ?? "").split("#")[0];

/** Group what the model returned by the message it came from, ready for fn_sync_ledger_record. A message that
 *  returned nothing is recorded too — that is what lets the next read skip it. Pure. */
export function ledgerRows(
  classified: EmailMsg[],
  cargo: CargoRecord[],
  vessels: VesselRecord[],
  keyById: Map<string, string>,
  mailbox: string,
): Record<string, unknown>[] {
  const strip = <T extends { __src?: EmailSource }>(r: T): Omit<T, "__src"> => { const { __src: _src, ...rest } = r; void _src; return rest; };
  const byId = new Map<string, { cargo: unknown[]; vessels: unknown[] }>();
  for (const e of classified) byId.set(e.id, { cargo: [], vessels: [] });
  for (const c of cargo) byId.get(baseMsgId(c.__src?.msgId))?.cargo.push(strip(c));
  for (const v of vessels) byId.get(baseMsgId(v.__src?.msgId))?.vessels.push(strip(v));
  return classified.flatMap((e) => {
    const key = keyById.get(e.id);
    if (!key) return [];
    return [{
      message_key: key, mailbox, sender: e.from, subject: e.subject, received_at: e.receivedAt ?? e.date ?? "",
      content_sha: contentSha(e), extractor_version: EXTRACTOR_VERSION, extraction: byId.get(e.id) ?? { cargo: [], vessels: [] },
    }];
  });
}

// ── database side — every call fails open ───────────────────────────────────

export async function loadLedger(supabase: SupabaseClient, keys: string[], onLog?: (m: string) => void): Promise<Map<string, LedgerEntry>> {
  const out = new Map<string, LedgerEntry>();
  if (keys.length === 0) return out;
  try {
    const { data, error } = await supabase
      .from("sync_email_message")
      .select("message_key, extraction, cargo_count, vessel_count, last_batch_id")
      .in("message_key", keys);
    if (error) throw new Error(error.message);
    const rows = (data ?? []) as Omit<LedgerEntry, "batch_status">[];
    const batchIds = Array.from(new Set(rows.map((r) => r.last_batch_id).filter((b): b is string => !!b)));
    const status = new Map<string, string>();
    if (batchIds.length) {
      const { data: b, error: bErr } = await supabase.from("sync_batch").select("id, status").in("id", batchIds);
      if (bErr) throw new Error(bErr.message);
      for (const r of (b ?? []) as { id: string; status: string }[]) status.set(r.id, r.status);
    }
    for (const r of rows) out.set(r.message_key, { ...r, batch_status: r.last_batch_id ? status.get(r.last_batch_id) ?? null : null });
  } catch (e) {
    onLog?.(`message ledger unreadable (${e instanceof Error ? e.message : String(e)}) — every message on this page is read by the model`);
    return new Map();
  }
  return out;
}

export async function recordExtractions(supabase: SupabaseClient, rows: Record<string, unknown>[], onLog?: (m: string) => void): Promise<void> {
  if (rows.length === 0) return;
  try {
    const { error } = await supabase.rpc("fn_sync_ledger_record", { p_rows: rows });
    if (error) throw new Error(error.message);
  } catch (e) {
    onLog?.(`message ledger not updated (${e instanceof Error ? e.message : String(e)}) — these messages may be read again by a later run`);
  }
}

export async function markLedgerBatch(supabase: SupabaseClient, keys: string[], batchId: string | null, onLog?: (m: string) => void): Promise<void> {
  if (keys.length === 0 || !batchId) return;
  try {
    const { error } = await supabase.rpc("fn_sync_ledger_mark_batch", { p_keys: keys, p_batch_id: batchId });
    if (error) throw new Error(error.message);
  } catch (e) {
    onLog?.(`message ledger not tied to the batch (${e instanceof Error ? e.message : String(e)})`);
  }
}

export async function skipProcessedSetting(supabase: SupabaseClient): Promise<boolean> {
  try {
    const { data, error } = await supabase.from("sync_dedup_settings").select("skip_processed_mail").maybeSingle();
    if (error || !data) return true;
    return (data as { skip_processed_mail?: boolean }).skip_processed_mail !== false;
  } catch {
    return true;
  }
}

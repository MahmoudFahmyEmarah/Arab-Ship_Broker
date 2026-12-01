// The scheduled inbox sync publishes its clean cargo rows by itself (owner ruling, 30 Nov 2026).
//
// A scheduled run used to end at "staged": nothing reached the live tables — or the landing page's counts —
// until a person opened Review and committed. Now, when the schedule's switch is on, the cron route hands every
// batch to fn_sync_commit_clean (migration 20261130100000) AS SOON AS IT IS STAGED — a run stages one batch per
// page, and duplicate control compares a page against the live listings, so the next page must see what this
// one published. The function commits through the ONE commit path (commit_sync_batch: its locks, before-images,
// port and gate checks, audit rows) exactly the cargo rows that are clean: new or updated, and judged ok by the
// data-quality gate as they stand. Left for Review: a row held for a decision (a possible duplicate, a new
// listing under an unknown commodity, an unknown port), a row the gate blocked or has not judged, a row whose
// live listing an administrator rejected or flagged, and every vessel row. A row the live table refuses is
// marked with the reason and does not hold the others back. A sync started by hand never comes through here.
//
// Nothing here decides what is clean; the database does. This file calls it inside the time the route has left
// and says truthfully what happened. A batch it could not finish (an error, a lock wait, out of time, a gate
// that did not run) is marked on sync_batch.publish_pending_since, and every later wake tries it again.

import type { SupabaseClient } from "@supabase/supabase-js";

export type PublishState = "published" | "nothing_clean" | "refused" | "not_gated" | "closed" | "error" | "out_of_time";

export interface AutoCommitBatch {
  batchId: string;
  state: PublishState;
  /** rows published now */
  inserted: number; updated: number;
  /** left for Review: held for a decision · not judged ok by the gate as they stand · turned down live by an administrator · rows of other tables (vessels) */
  held: number; notJudged: number; rejectedLive: number; otherSheets: number;
  /** clean rows the live table refused, each marked on the row */
  refused: { key: string | null; error: string }[];
  /** the batch's state afterwards (committed / partial / gated …), when the database said */
  status: string | null;
  /** owed: the publisher did not get an answer it can stand on, and a later wake tries again */
  pending: boolean;
  error: string | null;
}

export interface AutoCommitOutcome {
  batches: AutoCommitBatch[];
  inserted: number; updated: number; held: number; notJudged: number; rejectedLive: number; otherSheets: number; refused: number;
  /** batches still owed (see AutoCommitBatch.pending) */
  failed: number;
  ok: boolean;
}

const num = (v: unknown): number => (Number.isFinite(Number(v)) ? Number(v) : 0);
const STATES: readonly PublishState[] = ["published", "nothing_clean", "refused", "not_gated", "closed"];
/** How long a batch stays owed before the publisher stops trying (a person has it in Review by then). */
export const PENDING_DAYS = 7;

export const emptyOutcome = (): AutoCommitOutcome => ({ batches: [], inserted: 0, updated: 0, held: 0, notJudged: 0, rejectedLive: 0, otherSheets: 0, refused: 0, failed: 0, ok: true });

/** Fold one batch's result into a running total (a run publishes page by page). */
export function addBatch(total: AutoCommitOutcome, b: AutoCommitBatch): AutoCommitOutcome {
  total.batches.push(b);
  total.inserted += b.inserted; total.updated += b.updated; total.held += b.held; total.notJudged += b.notJudged;
  total.rejectedLive += b.rejectedLive; total.otherSheets += b.otherSheets; total.refused += b.refused.length;
  if (b.pending) total.failed += 1;
  total.ok = total.failed === 0;
  return total;
}

/**
 * Publish the clean cargo rows of one batch. Never throws. `deadline` (epoch ms) is the last moment a commit may
 * START — the route must still write its job row, the schedule and the audit after it.
 */
export async function autoCommitBatch(supabase: SupabaseClient, batchId: string, deadline: number | null = null, now: () => number = Date.now): Promise<AutoCommitBatch> {
  const b: AutoCommitBatch = { batchId, state: "error", inserted: 0, updated: 0, held: 0, notJudged: 0, rejectedLive: 0, otherSheets: 0, refused: [], status: null, pending: true, error: null };
  if (deadline !== null && now() >= deadline) {
    b.state = "out_of_time";
    b.error = "out of time — the batch stays staged and is tried again at the next wake";
  } else {
    try {
      const { data, error } = await supabase.rpc("fn_sync_commit_clean", { p_batch_id: batchId });
      if (error) throw new Error(error.message);
      const r = (data ?? {}) as Record<string, unknown>;
      const state = r["state"] as PublishState;
      if (!STATES.includes(state)) throw new Error("the publisher gave no answer");
      b.state = state;
      b.inserted = num(r["inserted"]); b.updated = num(r["updated"]); b.held = num(r["held"]); b.notJudged = num(r["not_judged"]);
      b.rejectedLive = num(r["rejected_live"]); b.otherSheets = num(r["other_sheets"]);
      b.refused = Array.isArray(r["refused"]) ? (r["refused"] as { key?: string | null; error?: string }[]).map((x) => ({ key: x.key ?? null, error: String(x.error ?? "") })) : [];
      b.status = typeof r["status"] === "string" ? (r["status"] as string) : null;
      // the gate did not run on the batch: nothing may be published, and nothing was — still owed, for the wake
      // after someone runs the gate in Review
      b.pending = state === "not_gated";
      if (b.pending) b.error = `the data-quality gate has not run on this batch (${b.status ?? "not gated"}) — nothing was published`;
    } catch (e) {
      b.state = "error";
      b.error = e instanceof Error ? e.message : "the batch could not be committed";
    }
  }
  // the mark: owed, or settled. Its own failure is not allowed to change what is reported about the publish.
  try {
    if (b.pending) await supabase.from("sync_batch").update({ publish_pending_since: new Date(now()).toISOString() }).eq("id", batchId).is("publish_pending_since", null);
    else await supabase.from("sync_batch").update({ publish_pending_since: null }).eq("id", batchId).not("publish_pending_since", "is", null);
  } catch { /* the audit row carries the outcome */ }
  return b;
}

/** Publish several batches in order (the batches a wake still owes). One that fails does not stop the others. */
export async function autoCommitBatches(supabase: SupabaseClient, batchIds: string[], deadline: number | null = null, now: () => number = Date.now): Promise<AutoCommitOutcome> {
  const out = emptyOutcome();
  for (const batchId of [...new Set(batchIds)]) addBatch(out, await autoCommitBatch(supabase, batchId, deadline, now));
  return out;
}

/** The batches an earlier wake could not finish publishing, oldest first. Throws when they cannot be read. */
export async function pendingPublishes(supabase: SupabaseClient, now: () => number = Date.now): Promise<string[]> {
  const since = new Date(now() - PENDING_DAYS * 86_400_000).toISOString();
  const { data, error } = await supabase.from("sync_batch").select("id").not("publish_pending_since", "is", null).gte("publish_pending_since", since).order("publish_pending_since", { ascending: true }).limit(20);
  if (error) throw new Error(`the batches still to publish could not be read (${error.message})`);
  return ((data ?? []) as { id: string }[]).map((r) => r.id);
}

/** One sentence for the audit trail and the job's record. */
export function describeAutoCommit(o: AutoCommitOutcome): string {
  if (o.batches.length === 0) return "nothing to publish";
  const owed = o.batches.filter((b) => b.pending);
  const parts = [
    `${o.inserted} listing(s) added · ${o.updated} updated on the site`,
    o.held ? `${o.held} row(s) held for a decision in Review` : "",
    o.notJudged ? `${o.notJudged} row(s) not judged by the gate, left for Review` : "",
    o.rejectedLive ? `${o.rejectedLive} row(s) left alone because an administrator rejected or flagged the listing` : "",
    o.otherSheets ? `${o.otherSheets} vessel row(s) left for a reviewer` : "",
    o.refused ? `${o.refused} row(s) refused by the live table and marked in Review` : "",
    owed.length ? `${owed.length} batch(es) NOT published yet, tried again at the next wake (${owed.map((b) => b.error).filter(Boolean).slice(0, 2).join("; ")})` : "",
  ].filter(Boolean);
  return `published ${parts.join("; ")}`;
}

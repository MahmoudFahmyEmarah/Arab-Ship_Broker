// Orchestrates an email sync end-to-end and streams progress events:
//   settings → decrypt → (IMAP fetch | pasted sample) → LangGraph classify each
//   → records → ParsedSheet[] → stageBatch → a review batch.
// Reuses the exact staging/diff pipeline; the result is a normal sync_batch the
// Review UI opens like any upload.

import type { SupabaseClient } from "@supabase/supabase-js";
import { stageBatch } from "../stage";
import { EmailLlmSource } from "../email-source";
import { checkpointAfterPage, claimSyncRun, getEmailCheckpoint, releaseSyncRun, setEmailCheckpoint } from "../state";
import { buildClassifierGraph } from "./graph";
import { LangChainClassifier } from "./classifier";
import { getActiveModel } from "./llm";
import { UsageMeter, aiBudgetToday, meterUsage } from "./usage";
import { fetchCirculars, imapPageSize } from "./imap";
import { recordsToSheets } from "./to-rows";
import { SPLIT_CALL_BUDGET, classifyWithSplit, createLimiter, createModelCallCircuit, deadlineOnlyFailure, isSyncDeadline, isUnreadableReply, runAbortableCall } from "./batch-split";
import type { ModelCallCircuit } from "./batch-split";
import type { CargoRecord, EmailMsg, SyncEvent, SyncStepKey, SyncStepState, VesselRecord } from "./types";
import { identityFromRecord } from "../identity";
import { dedupSummary } from "../dedup";
import { ledgerRows, loadLedger, markLedgerBatch, messageKey, planPage, recordExtractions, skipProcessedSetting } from "./ledger";

type Emit = (e: SyncEvent) => void;
const step = (emit: Emit, key: SyncStepKey, state: SyncStepState, detail?: string) => emit({ type: "step", key, state, detail });

const CONCURRENCY = 5;             // batches classified in parallel
const RETRIES = 2;                 // attempts per batch
const BATCH_TIMEOUT_MS = 90_000;   // hard cap per batch call (stalled requests never reject)
const MAX_BATCH_EMAILS = 10;       // emails per LLM call (output-token safety)
const MAX_BATCH_CHARS = 120_000;   // ~30k input tokens per call, well under model limits
// A page after the first starts only while the time left covers what this run's slowest page took (fetch through
// classification) with a margin, and never with less than the floor. A page begun with ~40 s left was cut at the
// deadline, its paid calls thrown away, and the run reported FAILED although the pages before it were staged and the
// checkpoint had moved (owner, 12 Nov 2026). Measured, not fixed: one full call (90 s) does not cover a page that
// needs a second wave, a retry or a split, and a fixed window stops fast pages early (B2O-130 P2-2).
export const PAGE_START_FLOOR_MS = 60_000;
export function pageStartNeedMs(slowestPageMs: number): number {
  return Math.max(PAGE_START_FLOOR_MS, Math.ceil(slowestPageMs * 1.25) + 10_000);
}

// Long digests (many circulars stacked in one email) used to be TRUNCATED at
// the classifier's per-email cap — every order past the cut was silently lost.
// Instead, split a long email into overlapping parts BEFORE batching; each part
// is classified in full and the overlap plus downstream dedup (provisional-ref
// hash for cargo, composite key for vessels) collapses anything extracted twice.
const PART_CHARS = 8_000;          // max chars per part (classifier cap is 8,800)
const PART_OVERLAP = 600;          // re-shown at each cut so no order is split blind
const MAX_PARTS = 6;               // hard cost bound (~48k chars ≈ any real digest)

export function splitLongEmail(e: EmailMsg): EmailMsg[] {
  if (e.text.length <= PART_CHARS) return [e];
  const parts: EmailMsg[] = [];
  let start = 0;
  while (start < e.text.length && parts.length < MAX_PARTS) {
    let end = Math.min(start + PART_CHARS, e.text.length);
    if (end < e.text.length) {
      const nl = e.text.lastIndexOf("\n", end);
      if (nl > start + PART_CHARS / 2) end = nl;   // prefer a line boundary
    }
    const i = parts.length + 1;
    parts.push({ ...e, id: `${e.id}#p${i}`, subject: `${e.subject} (part ${i})`, text: e.text.slice(start, end) });
    if (end >= e.text.length) break;
    start = end - PART_OVERLAP;
  }
  return parts;
}

// Overlap/dedup keys — the same commercial facts extracted twice are one item. Cargo uses the pipeline's one
// identity (lib/sync/identity.ts: places, commodity, sender, quantity — not the model's zone or laycan-end
// wording) plus the laycan start, so two shipments listed in one message stay two. A record that says too little
// to have an identity falls back to its literal fields.
const norm = (v: unknown) => String(v ?? "").trim().toLowerCase();
export function cargoKey(c: CargoRecord): string {
  const id = identityFromRecord(c);
  if (id) return `${id.key}#${norm(c.laycan_from)}`;
  return [c.commodity, c.qty_min_mt, c.qty_max_mt, c.load_port, c.load_zone, c.disch_port, c.disch_zone, c.laycan_from, c.laycan_to].map(norm).join("|");
}
function vesselKey(v: VesselRecord): string {
  return [v.imo || v.vessel_name, v.dwt, v.open_port, v.open_date].map(norm).join("|");
}
function dedupBy<T>(items: T[], key: (x: T) => string): T[] {
  const seen = new Set<string>();
  return items.filter((x) => {
    const k = key(x);
    if (seen.has(k)) return false;
    seen.add(k);
    return true;
  });
}

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

// Group emails into token-budgeted batches so many go in a single LLM call.
function batchEmails(emails: EmailMsg[]): EmailMsg[][] {
  const batches: EmailMsg[][] = [];
  let cur: EmailMsg[] = [];
  let curChars = 0;
  for (const e of emails) {
    const len = Math.min(e.text.length, PART_CHARS + PART_OVERLAP) + 200;
    if (cur.length > 0 && (cur.length >= MAX_BATCH_EMAILS || curChars + len > MAX_BATCH_CHARS)) {
      batches.push(cur); cur = []; curChars = 0;
    }
    cur.push(e); curChars += len;
  }
  if (cur.length > 0) batches.push(cur);
  return batches;
}

// Retry transient failures (e.g. "fetch failed" network blips, 429/503) with
// exponential backoff. Non-transient errors still surface after the attempts.
// An unreadable reply is NOT retried: the same batch is cut off the same way
// again; classifyWithSplit halves it instead (4 Nov 2026).
async function withRetry<T>(fn: (signal: AbortSignal) => Promise<T>, deadlineAt: number | null, circuit: ModelCallCircuit, tries = RETRIES): Promise<T> {
  let last: unknown;
  for (let i = 0; i < tries; i += 1) {
    try {
      return await runAbortableCall(fn, { timeoutMs: BATCH_TIMEOUT_MS, deadlineAt, label: "classify", circuit });
    } catch (e) {
      last = e;
      if (isUnreadableReply(e) || isSyncDeadline(e)) throw e;
      if (i < tries - 1) await sleep(700 * (i + 1));
    }
  }
  throw last;
}

// Run `fn` over items with at most `limit` in flight at once.
async function mapLimit<T>(items: T[], limit: number, fn: (item: T, index: number) => Promise<void>): Promise<void> {
  const inFlight = new Set<Promise<void>>();
  let idx = 0;
  for (const item of items) {
    const i = idx++;
    const p = fn(item, i).finally(() => inFlight.delete(p));
    inFlight.add(p);
    if (inFlight.size >= limit) await Promise.race(inFlight);
  }
  await Promise.all(inFlight);
}

async function classifyAll(
  supabase: SupabaseClient,
  emails: EmailMsg[],
  emit: Emit,
  deadlineAt: number | null = null,
): Promise<{ cargo: CargoRecord[]; vessels: VesselRecord[]; failed: number; firstError: string | null; deadlineOnly: boolean }> {
  // Daily token budget — shared with Data quality. Refusing here keeps the
  // watermark where it was, so nothing is skipped once the cap resets.
  const budget = await aiBudgetToday(supabase);
  if (budget.left <= 0) {
    throw new Error(`AI budget exhausted — ${budget.used.toLocaleString()} of ${budget.cap.toLocaleString()} tokens used today. Raise the cap in Data quality → Settings or run again tomorrow.`);
  }
  const { model, vendor, modelName } = await getActiveModel(supabase);
  const meter = new UsageMeter();
  const graph = buildClassifierGraph(new LangChainClassifier(model, [meter]));
  const expanded = emails.flatMap(splitLongEmail);
  const batches = batchEmails(expanded);
  const nSplit = expanded.length - emails.length;
  emit({ type: "log", msg: `classifying ${emails.length} email(s)${nSplit > 0 ? ` (+${nSplit} long-digest part(s))` : ""} with ${vendor} · ${modelName} — ${batches.length} batch(es) of up to ${MAX_BATCH_EMAILS}, ${CONCURRENCY} in parallel` });

  const cargo: CargoRecord[] = [];
  const vessels: VesselRecord[] = [];
  let doneEmails = 0;
  let doneBatches = 0;
  let failed = 0;
  const failures: unknown[] = [];   // why each failed batch failed (deadline-only is judged on all of them)
  let firstError: string | null = null;
  // ONE cap on model calls in flight for the whole run: a split batch's halves wait their turn instead of fanning out
  // past CONCURRENCY (B2O P2, 4 Nov 2026)
  const gate = createLimiter(CONCURRENCY);
  // A timed-out LangChain invocation can reject before its underlying provider request confirms settlement. Once that
  // happens, this shared circuit refuses every retry and queued batch so no new paid call overlaps the uncertain one.
  const modelCallCircuit = createModelCallCircuit();
  // and ONE budget of extra split calls for the whole run: a model that never answers readably fails fast
  const splitBudget = { left: SPLIT_CALL_BUDGET };
  // Array push is safe across these awaits (single-threaded); order doesn't matter.
  await mapLimit(batches, CONCURRENCY, async (batch) => {
    try {
      // an unreadable (cut-off) reply splits the batch in half, down to single emails, instead of failing the page
      const res = await classifyWithSplit(
        batch,
        (b) => gate(() => withRetry((signal) => graph.invoke({ emails: b }, { signal }), deadlineAt, modelCallCircuit, RETRIES)),
        (what) => emit({ type: "log", msg: what }),
        splitBudget,
      );
      cargo.push(...res.cargo);
      vessels.push(...res.vessels);
      doneEmails += batch.length; doneBatches += 1;
      emit({ type: "log", msg: `[${doneEmails}/${expanded.length}] batch ${doneBatches}/${batches.length} → ${res.cargo.length} cargo, ${res.vessels.length} vessel` });
    } catch (e) {
      doneEmails += batch.length; doneBatches += 1; failed += 1;
      const msg = e instanceof Error ? e.message : "error";
      failures.push(e);
      if (!firstError) firstError = msg;
      emit({ type: "log", msg: `[${doneEmails}/${expanded.length}] ✗ batch ${doneBatches}/${batches.length} skipped (${batch.length} email(s)) — ${msg}` });
    }
  });
  // Collapse duplicates from part overlaps (and identical orders circulated in
  // several emails of the same run — one listing either way).
  const uCargo = dedupBy(cargo, cargoKey);
  const uVessels = dedupBy(vessels, vesselKey);
  const dropped = cargo.length - uCargo.length + vessels.length - uVessels.length;
  if (dropped > 0) emit({ type: "log", msg: `deduplicated ${dropped} repeated extraction(s) across email parts` });
  // Meter what the model actually consumed, at the configured price.
  const totals = meter.totals();
  const cost = await meterUsage(supabase, totals, budget.pricePerMtok);
  if (totals.tokens > 0) {
    emit({ type: "usage", tokens: totals.tokens, cost, calls: totals.calls });
    emit({ type: "log", msg: `model usage · ${totals.tokens.toLocaleString()} tokens · USD ${cost.toFixed(4)} · ${totals.calls} call(s)` });
  }
  return { cargo: uCargo, vessels: uVessels, failed, firstError, deadlineOnly: deadlineOnlyFailure(failures) };
}

async function stageAndFinish(
  supabase: SupabaseClient,
  cargo: CargoRecord[],
  vessels: VesselRecord[],
  fileName: string,
  emit: Emit,
  startedBy: string | null = null,
  announce = true,
) {
  const sheets = recordsToSheets(cargo, vessels);
  if (sheets.length === 0) { step(emit, "stage", "skipped", "nothing to stage"); step(emit, "gate", "skipped"); return null; }
  emit({ type: "log", msg: `staging ${cargo.length} cargo + ${vessels.length} vessel record(s)…` });
  step(emit, "stage", "running", `${cargo.length} cargo · ${vessels.length} vessel`);
  const source = new EmailLlmSource(sheets);
  // the batch name is stored, and rendered beside the table's local "Created" time: say which clock it is (15 Nov 2026)
  const label = `Email sync · ${new Date().toISOString().slice(0, 16).replace("T", " ")} UTC`;
  // startedBy = the admin running the sync — credited as the poster on the
  // governed market cards, never the circular's sender.
  const result = await stageBatch({ supabase, source, fileName, label, startedBy });
  step(emit, "stage", "done", `${result.totals.new} new · ${result.totals.updated} updated`);
  if (result.dedup && cargo.length) emit({ type: "log", msg: `duplicate control: ${dedupSummary(result.dedup)}` });
  step(emit, "gate", "done", result.gate ? `${result.gate.blocked} blocked · ${result.gate.warned} warned · ${result.gate.rules} rules` : "gate did not run");
  if (announce) emit({ type: "done", batchId: result.batchId, totals: { ...result.totals, gateBlocked: result.gate?.blocked ?? 0, queued: result.totals.queued ?? 0 } });
  return result;
}

type Totals = { new: number; updated: number; unchanged: number; invalid: number; errors: number; gateBlocked?: number; queued?: number };
const addTotals = (a: Totals, b: Totals): Totals => ({
  new: a.new + b.new, updated: a.updated + b.updated, unchanged: a.unchanged + b.unchanged, invalid: a.invalid + b.invalid, errors: a.errors + b.errors,
  gateBlocked: (a.gateBlocked ?? 0) + (b.gateBlocked ?? 0), queued: (a.queued ?? 0) + (b.queued ?? 0),
});

// The collaborators a run uses; every one can be replaced in a check script
// so the run's rules (lease, checkpoint, backfill) are testable without an
// inbox, a model or a database.
export interface RunDeps {
  fetchCirculars: typeof fetchCirculars;
  classifyAll: typeof classifyAll;
  stageAndFinish: typeof stageAndFinish;
  claimSyncRun: typeof claimSyncRun;
  getEmailCheckpoint: typeof getEmailCheckpoint;
  setEmailCheckpoint: typeof setEmailCheckpoint;
  releaseSyncRun: typeof releaseSyncRun;
  // the message ledger (24 Nov 2026): which fetched messages the model still has to read
  loadLedger: typeof loadLedger;
  recordExtractions: typeof recordExtractions;
  markLedgerBatch: typeof markLedgerBatch;
  skipProcessedSetting: typeof skipProcessedSetting;
}

// Live IMAP sync of the configured circulation inbox.
//
// Phase 1 (18 Sep 2026): one run at a time per inbox (claimSyncRun), read
// OLDEST first from the IMAP UID checkpoint page by page until the inbox is
// drained, the page budget is used or the time budget is spent, and move the
// checkpoint only after each page is staged. A classification batch that
// fails stops the run with the checkpoint where it was, so that mail is read
// again next time.
//
// Lease v2 (20 Sep 2026): the claim returns an opaque token; the checkpoint
// moves and the lease is released only with that token, so a run whose
// lease expired or was taken over can never move another run's checkpoint.
// A manual backfill (an explicit start point) never touches the natural
// checkpoint at all — not the clock, not the UID (P1-1).
export async function runEmailSync(
  { supabase, limit, emit, startedBy = null, since: sinceOverride = null, owner = "admin", budgetMs = 240_000, maxPages = 6, reextract = false, onBatch, onMailWaiting, deps = {} }:
  { supabase: SupabaseClient; limit?: number; emit: Emit; startedBy?: string | null; since?: Date | null; owner?: string; budgetMs?: number; maxPages?: number;
    /** called with each batch the run staged, in order, and AWAITED before the next page is read — a run stages one batch
     *  per page, and the scheduled route publishes each one so the next page's duplicate control sees it live */
    onBatch?: (batchId: string) => void | Promise<void>;
    /** a natural run stopped at its page or time limit with mail still waiting (the scheduled route keeps its slot) */
    onMailWaiting?: () => void;
    /** read every fetched message with the model again, even one the ledger already holds (a new prompt or model) */
    reextract?: boolean; deps?: Partial<RunDeps> },
): Promise<void> {
  const d: RunDeps = { fetchCirculars, classifyAll, stageAndFinish, claimSyncRun, getEmailCheckpoint, setEmailCheckpoint, releaseSyncRun, loadLedger, recordExtractions, markLedgerBatch, skipProcessedSetting, ...deps };
  emit({ type: "log", msg: "reading inbox connection…" });
  step(emit, "connect", "running");
  const { data: cfg, error } = await supabase
    .from("email_ingest_config")
    .select("imap_host, imap_port, username, folder, search_query, is_enabled")
    .maybeSingle();
  // A backfill that ends before it reads a page (configuration, password, lease or checkpoint) hands the card back the
  // point it was sent, so a retry continues the backfill instead of falling back to the checkpoint (B2O-132 P2-1).
  const keepChosenPoint = () => { if (sinceOverride) emit({ type: "resume", since: sinceOverride.toISOString() }); };
  const fail = (msg: string) => { step(emit, "connect", "failed", msg); keepChosenPoint(); emit({ type: "error", error: msg }); };
  if (error) { fail(error.message); return; }
  if (!cfg) { fail("No circulation inbox configured — set it up in Connections."); return; }
  if (!cfg.is_enabled) { fail("The circulation inbox is disabled. Enable it in Connections."); return; }
  if (!cfg.imap_host || !cfg.username) { fail("Inbox host/username missing in Connections."); return; }

  const { data: password, error: pErr } = await supabase.rpc("get_email_password");
  if (pErr) { fail(pErr.message); return; }
  if (!password) { fail("No inbox password stored. Add it in Connections."); return; }
  step(emit, "connect", "done", `${cfg.username} @ ${cfg.imap_host}`);

  // One run per inbox. The lease outlives the time budget by a margin so a
  // run that is still staging its last page is not taken over.
  const t0 = Date.now();
  const startedAt = new Date(t0);
  let lease: Awaited<ReturnType<typeof claimSyncRun>>;
  try {
    lease = await d.claimSyncRun(supabase, "email", owner, budgetMs / 1000 + 120);
  } catch (e) {
    fail(e instanceof Error ? e.message : "run lease unavailable"); return;
  }
  if (!lease.claimed || !lease.leaseToken) {
    const until = lease.leaseUntil ? lease.leaseUntil.toISOString().slice(11, 16) : "soon";
    const msg = `Another inbox sync (${lease.leaseOwner ?? "unknown"}) is still running — its lease expires at ${until} UTC. Nothing was fetched; try again after it finishes.`;
    step(emit, "fetch", "skipped", "another run holds the inbox");
    keepChosenPoint();
    emit({ type: "skipped", message: msg });
    return;
  }

  try {
    let cp: Awaited<ReturnType<typeof getEmailCheckpoint>>;
    try { cp = await d.getEmailCheckpoint(supabase); } catch (e) { fail(e instanceof Error ? e.message : "checkpoint unreadable"); return; }
    // An explicit start point chosen on the card reads by date from there and
    // never moves the UID checkpoint; a natural run continues from the UID.
    let since = sinceOverride ?? cp.lastSyncAt ?? new Date(Date.now() - 7 * 24 * 60 * 60 * 1000);
    let uidValidity = sinceOverride ? null : cp.uidValidity;
    let lastUid = sinceOverride ? null : cp.lastUid;
    const sinceLabel = since.toISOString().slice(0, 16).replace("T", " ");
    emit({ type: "log", msg: sinceOverride
      ? `fetching mail newer than ${sinceLabel} UTC (chosen on the card)`
      : lastUid != null ? `continuing from IMAP UID ${lastUid} (last successful sync ${sinceLabel} UTC)`
      : cp.lastSyncAt ? `fetching mail newer than ${sinceLabel} UTC (last successful sync) — the UID checkpoint starts after this pass`
      : `no prior sync — reading the last 7 days` });

    const totals: Totals = { new: 0, updated: 0, unchanged: 0, invalid: 0, errors: 0, gateBlocked: 0, queued: 0 };
    const ledgerLog = (m: string) => emit({ type: "log", msg: m });
    const skipProcessed = reextract ? false : await d.skipProcessedSetting(supabase);
    if (reextract) emit({ type: "log", msg: "re-extract is on — every message is read by the model again, including mail already processed" });
    let skippedMail = 0, restagedMail = 0;   // over the whole run, for the closing line
    let lastBatchId: string | null = null;
    let pages = 0;   // pages this run finished: classified in full, staged when they held records, checkpoint moved
    let slowestPageMs = 0;   // fetch through classification, over the pages this run finished
    const utc = (at: Date) => `${at.toISOString().slice(0, 16).replace("T", " ")} UTC`;
    // A natural run moves the checkpoint page by page, so the next run continues by itself. A backfill (start point
    // chosen on the card) persists nothing, and the card resets its start point after a run, so whenever a backfill
    // stops before its mail is read through (mail still waiting, or an error) the card is handed the point after the
    // last staged page and keeps it as its start point (B2O-130 P2-1, B2O-131 P2-2).
    const keepBackfillPoint = () => { if (sinceOverride) emit({ type: "resume", since: since.toISOString() }); };
    const stopWithMailWaiting = (why: string) => {
      emit({ type: "log", msg: sinceOverride
        ? `${why} — this backfill stopped at ${utc(since)}; the card keeps that as the start point, press Sync now to continue`
        : `${why} — the rest is picked up by the next run` });
      if (!sinceOverride) onMailWaiting?.();
      keepBackfillPoint();
    };
    for (let page = 1; page <= maxPages; page += 1) {
      const pageT0 = Date.now();
      const left = t0 + budgetMs - pageT0;
      const need = pageStartNeedMs(slowestPageMs);
      if (page > 1 && left < need) {
        stopWithMailWaiting(`time budget used after ${page - 1} page(s) (${Math.max(0, Math.round(left / 1000))} s left; the slowest page took ${Math.round(slowestPageMs / 1000)} s, so the next needs about ${Math.round(need / 1000)} s)`);
        break;
      }
      step(emit, "fetch", "running", `page ${page} · since ${since.toISOString().slice(0, 16).replace("T", " ")} UTC`);
      let fetched: Awaited<ReturnType<typeof fetchCirculars>>;
      try {
        fetched = await d.fetchCirculars(
          { host: cfg.imap_host, port: cfg.imap_port, user: cfg.username, folder: cfg.folder, query: cfg.search_query },
          password as string,
          { limit, since, uidValidity, lastUid, onLog: (m) => emit({ type: "log", msg: m }) },
        );
      } catch (e) {
        const msg = `IMAP: ${e instanceof Error ? e.message : "fetch failed"}`;
        step(emit, "fetch", "failed", msg);
        keepBackfillPoint();
        emit({ type: "error", error: msg });
        return; // checkpoint stays where the last staged page left it
      }
      const emails: EmailMsg[] = fetched.messages;
      // say how many are waiting in total, not only this page's size (owner, 1 Nov 2026: "only 25 mails?")
      const waitingNote = fetched.waiting > emails.length
        ? ` of ${fetched.waiting} waiting (read ${imapPageSize(limit)} per page, up to ${maxPages} pages per run)`
        : fetched.hasMore ? " · more waiting" : "";
      step(emit, "fetch", "done", `${emails.length} email(s)${waitingNote}${page > 1 ? ` · page ${page}` : ""}`);

      if (emails.length === 0) {
        if (page === 1) {
          step(emit, "classify", "skipped", "nothing to classify"); step(emit, "stage", "skipped"); step(emit, "gate", "skipped");
          emit({ type: "empty", message: `No new circulars since ${sinceLabel} UTC.` });
          // Only a natural pass moves the clock; a chosen start point that finds
          // nothing must not hide older mail on the next run. The UID epoch is
          // recorded so the next run can read by UID.
          if (!sinceOverride) await d.setEmailCheckpoint(supabase, lease.leaseToken, { uidValidity: fetched.uidValidity, lastUid: lastUid ?? (fetched.mode === "date" ? null : lastUid), lastSyncAt: startedAt });
        }
        break;
      }

      // The ledger decides which of these messages the model still has to read: mail whose records already sit in
      // an open or committed batch is skipped, mail whose batch failed or was undone is staged again from the
      // extraction stored the first time. Neither costs a model call (owner ruling, 24 Nov 2026).
      const plan = planPage(emails, await d.loadLedger(supabase, emails.map(messageKey), ledgerLog), { reextract, skipProcessed });
      skippedMail += plan.skipped; restagedMail += plan.restaged;
      if (plan.skipped || plan.restaged) {
        emit({ type: "log", msg: `page ${page}: ${plan.skipped} email(s) already processed — skipped${plan.restaged ? ` · ${plan.restaged} staged again from the stored extraction` : ""} · ${plan.toClassify.length} new for the model` });
      }
      step(emit, "classify", "running", `${plan.toClassify.length} email(s)${plan.skipped ? ` · ${plan.skipped} already processed` : ""}`);
      let classified: Awaited<ReturnType<typeof classifyAll>>;
      try {
        classified = plan.toClassify.length
          ? await d.classifyAll(supabase, plan.toClassify, emit, t0 + budgetMs)
          : { cargo: [], vessels: [], failed: 0, firstError: null, deadlineOnly: false };
      } catch (e) {
        const msg = e instanceof Error ? e.message : "classification failed";
        step(emit, "classify", "failed", msg);
        keepBackfillPoint();
        emit({ type: "error", error: msg });
        return; // checkpoint stays — nothing was read by the model
      }
      const { failed, firstError, deadlineOnly } = classified;
      const cargo = [...classified.cargo, ...plan.restagedCargo];
      const vessels = [...classified.vessels, ...plan.restagedVessels];
      if (deadlineOnly && pages > 0) {
        // Only the run's own deadline stopped this page, after earlier pages were staged and the checkpoint moved
        // through them: the run ends as it does at a page boundary, not as a failure. None of this page is staged and
        // the checkpoint stays after the last staged page, so this page is read again; nothing is skipped.
        step(emit, "classify", "done", `${pages} page(s) read · page ${page} was cut by the time budget and is read again`);
        stopWithMailWaiting(`time budget used during page ${page} (its ${emails.length} email(s) were not staged)`);
        break;
      }
      step(emit, "classify", failed > 0 ? "failed" : "done", `${cargo.length} cargo · ${vessels.length} vessel${failed ? ` · ${failed} batch(es) failed` : ""}`);
      if (failed > 0) {
        // Part of the mail was never read by the model: keep the checkpoint
        // where it was so the next run fetches the same mail again, and say so.
        // (Records from the batches that did succeed are NOT staged either —
        // staging half a page and re-reading it would duplicate the rest.)
        // A provider that refuses the request FORMAT (schema/response_format) is a code or model-choice problem;
        // telling the owner to fix the key or budget sends them the wrong way (18 Oct 2026, Groq strict schema).
        const formatRejected = /json[ _]schema|response_format|structured output|invalid schema/i.test(firstError ?? "");
        // a short email whose reply still cannot be read after every split is neither a key nor a budget problem
        const unreadable = /UNREADABLE_EMAIL/.test(firstError ?? "");
        const unreadableRun = /UNREADABLE_REPLIES/.test(firstError ?? "");
        const deadlineUsed = /SYNC_DEADLINE/.test(firstError ?? "");
        // one provider call ran past its 90 s cap: the run stopped on purpose, nothing was staged (B2C-198)
        const providerTimeout = /SYNC_PROVIDER_TIMEOUT/.test(firstError ?? "");
        const advice = formatRejected
          ? "the AI provider rejected the request format (not the key or budget) — choose a model with structured-output support in Settings or report it"
          : deadlineUsed
            ? pages === 0
              // a first page that does not fit one run's budget would stop the next run in the same place
              ? "the first page of mail did not finish within this run's time budget — run it again; if it stops on the same page again, report it"
              : "this run used its time budget — run it again to continue from the unchanged checkpoint"
          : providerTimeout
            ? "the AI provider did not answer in time (not the key or budget) — run it again to continue from the unchanged checkpoint; if it keeps timing out, choose a faster model in Settings"
          : unreadableRun
            ? "the model's replies keep failing to parse (not the key or budget) — choose another model in Settings, or report it"
            : unreadable
              ? "the model could not answer one email in a readable form (not the key or budget) — run again; if the same email fails again, report it with its subject"
              : "fix the LLM key or budget in Settings and run again";
        const where = sinceOverride
          ? `This backfill stopped at ${utc(since)}; the card keeps that as the start point`
          : `The sync checkpoint stays at ${utc(since)}`;
        keepBackfillPoint();
        emit({ type: "error", error: `${failed} classification batch${failed > 1 ? "es" : ""} failed (${firstError ?? "unknown error"}). ${where} — ${advice}; nothing was skipped.` });
        return;
      }
      pages += 1;
      slowestPageMs = Math.max(slowestPageMs, Date.now() - pageT0);
      // Remember what the model returned for each message it just read — BEFORE staging, so a staging failure
      // does not cost a second read of the same mail.
      await d.recordExtractions(supabase, ledgerRows(plan.toClassify, classified.cargo, classified.vessels, plan.keyById, String(cfg.username)), ledgerLog);
      if (cargo.length || vessels.length) {
        let result: Awaited<ReturnType<typeof stageAndFinish>>;
        // a staging failure is thrown to the route; a backfill still hands the card its point first
        try { result = await d.stageAndFinish(supabase, cargo, vessels, `inbox:${cfg.username}`, emit, startedBy, false); } catch (e) { keepBackfillPoint(); throw e; }
        if (result) {
          lastBatchId = result.batchId; Object.assign(totals, addTotals(totals, { ...result.totals, gateBlocked: result.gate?.blocked ?? 0 }));
          // every message that contributed to this page's batch (read now, or restaged) is tied to it
          const restagedIds = new Set([...plan.restagedCargo, ...plan.restagedVessels].map((r) => r.__src?.msgId));
          const keys = emails
            .filter((e) => plan.toClassify.includes(e) || restagedIds.has(e.id))
            .map((e) => plan.keyById.get(e.id))
            .filter((k): k is string => !!k);
          await d.markLedgerBatch(supabase, keys, result.batchId, ledgerLog);
          // after the ledger knows the batch: the caller may publish it now
          await onBatch?.(result.batchId);
        }
      } else {
        emit({ type: "log", msg: plan.toClassify.length
          ? `page ${page}: no cargo or vessel records in these ${plan.toClassify.length} email(s)`
          : `page ${page}: nothing new — all ${emails.length} email(s) were already processed` });
      }

      // The page is staged: move the checkpoint through it. Throws when the
      // lease expired mid-run — rows are kept, the next run re-reads them.
      // A manual backfill (start point chosen on the card) moves NOTHING in
      // the database — not last_sync_at, not the UID — so the next natural
      // run resumes exactly where it was; its page cursor lives in this run.
      const next = checkpointAfterPage(fetched, startedAt, !!sinceOverride);
      if (!sinceOverride) await d.setEmailCheckpoint(supabase, lease.leaseToken, next);
      since = next.lastSyncAt;
      if (next.uidValidity != null) { uidValidity = next.uidValidity; lastUid = next.lastUid; }
      if (!fetched.hasMore) break;
      if (page === maxPages) { stopWithMailWaiting(`page limit reached after ${page} page(s)`); break; }
      emit({ type: "log", msg: sinceOverride
        ? `start point moved to ${next.lastSyncAt.toISOString().slice(0, 19).replace("T", " ")} UTC for this backfill only — reading the next page`
        : `checkpoint moved to ${next.lastUid != null ? `UID ${next.lastUid}` : `${next.lastSyncAt.toISOString().slice(0, 19).replace("T", " ")} UTC`} — reading the next page` });
    }

    if (pages > 0) {
      if (skippedMail || restagedMail) emit({ type: "log", msg: `message ledger: ${skippedMail} email(s) skipped as already processed, ${restagedMail} staged again without a model call` });
      if (lastBatchId) emit({ type: "done", batchId: lastBatchId, totals });
      else emit({ type: "empty", message: skippedMail
        ? `No new cargo or vessel records: ${skippedMail} email(s) in the ${pages} page(s) read were already processed.`
        : `No cargo or vessel records were found in the ${pages} page(s) read.` });
    }
  } finally {
    await d.releaseSyncRun(supabase, "email", lease.leaseToken);
  }
}

// Dry run: classify a single pasted email (no IMAP) — lets an admin validate the
// classifier and staging without live credentials.
export async function runEmailDryRun(
  { supabase, sampleText, emit }: { supabase: SupabaseClient; sampleText: string; emit: Emit },
): Promise<void> {
  const text = sampleText.trim();
  if (!text) { emit({ type: "error", error: "Paste an email to classify." }); return; }
  emit({ type: "log", msg: "dry run — classifying pasted email" });
  step(emit, "connect", "skipped", "pasted sample"); step(emit, "fetch", "skipped");
  const email: EmailMsg = { id: "sample", from: "(pasted)", subject: "(pasted sample)", date: null, text };
  step(emit, "classify", "running", "1 sample");
  let res: Awaited<ReturnType<typeof classifyAll>>;
  try {
    res = await classifyAll(supabase, [email], emit, Date.now() + 240_000);
  } catch (e) {
    const msg = e instanceof Error ? e.message : "classification failed";
    step(emit, "classify", "failed", msg);
    emit({ type: "error", error: msg });
    return;
  }
  step(emit, "classify", res.failed ? "failed" : "done", `${res.cargo.length} cargo · ${res.vessels.length} vessel`);
  if (res.failed && !res.cargo.length && !res.vessels.length) { emit({ type: "error", error: res.firstError ?? "classification failed" }); return; }
  await stageAndFinish(supabase, res.cargo, res.vessels, "pasted sample", emit);
}

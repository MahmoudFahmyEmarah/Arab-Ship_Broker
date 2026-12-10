// Scheduled circulation-inbox sync (Vercel cron — vercel.json, daily at 21:00 UTC:
// midnight in Riyadh all year, 23:00 / 00:00 in Cairo — owner ruling, 30 Nov 2026).
// Wakes once a day and runs the same runEmailSync the Intake button uses ONLY
// when the owner's cadence says a run is due (email_ingest_config.next_run_at,
// computed by lib/sync/email/schedule.ts from daily / every-N-days / weekly; the
// slot is the wake hour). A second wake at 23:00 UTC (?attempt=retry) finds
// nothing due unless the first run failed and its bounded retry has come due.
//
// 30 Nov 2026 — the run PUBLISHES. With schedule_auto_commit on (the default),
// each batch is handed to fn_sync_commit_clean as soon as it is staged, which
// commits only the CARGO rows that are clean — new or updated and judged ok by
// the gate as they stand. Held, blocked and unjudged rows, rows whose live
// listing an administrator rejected, and vessel rows wait in Review. A batch
// that could not be published is owed and tried again at every wake. The
// landing page's counts follow within its five-minute cache. A sync started
// by hand in the console never auto-commits (and ?publish=0 stages only).
//
// Honoured switches: is_enabled (the connection) and schedule_enabled (the
// cadence) — both set in Data Sync → Connections. Every run leaves a job_runs
// row AND an audit entry (actor "cron"); both are written once and awaited.
// Overlapping calls cannot both run: the lease is a per-run token (lease v2)
// and a refused claim is recorded as a skipped run.
//
// 21 Sep 2026 — two corrections (workstreams F and G):
//
//   · The schedule used to advance "whatever the outcome". It no longer does.
//     The run's outcome is classified (success / empty / skipped_lease /
//     failed / forced) and fn_sync_email_schedule_outcome decides what that
//     means: a success moves the cadence and its anchor; a FAILURE gets a
//     bounded retry in 10, 20, 40 … minutes while the daily or weekly anchor
//     stays where it was; a run refused because another lease was active
//     moves nothing at all, because it did no work; a forced call that was
//     not due moves nothing unless ?advance=1 says so. The function takes the
//     config row FOR UPDATE, so two overlapping crons cannot race it.
//
//   · Finalisation is now CONFIRMED rather than merely awaited, and the
//     response says so. The inbox sync itself is never reversed because its
//     job_runs row failed to settle; the response reports both facts.
//
//   GET /api/cron/email-sync   Authorization: Bearer <CRON_SECRET> (Vercel sends it on its own cron calls)
//   ?force=1                   run now even if not due (still needs the bearer) — publishes like a scheduled run
//   ?publish=0                 stage only, whatever the switch says
//   ?advance=1                 with force: also move the normal schedule
import { NextRequest, NextResponse } from "next/server";
import { engineSecretOk } from "@/lib/dq/engine";
import { cronTrigger } from "@/lib/cron/auth";
import { getSupabaseAdminClient } from "@/lib/supabase/admin";
import { runEmailSync } from "@/lib/sync/email/run";
import { RunSettler } from "@/lib/sync/email/finalize";
import type { SyncEvent } from "@/lib/sync/email/types";
import { classifyRunOutcome, isDue, nextRunAt, specFromRow, type ScheduleOutcome } from "@/lib/sync/email/schedule";
import { addBatch, autoCommitBatch, autoCommitBatches, describeAutoCommit, emptyOutcome, pendingPublishes, type AutoCommitOutcome } from "@/lib/sync/auto-commit";
import { noteJobWake, startJobRun } from "@/lib/jobs/runs";
import { logAudit, requestContext } from "@/lib/admin/data-sync-audit";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";
export const maxDuration = 300;

// The function's own limit is 300 s (maxDuration). After the last commit starts, the route still has to finish
// that commit and write the job row, the schedule and the audit: no commit starts in the last 45 s.
const PUBLISH_DEADLINE_MS = 255_000;
/** How long pages may keep starting: without publishing, and with it (each page's publish is inside the run). */
const RUN_BUDGET_MS = 240_000;
const RUN_BUDGET_PUBLISHING_MS = 200_000;
/** The batches owed from an earlier wake get this long before the run starts. */
const OWED_BUDGET_MS = 45_000;
/** First retry after a failed scheduled run; doubles per consecutive failure, capped in SQL at an hour. */
const RETRY_BASE_SECONDS = 600;
const MAX_RETRIES = 6;

export async function GET(req: NextRequest) {
  const isVercelCron = cronTrigger(req.headers) === "cron"; // label only
  if (!engineSecretOk(req.headers.get("authorization"))) {
    // a wake the platform could not authenticate is the commonest silent failure (CRON_SECRET missing or wrong)
    if (isVercelCron) await noteJobWake(getSupabaseAdminClient(), "email-sync-wake", "unauthorized: CRON_SECRET missing or wrong on this deployment");
    return NextResponse.json({ ok: false, error: "unauthorized" }, { status: 401 });
  }
  const sb = getSupabaseAdminClient();
  const url = new URL(req.url);
  const force = url.searchParams.get("force") === "1";
  const advanceOnForced = url.searchParams.get("advance") === "1";
  // ?publish=0 — this call stages only, whatever the switch says (a mechanics check on a database with a real inbox)
  const publishOff = url.searchParams.get("publish") === "0";

  const { data: cfg, error: cfgErr } = await sb
    .from("email_ingest_config")
    .select("is_enabled, schedule_enabled, schedule_kind, schedule_hour_utc, schedule_interval_days, schedule_weekday, schedule_tz, schedule_auto_commit, next_run_at, last_scheduled_run_at, schedule_anchor_at, schedule_retry_count")
    .maybeSingle();
  // A configuration that cannot be read is not "inbox disabled": an application deployed before its migration
  // would otherwise skip every night in silence.
  if (cfgErr) return NextResponse.json({ ok: false, error: `the inbox configuration could not be read: ${cfgErr.message}` }, { status: 500 });
  const c = (cfg ?? null) as ({
    is_enabled?: boolean; next_run_at?: string | null; last_scheduled_run_at?: string | null;
    schedule_anchor_at?: string | null; schedule_retry_count?: number | null;
  } & Parameters<typeof specFromRow>[0]) | null;
  const spec = specFromRow(c);
  if (!c?.is_enabled) { await noteJobWake(sb, "email-sync-wake", "inbox disabled"); return NextResponse.json({ ok: true, skipped: "inbox disabled" }); }
  if (!spec.enabled) { await noteJobWake(sb, "email-sync-wake", "schedule off (Data Sync → Connections → Run automatically)"); return NextResponse.json({ ok: true, skipped: "schedule off" }); }

  const now = new Date();
  const t0 = now.getTime();
  const publishing = spec.autoCommit && !publishOff;
  const actor = { id: null, name: isVercelCron ? "Vercel cron" : "Manual cron call", kind: "cron" as const };

  // ── batches an earlier wake could not finish publishing ──────────────────
  // Tried at EVERY wake, due or not: a publish that met a lock wait, an error or the end of the function's time
  // is owed, and without this it would wait for a person. Bounded, so the run below keeps its time.
  let owed: AutoCommitOutcome | null = null;
  if (publishing) {
    try {
      const ids = await pendingPublishes(sb);
      if (ids.length > 0) {
        owed = await autoCommitBatches(sb, ids, t0 + OWED_BUDGET_MS);
        await logAudit(sb, {
          actor, ctx: requestContext(req.headers), action: "run.email.publish_retry", targetKind: "run", targetId: null,
          summary: `Scheduled publish of ${ids.length} batch(es) owed from an earlier run — ${describeAutoCommit(owed)}`, ok: owed.ok, detail: { owed },
        });
      }
    } catch (e) {
      console.error("[email cron] owed publishes:", e instanceof Error ? e.message : e);
    }
  }
  const owedView = owed ? { ok: owed.ok, inserted: owed.inserted, updated: owed.updated, still_owed: owed.failed, batches: owed.batches.length } : null;

  const next = c.next_run_at ? new Date(c.next_run_at) : null;
  // An enabled schedule with no next run (a restore, a direct edit) would never run: it is due now, and the
  // outcome below gives it its slot.
  const due = next === null ? true : isDue(next);
  if (!force && !due) {
    await noteJobWake(sb, "email-sync-wake", `not due until ${next?.toISOString() ?? "?"}`, { next_run_at: next?.toISOString() ?? null });
    return NextResponse.json({ ok: true, skipped: "not due", next_run_at: next?.toISOString() ?? null, owed: owedView });
  }

  // every batch the run stages (one per page), and what was published of each
  const staged: string[] = [];
  const published = emptyOutcome();
  let mailWaiting = false;
  const runId = await startJobRun(sb, "email-sync", { trigger: isVercelCron ? "cron" : "manual", meta: { schedule: spec.kind, due: next?.toISOString() ?? null, force, retry_count: c.schedule_retry_count ?? 0 } });
  const settler = new RunSettler();
  const emit = (e: SyncEvent) => { settler.note(e); };
  try {
    // 300 s function budget. Pages may START for RUN_BUDGET_MS (less when the page is also published, less again
    // by what the owed batches took); the rest is for the last page's staging, its publish, and the records below.
    const budgetMs = Math.max(60_000, (publishing ? RUN_BUDGET_PUBLISHING_MS : RUN_BUDGET_MS) - (Date.now() - t0));
    await runEmailSync({
      supabase: sb, limit: 50, emit, startedBy: null, owner: isVercelCron ? "cron" : "cron:manual", budgetMs, maxPages: 6,
      onMailWaiting: () => { mailWaiting = true; },
      // Each page is published BEFORE the next is staged: duplicate control compares a page against the live
      // listings, so a cargo circulated twice across two pages of one run is recognised only if the first is
      // live by then. Never throws (autoCommitBatch reports instead).
      onBatch: async (id) => {
        staged.push(id);
        if (!publishing) return;
        const b = await autoCommitBatch(sb, id, t0 + PUBLISH_DEADLINE_MS);
        addBatch(published, b);
        emit({ type: "log", msg: `scheduled publish · batch ${id.slice(0, 8)} · ${b.state} — ${b.inserted} added · ${b.updated} updated${b.error ? ` (${b.error})` : ""}` });
      },
    });
  } catch (e) {
    emit({ type: "error", error: e instanceof Error ? e.message : "Email sync failed." });
  }
  // What was staged and published stays published even when a later page of the run failed: those batches are
  // complete and judged, and the failure is about mail that was not read (it is retried).
  const didPublish = publishing && published.batches.length > 0;

  // exactly one terminal job status, confirmed (workstream G)
  const o = await settler.finishStrict(sb, runId, {
    mail_waiting: mailWaiting,
    ...(didPublish ? { published: { inserted: published.inserted, updated: published.updated, held: published.held, not_judged: published.notJudged, refused: published.refused, still_owed: published.failed, batches: published.batches.length } } : {}),
  });
  const finalization = settler.finalization;
  const log = settler.log;

  // ── the schedule (workstream F) ──────────────────────────────────────────
  // The cadence anchor, not "now", is what "every N days" steps from, so a
  // string of retries cannot drift the rhythm.
  const outcome: ScheduleOutcome = classifyRunOutcome(o, { forced: force, due });
  // A run that stopped at its page or time limit with mail still waiting did real work but did not finish it:
  // the slot is KEPT (as for a run that could not start), so the retry wake two hours on continues instead of
  // leaving the rest for tomorrow. The publish result never changes the outcome — a retry run would not
  // re-publish anything; the owed batches above are how a publish is tried again.
  const keepSlot = mailWaiting && (outcome === "success" || outcome === "empty");
  const anchor = c.schedule_anchor_at ? new Date(c.schedule_anchor_at) : (c.last_scheduled_run_at ? new Date(c.last_scheduled_run_at) : null);
  const nextNormal = nextRunAt(spec, now, anchor);
  const { data: sched, error: schedErr } = await sb.rpc("fn_sync_email_schedule_outcome", {
    p_outcome: keepSlot ? "skipped_lease" : outcome,
    p_next_normal: nextNormal?.toISOString() ?? null,
    p_retry_base_seconds: RETRY_BASE_SECONDS,
    p_max_retries: MAX_RETRIES,
    p_advance_on_forced: advanceOnForced,
  });
  const s = (sched ?? {}) as { ok?: boolean; advanced?: boolean; retrying?: boolean; next_run_at?: string | null; retry_count?: number };
  const scheduleWritten = !schedErr && s.ok === true;

  const publishedText = didPublish ? describeAutoCommit(published) : "";
  await logAudit(sb, {
    actor, ctx: requestContext(req.headers),
    action: "run.email.cron", targetKind: "run", targetId: runId != null ? String(runId) : null,
    batchId: (o.meta as { batch_id?: string } | undefined)?.batch_id ?? null,
    summary: outcome === "skipped_lease"
      ? "Scheduled inbox sync skipped — another run held the inbox; the slot was kept"
      : outcome === "failed"
        ? `Scheduled inbox sync failed — ${o.error ?? "no result"}${s.retrying ? `; retrying at ${s.next_run_at}` : ""}${didPublish ? `; before it failed: ${publishedText}` : ""}`
        : `Scheduled inbox sync ran — ${o.rows ?? 0} record(s) staged${didPublish ? `; ${publishedText}` : publishing ? "" : spec.autoCommit ? "; publishing was switched off for this call" : "; automatic publishing is off — commit in Review"}${keepSlot ? "; mail is still waiting — the slot is kept and the next wake continues" : ""}`,
    ok: outcome !== "failed" && published.ok,
    detail: {
      rows: o.rows ?? null, error: o.error ?? null, outcome, mail_waiting: mailWaiting, slot_kept: keepSlot,
      auto_commit: spec.autoCommit, publishing, staged_batches: staged, published: didPublish ? published : null, owed,
      next_run_at: s.next_run_at ?? null, advanced: !!s.advanced, retrying: !!s.retrying, retry_count: s.retry_count ?? null,
      schedule_written: scheduleWritten, schedule_error: schedErr?.message ?? null,
      job_finalized: finalization?.persisted ?? null, job_finalize_error: finalization?.error ?? null,
      log: log.slice(-12),
    },
  });

  // Truthful response: the sync's own outcome, and separately what was published and whether the operational
  // records settled. A caller must not read ok:true as "everything reached the site", "the schedule moved" or
  // "job_runs is correct" — `published.ok`, `schedule_written` and `job_finalized` say those.
  return NextResponse.json({
    ok: outcome !== "failed",
    outcome,
    rows: o.rows ?? null,
    error: o.error ?? null,
    mail_waiting: mailWaiting,
    auto_commit: spec.autoCommit,
    published: didPublish ? { ok: published.ok, inserted: published.inserted, updated: published.updated, held: published.held, not_judged: published.notJudged, rejected_live: published.rejectedLive, other_sheets: published.otherSheets, refused: published.refused, still_owed: published.failed, batches: published.batches } : null,
    owed: owedView,
    next_run_at: s.next_run_at ?? null,
    schedule_advanced: !!s.advanced,
    retrying: !!s.retrying,
    retry_count: s.retry_count ?? null,
    schedule_written: scheduleWritten,
    schedule_error: schedErr?.message ?? null,
    job_finalized: finalization?.persisted ?? false,
    job_finalize_error: finalization?.error ?? null,
    log: log.slice(-20),
  }, { status: scheduleWritten ? 200 : 500 });
}

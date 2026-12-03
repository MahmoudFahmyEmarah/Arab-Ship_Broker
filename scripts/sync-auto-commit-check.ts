/**
 * The scheduled inbox sync: when it runs, and that it publishes (owner rulings, 30 Nov 2026) — no network, no
 * database. Run:
 *   npx tsx scripts/sync-auto-commit-check.ts
 *
 * What this file proves, and what it does not:
 *  - the cron lines, the stored slot and the screen's wording (read from the files);
 *  - the publisher's client side with a stand-in database: what it reports for each answer, when a batch is
 *    marked as owed and when the mark is cleared, that it never starts after its deadline and never throws;
 *  - the ORDER of the steps in the route and the run, by reading their source.
 * It does not prove what the database treats as clean, that a refused row does not hold the others back, or that
 * a rejected listing is left alone — supabase/tests/data_sync/auto_commit_smoke.sql does, on a database. And no
 * file here can prove that the hosting scheduler fires: that is seen in Data Sync → History after a night.
 */
import { readFileSync, readdirSync, statSync } from "node:fs";
import { join } from "node:path";
import type { SupabaseClient } from "@supabase/supabase-js";
import { CRON_WAKE_HOUR_UTC, CRON_WAKE_TZ, DEFAULT_SCHEDULE, RETRY_WAKE_HOUR_UTC, describeSchedule, isDue, nextRunAt, specFromRow, utcHourToLocal } from "@/lib/sync/email/schedule";
import { addBatch, autoCommitBatch, autoCommitBatches, describeAutoCommit, emptyOutcome, pendingPublishes } from "@/lib/sync/auto-commit";

let pass = 0, fail = 0;
const ok = (c: boolean, label: string) => { if (c) { pass++; console.log(`  ok   ${label}`); } else { fail++; console.error(` FAIL  ${label}`); } };
const read = (p: string) => readFileSync(p, "utf8").replace(/\r\n/g, "\n");
let finished = false;
process.on("beforeExit", () => { if (!finished) { console.error(" FAIL  the check ended before its summary line"); process.exitCode = 1; } });

type Answer = { data?: unknown; error?: { message: string } | null };
/** A stand-in for the service client: answers rpc() from a script, records every call and every write of the "owed" mark. */
function fake(script: Record<string, (args: Record<string, unknown>) => Answer>, pending: string[] = []) {
  const calls: { fn: string; args: Record<string, unknown> }[] = [];
  const marks: { id: string; owed: boolean }[] = [];
  const from = (table: string) => {
    const st: { update?: Record<string, unknown>; id?: string } = {};
    const b: Record<string, unknown> = {};
    const chain = () => b;
    Object.assign(b, {
      update: (v: Record<string, unknown>) => { st.update = v; return b; },
      select: chain, is: chain, not: chain, gte: chain, order: chain, limit: chain,
      eq: (_k: string, v: string) => { st.id = v; return b; },
      then: (res: (v: Answer) => void) => {
        if (table === "sync_batch" && st.update && st.id) marks.push({ id: st.id, owed: st.update["publish_pending_since"] !== null });
        res({ data: st.update ? null : pending.map((id) => ({ id })), error: null });
      },
    });
    return b;
  };
  const client = {
    rpc: async (fn: string, args: Record<string, unknown>) => {
      calls.push({ fn, args });
      const h = script[fn];
      if (!h) return { data: null, error: { message: `unexpected rpc ${fn}` } };
      const r = h(args);
      return { data: r.data ?? null, error: r.error ?? null };
    },
    from,
  } as unknown as SupabaseClient;
  return { client, calls, marks };
}

/** Every source file under the application's directories (for "who calls this" — a real walk, not a list). */
function walk(dir: string, out: string[] = []): string[] {
  for (const n of readdirSync(dir)) {
    if (n === "node_modules" || n.startsWith(".")) continue;
    const p = join(dir, n);
    if (statSync(p).isDirectory()) walk(p, out); else if (/\.(ts|tsx)$/.test(n)) out.push(p.replace(/\\/g, "/"));
  }
  return out;
}

const answer = (o: Record<string, unknown>): Answer => ({ data: { committed: false, clean: 0, inserted: 0, updated: 0, skipped: 0, held: 0, not_judged: 0, rejected_live: 0, other_sheets: 0, refused: [], status: "gated", ...o } });

async function main() {
  console.log("when it runs");
  {
    const v = JSON.parse(read("vercel.json")) as { crons: { path: string; schedule: string }[] };
    const mail = v.crons.filter((c) => c.path.startsWith("/api/cron/email-sync"));
    ok(CRON_WAKE_HOUR_UTC === 21 && RETRY_WAKE_HOUR_UTC === 23 && CRON_WAKE_TZ === "Asia/Riyadh", "the wake is 21:00 UTC, the second wake 23:00 UTC, the zone Riyadh");
    ok(mail.length === 2 && mail[0].path === "/api/cron/email-sync" && mail[0].schedule === "0 21 * * *", `vercel.json wakes the inbox sync at 21:00 UTC every day (${mail[0]?.schedule})`);
    ok(mail[1]?.path === "/api/cron/email-sync?attempt=retry" && mail[1].schedule === "0 23 * * *", "and a second time at 23:00 UTC");
    ok(utcHourToLocal(CRON_WAKE_HOUR_UTC, "Asia/Riyadh") === 0, "21:00 UTC is 00:00 in Riyadh");
    const cairo = utcHourToLocal(CRON_WAKE_HOUR_UTC, "Africa/Cairo");
    ok(cairo === 23 || cairo === 0, `in Cairo it reads 23:00 or 00:00 depending on the season (today: ${String(cairo).padStart(2, "0")}:00)`);
    ok(v.crons.every((c) => /^\d{1,2} \d{1,2} \* \* (\*|\d(-\d)?)$/.test(c.schedule)) && new Set(v.crons.map((c) => c.path)).size === v.crons.length,
      "every cron line names one minute and one hour (no every-N-minutes or every-N-hours expression), and no path is listed twice");

    const daily = { ...DEFAULT_SCHEDULE, enabled: true };
    ok(DEFAULT_SCHEDULE.hourUtc === CRON_WAKE_HOUR_UTC && DEFAULT_SCHEDULE.tz === CRON_WAKE_TZ && DEFAULT_SCHEDULE.autoCommit === true, "a new schedule starts on the wake hour, in Riyadh's zone, publishing");
    const slot = nextRunAt(daily, new Date("2026-11-30T10:00:00Z"))!;
    ok(slot.toISOString() === "2026-11-30T21:00:00.000Z", "a daily schedule's next run is the next 21:00 UTC");
    ok(isDue(slot, new Date("2026-11-30T21:00:00Z")) && isDue(slot, new Date("2026-11-30T21:59:00Z")) && !isDue(slot, new Date("2026-11-30T20:59:59Z")), "the slot is due at 21:00:00 sharp and any time after, not before");
    ok(nextRunAt(daily, new Date("2026-11-30T21:20:00Z"))!.toISOString() === "2026-12-01T21:00:00.000Z", "after a run it moves to the next day's wake");
    ok(isDue(new Date("2026-11-30T21:31:00Z"), new Date("2026-11-30T23:00:10Z")) && !isDue(new Date("2026-12-01T21:00:00Z"), new Date("2026-11-30T23:00:10Z")),
      "by the clock alone: a retry set for 21:31 is due at the 23:00 wake, and tomorrow's slot is not (the back-off itself is the database's: sync-schedule-outcome-check)");
    ok(describeSchedule(daily) === "Daily at 21:00 UTC (00:00 Asia/Riyadh)", `the daily label says both clocks (${describeSchedule(daily)})`);
    const weekly = describeSchedule({ ...daily, kind: "weekly", weekday: 1 });
    ok(weekly === "Every Monday at 21:00 UTC (Tuesday 00:00 Asia/Riyadh)" && describeSchedule({ ...daily, kind: "weekly", weekday: 6 }) === "Every Saturday at 21:00 UTC (Sunday 00:00 Asia/Riyadh)",
      `a weekly label names the day it is in Riyadh beside the UTC day (${weekly})`);
    ok(describeSchedule({ enabled: true, kind: "weekly", hourUtc: 6, intervalDays: 2, weekday: 5, tz: "Africa/Cairo", autoCommit: true }).startsWith("Every Friday at 06:00 UTC (0"), "and adds no day when the local day is the same");
    ok(specFromRow({ schedule_enabled: true }).autoCommit === true && specFromRow({ schedule_enabled: true, schedule_auto_commit: null }).autoCommit === true && specFromRow({ schedule_auto_commit: false }).autoCommit === false,
      "publishing is on unless the switch says off (a row from before the column existed follows the ruling)");

    const act = read("app/(admin)/admin/data-sync/settings-actions.ts");
    const set = act.slice(act.indexOf("export async function setEmailSchedule("), act.indexOf("// ── Intake health"));
    ok(/const hour = CRON_WAKE_HOUR_UTC;/.test(set) && /const tz = CRON_WAKE_TZ;/.test(set) && !/spec\.hourUtc/.test(set) && /schedule_auto_commit: clean\.autoCommit,/.test(set) && /autoCommit: spec\.autoCommit !== false/.test(set),
      "the save stores the wake hour whatever a caller sends, and the switch");
    ok(/const stillDue = sameCadence && !!was\?\.next_run_at && new Date\(was\.next_run_at\)\.getTime\(\) <= Date\.now\(\);/.test(set) && /const next = stillDue \? new Date\(was!\.next_run_at!\) : nextRunAt\(/.test(set),
      "saving the same cadence while a run is due (the wake may fire up to an hour late; a retry waits for the second wake) does not push it to tomorrow");
    ok(/schedule_tz, schedule_auto_commit, next_run_at"\)/.test(act), "the Connections screen reads the switch back");
    const ed = read("components/admin/data-sync/ScheduleEditor.tsx");
    ok(!/wakes hourly/.test(ed) && !/aria-label="Hour"/.test(ed) && /wakes once a day at 21:00 UTC — midnight in Riyadh/.test(ed) && /hourUtc: CRON_WAKE_HOUR_UTC, tz: CRON_WAKE_TZ/.test(ed),
      "the editor offers no hour and no longer says the scheduler wakes hourly");
    ok(/label="Publish clean rows automatically"/.test(ed) && /onChange=\{\(v\) => setSpec\(\(s\) => \(\{ \.\.\.s, autoCommit: v \}\)\)\}/.test(ed) && /and vessels wait in Review/.test(ed), "and carries the switch, saying what is published and what waits");
    ok(/const riyadhWeekday = \(spec\.weekday \+ 1\) % 7;/.test(ed) && /weekday: \(Number\(e\.target\.value\) \+ 6\) % 7/.test(ed) && [0, 1, 2, 3, 4, 5, 6].every((d) => ((((d + 6) % 7) + 1) % 7) === d),
      "a weekly schedule is picked by the day it is in Riyadh, and the conversion to the stored UTC day round-trips for all seven days");
  }

  console.log("the publisher's client side (the database is a stand-in here)");
  {
    const f = fake({
      fn_sync_commit_clean: (a) => a["p_batch_id"] === "b1" ? answer({ state: "published", committed: true, clean: 7, inserted: 5, updated: 2, held: 3, not_judged: 1, rejected_live: 1, other_sheets: 2, status: "partial" })
        : a["p_batch_id"] === "b2" ? answer({ state: "nothing_clean", held: 4 })
        : a["p_batch_id"] === "b3" ? answer({ state: "published", committed: true, clean: 3, inserted: 2, refused: [{ key: "EM-9", error: "ROUTE_GATE: no port" }], status: "partial" })
        : a["p_batch_id"] === "b4" ? answer({ state: "not_gated", status: "gate_failed" })
        : { error: { message: "canceling statement due to lock timeout" } },
    });
    const o = await autoCommitBatches(f.client, ["b1", "b2", "b1", "b3", "b4", "b5"]);
    ok(f.calls.map((c) => `${c.fn}:${c.args["p_batch_id"]}`).join() === "fn_sync_commit_clean:b1,fn_sync_commit_clean:b2,fn_sync_commit_clean:b3,fn_sync_commit_clean:b4,fn_sync_commit_clean:b5",
      "each batch is handed to the database's publisher once, in order — and that is the only function called");
    ok(o.inserted === 7 && o.updated === 2 && o.held === 7 && o.notJudged === 1 && o.rejectedLive === 1 && o.otherSheets === 2 && o.refused === 1 && o.batches.length === 5, "the totals are the database's figures, batch by batch");
    ok(o.batches[1].state === "nothing_clean" && !o.batches[1].pending && o.batches[1].error === null, "a batch with nothing clean is not a failure: it is settled, and waits in Review");
    ok(o.batches[2].refused.length === 1 && o.batches[2].refused[0].key === "EM-9" && !o.batches[2].pending && o.batches[2].inserted === 2, "a row the live table refused is reported with its reason; the batch is settled");
    ok(o.batches[3].state === "not_gated" && o.batches[3].pending && /gate has not run/.test(o.batches[3].error ?? ""), "a batch the gate did not run on is NOT reported as a clean publish of nothing: it is owed, with the reason");
    ok(o.batches[4].state === "error" && o.batches[4].pending && /lock timeout/.test(o.batches[4].error ?? "") && o.failed === 2 && !o.ok, "a lock wait or any error leaves the batch owed, and did not stop the others");
    ok(f.marks.filter((m) => m.owed).map((m) => m.id).join() === "b4,b5" && f.marks.filter((m) => !m.owed).map((m) => m.id).join() === "b1,b2,b3",
      "an owed batch is marked for the next wake; a settled one has its mark cleared");
    ok(/7 listing\(s\) added · 2 updated on the site; 7 row\(s\) held for a decision in Review; 1 row\(s\) not judged by the gate.*1 row\(s\) left alone because an administrator rejected or flagged.*2 vessel row\(s\) left for a reviewer; 1 row\(s\) refused by the live table.*2 batch\(es\) NOT published yet/.test(describeAutoCommit(o)),
      "the audit line names every kind of row that was not published, and the batches still owed");

    let t = 1000;
    const g = fake({ fn_sync_commit_clean: () => { t += 500; return answer({ state: "published", committed: true, inserted: 1, status: "committed" }); } });
    const late = await autoCommitBatches(g.client, ["b1", "b2", "b3"], 1400, () => t);
    ok(g.calls.length === 1 && late.batches[0].state === "published" && late.batches[1].state === "out_of_time" && late.batches[2].state === "out_of_time" && late.failed === 2 && g.marks.filter((m) => m.owed).length === 2,
      "no commit is started at or after the deadline: those batches stay staged, owed");
    const none = await autoCommitBatches(fake({}).client, []);
    ok(none.ok && none.batches.length === 0 && describeAutoCommit(none) === "nothing to publish", "nothing staged, nothing published");
    const thrown = { rpc: async () => { throw new Error("network down"); }, from: () => { throw new Error("network down"); } } as unknown as SupabaseClient;
    const bad = await autoCommitBatch(thrown, "b1");
    ok(bad.state === "error" && bad.pending && bad.error === "network down", "a call that throws — the mark's own write included — is caught and reported: the publisher never throws");
    const odd = await autoCommitBatch(fake({ fn_sync_commit_clean: () => ({ data: { inserted: 3 } }) }).client, "b1");
    ok(odd.state === "error" && odd.pending && odd.inserted === 0, "an answer without a state is not read as a publish");
    ok((await pendingPublishes(fake({}, ["p1", "p2"]).client)).join() === "p1,p2", "the batches still owed are read back for the next wake");
    const total = addBatch(addBatch(emptyOutcome(), late.batches[0]), late.batches[1]);
    ok(total.inserted === 1 && total.failed === 1 && !total.ok && total.batches.length === 2, "a run's figures are added up page by page");
  }

  console.log("the route and the run (the order of the steps, read from the source)");
  {
    const route = read("app/api/cron/email-sync/route.ts");
    const at = (x: string) => route.indexOf(x);
    ok(at("if (cfgErr) return NextResponse.json({ ok: false,") > 0 && at("if (cfgErr)") < at('skipped: "inbox disabled"') && /\{ status: 500 \}\);\n  const c = \(cfg \?\? null\)/.test(route),
      "a configuration that cannot be read answers 500 — it is not mistaken for a disabled inbox");
    ok(at("const ids = await pendingPublishes(sb);") > 0 && at("const ids = await pendingPublishes(sb);") < at('skipped: "not due"') && at("owed = await autoCommitBatches(sb, ids, t0 + OWED_BUDGET_MS);") < at('skipped: "not due"') && /action: "run\.email\.publish_retry"/.test(route),
      "batches owed from an earlier wake are tried at every wake, before the due check, and audited");
    ok(/const due = next === null \? true : isDue\(next\);/.test(route), "an enabled schedule with no next run is due (it would otherwise never run)");
    ok(/const publishing = spec\.autoCommit && !publishOff;/.test(route) && /url\.searchParams\.get\("publish"\) === "0"/.test(route) && /if \(!publishing\) return;/.test(route), "a page is published only when the switch is on and the call did not say ?publish=0");
    const iRun = at("await runEmailSync({"), iOn = at("onBatch: async (id) => {"), iCommit = at("const b = await autoCommitBatch(sb, id, t0 + PUBLISH_DEADLINE_MS);"), iSettle = at("await settler.finishStrict(sb, runId"), iSched = at('rpc("fn_sync_email_schedule_outcome"');
    ok(iRun > 0 && iOn > iRun && iCommit > iOn && iSettle > iCommit && iSched > iSettle, "inside the run each staged batch is published; then the job's record; then the schedule");
    const run = read("lib/sync/email/run.ts");
    const iLedger = run.indexOf("await d.markLedgerBatch(supabase, keys, result.batchId, ledgerLog);"), iHand = run.indexOf("await onBatch?.(result.batchId);"), iNext = run.indexOf("if (!fetched.hasMore) break;");
    ok(iLedger > 0 && iHand > iLedger && iNext > iHand && /onBatch\?: \(batchId: string\) => void \| Promise<void>;/.test(run),
      "the run AWAITS the hand-over of each page's batch before it reads the next page — so the next page's duplicate control sees the first one live");
    ok(/if \(!sinceOverride\) onMailWaiting\?\.\(\);/.test(run) && /onMailWaiting: \(\) => \{ mailWaiting = true; \}/.test(route) && /const keepSlot = mailWaiting && \(outcome === "success" \|\| outcome === "empty"\);/.test(route) && /p_outcome: keepSlot \? "skipped_lease" : outcome,/.test(route),
      "a run that stopped with mail still waiting keeps its slot, so the second wake continues instead of leaving the rest a day");
    ok(/const PUBLISH_DEADLINE_MS = 255_000;/.test(route) && /const RUN_BUDGET_PUBLISHING_MS = 200_000;/.test(route) && /const OWED_BUDGET_MS = 45_000;/.test(route) && /export const maxDuration = 300;/.test(route)
      && /\(publishing \? RUN_BUDGET_PUBLISHING_MS : RUN_BUDGET_MS\) - \(Date\.now\(\) - t0\)/.test(route),
      "the figures: no commit starts after 255 s of the function's 300, pages stop starting at 200 s less what the owed batches took (figures only — not a measurement)");
    ok(/ok: outcome !== "failed" && published\.ok,/.test(route) && /before it failed: \$\{publishedText\}/.test(route) && /still_owed: published\.failed/.test(route),
      "the audit row is not ok when a batch is still owed, a failed run's line says what was published before it failed, and the answer carries still_owed (the job row and the HTTP ok describe the SYNC, as before)");

    // who reaches the publisher: a real walk of the application, not a list of files
    const src = [...walk("app"), ...walk("lib"), ...walk("components"), ...walk("sdk")];
    const rpcUsers = src.filter((p) => /\.rpc\(\s*"fn_sync_commit_clean"/.test(read(p)));
    const libUsers = src.filter((p) => /from "@\/lib\/sync\/auto-commit"/.test(read(p)));
    ok(src.length > 300 && rpcUsers.join() === "lib/sync/auto-commit.ts" && libUsers.join() === "app/api/cron/email-sync/route.ts",
      `of ${src.length} source files, only the cron route reaches the publisher: a sync started by hand, the WhatsApp sweep and an upload never auto-commit`);
    const lib = read("lib/sync/auto-commit.ts");
    ok((lib.match(/\.rpc\(/g) ?? []).length === 1 && /rpc\("fn_sync_commit_clean", \{ p_batch_id: batchId \}\)/.test(lib) && (lib.match(/\.from\("([a-z_]+)"\)/g) ?? []).every((m) => m === '.from("sync_batch")') && !/mark_sync_batch_failed/.test(lib),
      "the publisher's only database function is fn_sync_commit_clean; its only direct write is the owed mark on sync_batch — it never marks a batch failed");
    ok((read("scripts/email-cron-check.ts").match(/\/api\/cron\/email-sync\?publish=0`/g) ?? []).length === 2, "the cron mechanics script calls the route with ?publish=0, so it cannot publish on a database with a real inbox");
  }

  console.log("the migration (its text; its behaviour is the database suite's)");
  {
    const up = readFileSync("supabase/migrations/20261130100000_sync_schedule_auto_commit.sql", "utf8"), down = readFileSync("supabase/rollback/20261130100000_sync_schedule_auto_commit_down.sql", "utf8");
    const smoke = read("supabase/tests/data_sync/auto_commit_smoke.sql");
    ok(!/\r/.test(up) && !/\r/.test(down) && !/\r/.test(readFileSync("supabase/tests/data_sync/auto_commit_smoke.sql", "utf8")), "the SQL files are LF only");
    ok(/add column if not exists schedule_auto_commit boolean not null default true;/.test(up) && /add column if not exists publish_pending_since timestamptz;/.test(up)
      && /drop column if exists schedule_auto_commit;/.test(down) && /drop column if exists publish_pending_since;/.test(down), "the switch and the owed mark are columns, removed by the DOWN");
    ok(/revoke all on function public\.fn_sync_commit_clean\(uuid\) from public, anon, authenticated;\ngrant execute on function public\.fn_sync_commit_clean\(uuid\) to service_role;/.test(up) && /drop function if exists public\.fn_sync_commit_clean\(uuid\);/.test(down),
      "fn_sync_commit_clean is service-role only and dropped by the DOWN");
    const fn = up.slice(up.indexOf("create or replace function public.fn_sync_commit_clean("), up.indexOf("comment on function public.fn_sync_commit_clean"));
    ok(/x\.target_table = 'cargo_listings' and x\.classification in \('new', 'updated'\) and not x\.stale and not x\.rejected/.test(fn) && /from public\.fn_sync_gate_stale\(p_batch_id\) g where g\.row_id = st\.id/.test(fn)
      && /l\.review_status::text in \('REJECTED', 'FLAGGED'\)/.test(fn),
      "clean is: a cargo row, new or updated, not stale by the gate's own test, and not a listing an administrator rejected or flagged");
    ok((fn.match(/public\.commit_sync_batch\(/g) ?? []).length === 2 && !/insert into public\.|delete from public\./.test(fn) && (fn.match(/update public\.(\w+)/g) ?? []).every((m) => /sync_staged_row|sync_batch/.test(m)),
      "it writes the live tables only through commit_sync_batch (the whole set, then row by row when the set is refused); its own updates touch staging rows and the batch");
    ok((fn.match(/if sqlstate like '40%' or sqlstate = '55P03' then raise; end if;/g) ?? []).length === 2, "a deadlock or a lock wait is never taken for a refusal: the call fails and the batch is owed");
    ok(/if b\.status not in \('gated', 'partial', 'failed'\) then/.test(fn) && /'state', 'not_gated'/.test(fn) && /'state', 'closed'/.test(fn), "a batch that is not gated, partial or failed is answered with a state, never published");
    ok(/asb\.sync_auto_commit_down/.test(down) && /SYNC_AUTO_COMMIT_DOWN_REFUSED/.test(down), "the DOWN refuses unless the caller says it knows");
    ok(/when not c\.schedule_enabled then c\.next_run_at/.test(up) && /when c\.next_run_at is not null and c\.next_run_at <= now\(\) then c\.next_run_at/.test(up) && /or \(c\.schedule_enabled and c\.next_run_at is null\);/.test(up),
      "the slot step: a schedule that is off gets no run, a run already due stays due, an enabled schedule with no next run gets one (proved on six states on a database, 30 Nov 2026 — not re-run here)");
    for (const a of ["A1", "A2", "A3", "A4", "A5", "A6", "A7", "A8", "A9", "A10", "A11"])
      ok(new RegExp(`raise exception '${a}:`).test(smoke), `the database suite asserts ${a}`);
    ok(/AUTO COMMIT SMOKE: ALL ASSERTIONS PASSED/.test(smoke) && /auto_commit_smoke\.sql/.test(read("scripts/classification-harness.sh")) && /20261130100000_sync_schedule_auto_commit\.sql/.test(read("scripts/classification-harness.sh"))
      && /20261130100000_sync_schedule_auto_commit_down\.sql/.test(read("scripts/classification-harness.sh")),
      "the harness runs the migration, the suite and the DOWN");
    const policy = read("lib/dq/policy.ts");
    const entry = policy.slice(policy.indexOf('{ id: "sync.auto_commit"'), policy.indexOf('{ id: "sync.console"'));
    ok(/"fn_sync_commit_clean"/.test(policy.slice(policy.indexOf("export const DQ_PUBLICATION_RPCS"), policy.indexOf("] as const;", policy.indexOf("export const DQ_PUBLICATION_RPCS")))) && /tables: \["cargo_listings"\]/.test(entry) && /file: "lib\/sync\/auto-commit\.ts"/.test(entry),
      "the write-path registry knows the publisher, and names the one table it publishes to");
  }

  finished = true;
  console.log(`\n${pass} passed, ${fail} failed`);
  if (fail) process.exit(1);
}
main().catch((e) => { console.error(e); process.exit(1); });

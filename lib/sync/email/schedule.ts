// Inbox sync cadence — one pure computation shared by the Connections editor
// (preview), setEmailSchedule() (stores next_run_at) and /api/cron/email-sync
// (decides whether a wake-up is a due run, then advances next_run_at).
//
// Everything is computed in UTC.
//
// 30 Nov 2026 (owner ruling): the inbox is synced every day at midnight in Riyadh. The site's scheduler
// (vercel.json) wakes the route ONCE a day, at CRON_WAKE_HOUR_UTC — a slot can only run at a wake, so the slot
// IS that hour and the editor no longer offers one. Riyadh keeps one offset all year, so the cron line never
// drifts; Cairo reads 23:00 in winter and 00:00 in summer. A second wake two hours later (RETRY_WAKE_HOUR_UTC)
// serves the bounded retry of a run that failed: it finds nothing due when the first one succeeded.

export type ScheduleKind = "daily" | "every_n_days" | "weekly";

export interface ScheduleSpec {
  enabled: boolean;
  kind: ScheduleKind;
  /** 0–23, UTC */
  hourUtc: number;
  /** every_n_days: 2–30 */
  intervalDays: number;
  /** weekly: 0 = Sunday … 6 = Saturday, UTC */
  weekday: number;
  /** IANA zone the hour was chosen in — display only */
  tz: string | null;
  /**
   * After a scheduled run, commit the rows that are clean — judged ok by the data-quality gate as they stand and
   * not held for a decision (owner ruling, 30 Nov 2026). Everything else waits in Review. On unless switched off.
   */
  autoCommit: boolean;
}

/** The UTC hour at which vercel.json wakes /api/cron/email-sync: 00:00 in Riyadh, all year. */
export const CRON_WAKE_HOUR_UTC = 21;
/** The second wake (vercel.json, ?attempt=retry): only a failed run's retry is due by then. */
export const RETRY_WAKE_HOUR_UTC = 23;
export const CRON_WAKE_TZ = "Asia/Riyadh";

export const DEFAULT_SCHEDULE: ScheduleSpec = { enabled: false, kind: "daily", hourUtc: CRON_WAKE_HOUR_UTC, intervalDays: 2, weekday: 1, tz: CRON_WAKE_TZ, autoCommit: true };

export const WEEKDAYS = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"];

const DAY = 86_400_000;
const atHourUtc = (d: Date, hour: number) => Date.UTC(d.getUTCFullYear(), d.getUTCMonth(), d.getUTCDate(), hour, 0, 0, 0);

/**
 * The first run strictly after `from` (default: now).
 * `anchor` — the previous scheduled run, so "every N days" keeps its rhythm
 * instead of restarting from today whenever the cron catches up late.
 */
export function nextRunAt(spec: ScheduleSpec, from: Date = new Date(), anchor: Date | null = null): Date | null {
  if (!spec.enabled) return null;
  const hour = Math.min(23, Math.max(0, Math.trunc(spec.hourUtc)));
  const fromMs = from.getTime();

  if (spec.kind === "daily") {
    let t = atHourUtc(from, hour);
    if (t <= fromMs) t += DAY;
    return new Date(t);
  }

  if (spec.kind === "weekly") {
    const wd = Math.min(6, Math.max(0, Math.trunc(spec.weekday)));
    let t = atHourUtc(from, hour) + ((wd - from.getUTCDay() + 7) % 7) * DAY;
    if (t <= fromMs) t += 7 * DAY;
    return new Date(t);
  }

  // every_n_days — step from the anchor when there is one, else from today
  const n = Math.min(30, Math.max(2, Math.trunc(spec.intervalDays)));
  let t = anchor ? atHourUtc(anchor, hour) : atHourUtc(from, hour);
  while (t <= fromMs) t += n * DAY;
  return new Date(t);
}

/**
 * What a scheduled wake-up actually did (workstream F, 21 Sep 2026). The cron
 * used to advance next_run_at "whatever the outcome", so a transient IMAP
 * failure on a weekly schedule waited a week, and a run refused because
 * another lease was active spent the slot without doing any work.
 *
 *   success        rows were staged
 *   empty          the inbox had nothing new — a real, complete run
 *   skipped_lease  another run held the inbox; nothing was fetched
 *   failed         the run reported an error
 *   forced         a manual ?force=1 call that was not due
 */
export type ScheduleOutcome = "success" | "empty" | "skipped_lease" | "failed" | "forced";

/**
 * Classify a RunSettler outcome. `skipped` is only emitted by the lease
 * refusal in runEmailSync, which is why it maps to skipped_lease.
 */
export function classifyRunOutcome(
  settle: { ok: boolean; rows: number | null; error?: string | null; meta?: Record<string, unknown> | null } | null | undefined,
  opts: { forced?: boolean; due?: boolean } = {},
): ScheduleOutcome {
  if (!settle) return "failed";
  if (!settle.ok) return "failed";
  if (settle.meta && (settle.meta as { skipped?: boolean }).skipped === true) return "skipped_lease";
  // a forced run that was NOT due does not own the slot, so it must not move it
  if (opts.forced && opts.due === false) return "forced";
  if (settle.meta && (settle.meta as { empty?: boolean }).empty === true) return "empty";
  return (settle.rows ?? 0) > 0 ? "success" : "empty";
}

/** Does this outcome move the normal cadence forward? */
export function outcomeAdvancesSchedule(o: ScheduleOutcome): boolean {
  return o === "success" || o === "empty";
}

/** Has a scheduled run come due? (tolerates the cron firing a little late) */
export function isDue(nextRun: Date | null | undefined, now: Date = new Date()): boolean {
  return !!nextRun && nextRun.getTime() <= now.getTime();
}

const two = (n: number) => String(n).padStart(2, "0");

/** "Daily at 02:00 UTC (05:00 Africa/Cairo)" — the label every surface shows. */
export function describeSchedule(spec: ScheduleSpec): string {
  if (!spec.enabled) return "Off";
  const utc = `${two(spec.hourUtc)}:00 UTC`;
  let local = "";
  if (spec.tz) {
    try {
      const probe = new Date(Date.UTC(2026, 0, 15, spec.hourUtc, 0, 0)); // a fixed day; only the wall-clock offset matters
      const fmt = new Intl.DateTimeFormat("en-GB", { hour: "2-digit", minute: "2-digit", timeZone: spec.tz, hour12: false });
      // a weekly slot late in the UTC day is already the NEXT day east of Greenwich (21:00 UTC Monday is 00:00
      // Tuesday in Riyadh): the label names that day, so it reads as the day the owner picked
      let day = "";
      if (spec.kind === "weekly") {
        const shift = Number(new Intl.DateTimeFormat("en-GB", { day: "numeric", timeZone: spec.tz }).format(probe)) - probe.getUTCDate();
        if (shift !== 0) day = `${WEEKDAYS[(((spec.weekday + (shift > 0 ? 1 : -1)) % 7) + 7) % 7]} `;
      }
      local = ` (${day}${fmt.format(probe)} ${spec.tz})`;
    } catch { local = ""; }
  }
  if (spec.kind === "daily") return `Daily at ${utc}${local}`;
  if (spec.kind === "weekly") return `Every ${WEEKDAYS[spec.weekday] ?? "Monday"} at ${utc}${local}`;
  return `Every ${spec.intervalDays} days at ${utc}${local}`;
}

/** Convert a wall-clock hour in `tz` to the UTC hour (today's offset). */
export function localHourToUtc(hourLocal: number, tz: string): number {
  try {
    const now = new Date();
    const parts = new Intl.DateTimeFormat("en-US", { timeZone: tz, hour: "2-digit", hour12: false, timeZoneName: "shortOffset" }).formatToParts(now);
    const off = parts.find((p) => p.type === "timeZoneName")?.value ?? "GMT";
    const m = /GMT([+-])(\d{1,2})(?::?(\d{2}))?/.exec(off);
    const sign = m?.[1] === "-" ? -1 : 1;
    const oh = m ? Number(m[2]) + Number(m[3] ?? 0) / 60 : 0;
    return ((Math.round(hourLocal - sign * oh) % 24) + 24) % 24;
  } catch {
    return hourLocal;
  }
}

/** Convert a UTC hour to the wall-clock hour in `tz` (today's offset). */
export function utcHourToLocal(hourUtc: number, tz: string): number {
  const back = localHourToUtc(0, tz);          // UTC hour that is local midnight
  return ((hourUtc - back) % 24 + 24) % 24;
}

/** Parse the stored row into a spec (tolerant of nulls from older rows). */
export function specFromRow(r: {
  schedule_enabled?: boolean | null; schedule_kind?: string | null; schedule_hour_utc?: number | null;
  schedule_interval_days?: number | null; schedule_weekday?: number | null; schedule_tz?: string | null;
  schedule_auto_commit?: boolean | null;
} | null | undefined): ScheduleSpec {
  if (!r) return DEFAULT_SCHEDULE;
  const kind = (["daily", "every_n_days", "weekly"] as const).includes(r.schedule_kind as ScheduleKind) ? (r.schedule_kind as ScheduleKind) : "daily";
  return {
    enabled: !!r.schedule_enabled,
    kind,
    hourUtc: Number.isFinite(Number(r.schedule_hour_utc)) ? Number(r.schedule_hour_utc) : CRON_WAKE_HOUR_UTC,
    intervalDays: Number.isFinite(Number(r.schedule_interval_days)) ? Number(r.schedule_interval_days) : 2,
    weekday: Number.isFinite(Number(r.schedule_weekday)) ? Number(r.schedule_weekday) : 1,
    tz: r.schedule_tz ?? null,
    // a row from before the column existed (null / undefined) follows the ruling: on
    autoCommit: r.schedule_auto_commit !== false,
  };
}

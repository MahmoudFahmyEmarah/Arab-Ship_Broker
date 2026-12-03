"use client";

// Connections → Circulation inbox → Schedule. Daily / every N days / weekly, at midnight in Riyadh (owner
// ruling, 30 Nov 2026): the site's scheduler wakes once a day at 21:00 UTC and a slot can only run at that
// wake, so there is no hour to pick. The preview line is the same computation the cron uses
// (lib/sync/email/schedule.ts), so what you see is what runs. The second switch decides whether a scheduled
// run also PUBLISHES its clean rows, or only stages them for Review.

import { useMemo, useState } from "react";
import { toast } from "sonner";
import { CalendarClock, Check } from "lucide-react";
import { setEmailSchedule } from "@/app/(admin)/admin/data-sync/settings-actions";
import {
  CRON_WAKE_HOUR_UTC, CRON_WAKE_TZ, describeSchedule, nextRunAt, WEEKDAYS,
  type ScheduleKind, type ScheduleSpec,
} from "@/lib/sync/email/schedule";
import { Btn, Seg, Switch, relTime, C } from "./ui";

export function ScheduleEditor({ initial, connectionEnabled, onSaved }: {
  initial: ScheduleSpec;
  connectionEnabled: boolean;
  onSaved: (spec: ScheduleSpec, nextRunAt: string | null) => void;
}) {
  const [spec, setSpec] = useState<ScheduleSpec>(initial);
  const [busy, setBusy] = useState(false);

  // the slot is the hour the scheduler wakes at — midnight in Riyadh
  const live = useMemo<ScheduleSpec>(() => ({ ...spec, hourUtc: CRON_WAKE_HOUR_UTC, tz: CRON_WAKE_TZ }), [spec]);
  // weekly: the stored weekday is the UTC day of the 21:00 slot; the owner picks the day it is in Riyadh (the next one)
  const riyadhWeekday = (spec.weekday + 1) % 7;
  const preview = useMemo(() => nextRunAt(live), [live]);
  const dirty = JSON.stringify(live) !== JSON.stringify(initial);

  const save = async () => {
    setBusy(true);
    const r = await setEmailSchedule(live);
    setBusy(false);
    if (!r.success) { toast.error(r.error); return; }
    toast.success(live.enabled ? `Schedule saved — next run ${r.data.nextRunAt ? relTime(r.data.nextRunAt) : "pending"}.` : "Schedule switched off.");
    onSaved(live, r.data.nextRunAt);
  };

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 10 }}>
      <div className="ds-row">
        <Switch
          checked={spec.enabled} disabled={!connectionEnabled || busy}
          onChange={(v) => setSpec((s) => ({ ...s, enabled: v }))}
          label="Run automatically"
        />
        <span className="ds-note">
          {!connectionEnabled ? "Enable the connection first." : spec.enabled ? "The scheduler wakes once a day at 21:00 UTC — midnight in Riyadh (23:00 in Cairo in winter, 00:00 in summer) — and may start up to an hour later. A run that fails, or stops with mail still waiting, continues at a second wake two hours after. Every run is logged to job_runs and the audit trail." : "Off — the inbox only syncs when you press Sync now."}
        </span>
      </div>

      {spec.enabled && (
        <>
          <div className="ds-row">
            <Seg<ScheduleKind>
              value={spec.kind} onChange={(k) => setSpec((s) => ({ ...s, kind: k }))}
              options={[{ value: "daily", label: "Every day" }, { value: "every_n_days", label: "Every N days" }, { value: "weekly", label: "Every week" }] as const}
            />
            {spec.kind === "every_n_days" && (
              <label className="ds-row" style={{ gap: 6, fontSize: 13, color: C.ink2 }}>
                every
                <input className="ds-input" type="number" min={2} max={30} style={{ width: 64 }} value={spec.intervalDays}
                  onChange={(e) => setSpec((s) => ({ ...s, intervalDays: Math.min(30, Math.max(2, Number(e.target.value) || 2)) }))} />
                days
              </label>
            )}
            {spec.kind === "weekly" && (
              <select className="ds-input" style={{ width: "auto" }} value={riyadhWeekday}
                onChange={(e) => setSpec((s) => ({ ...s, weekday: (Number(e.target.value) + 6) % 7 }))} aria-label="Weekday (Riyadh)">
                {WEEKDAYS.map((d, i) => <option key={d} value={i}>{d}</option>)}
              </select>
            )}
            <span className="ds-note">at 00:00 Riyadh time · 21:00 UTC{spec.kind === "weekly" ? ` (${WEEKDAYS[spec.weekday]} in UTC)` : ""}</span>
          </div>
          <div className="ds-row">
            <Switch
              checked={spec.autoCommit} disabled={busy}
              onChange={(v) => setSpec((s) => ({ ...s, autoCommit: v }))}
              label="Publish clean rows automatically"
            />
            <span className="ds-note">
              {spec.autoCommit
                ? "After each scheduled run, cargo listings that pass the data-quality gate are committed and the site updates by itself. Rows held for a decision (a possible duplicate, a new listing under an unknown commodity, an unknown port), rows the gate blocked, listings an administrator rejected or flagged, and vessels wait in Review. Each batch can still be undone."
                : "Off — a scheduled run only stages. Nothing reaches the site until someone commits the batch in Review."}
            </span>
          </div>
          <div className="ds-row" style={{ fontSize: 13, color: C.ink }}>
            <CalendarClock size={15} color={C.brass} />
            <span><strong>{describeSchedule(live)}</strong>{preview ? ` — next run ${relTime(preview.toISOString())} (${preview.toISOString().slice(0, 16).replace("T", " ")} UTC)` : ""}</span>
          </div>
        </>
      )}

      <div>
        <Btn size="sm" kind="primary" icon={<Check size={14} />} busy={busy} disabled={!dirty && initial.enabled === spec.enabled} onClick={save}>
          Save schedule
        </Btn>
      </div>
    </div>
  );
}

"use client";

// Topbar pill: a data-quality run in progress survives navigation. Polls the
// active run every few seconds WHILE one is active; with none, it checks once a
// minute, and a hidden tab does not poll at all (each poll is a server call on
// every admin page).
import * as React from "react";
import Link from "next/link";
import { usePathname } from "next/navigation";
import { getActiveRunSummary } from "@/app/(admin)/admin/data-quality/pill-actions";

const ACTIVE_MS = 6000;
const IDLE_MS = 60000;

export function DqRunPill() {
  const pathname = usePathname();
  const [run, setRun] = React.useState<Awaited<ReturnType<typeof getActiveRunSummary>>>(null);
  React.useEffect(() => {
    let alive = true;
    let timer: ReturnType<typeof setTimeout> | undefined;
    const schedule = (active: boolean) => { if (alive) timer = setTimeout(tick, active ? ACTIVE_MS : IDLE_MS); };
    const tick = async () => {
      if (document.hidden) { schedule(false); return; }
      let active = false;
      try { const r = await getActiveRunSummary(); if (alive) setRun(r); active = !!r; } catch { /* pill is decorative */ }
      schedule(active);
    };
    const onVisible = () => { if (!document.hidden) { clearTimeout(timer); void tick(); } };
    document.addEventListener("visibilitychange", onVisible);
    void tick();
    return () => { alive = false; clearTimeout(timer); document.removeEventListener("visibilitychange", onVisible); };
  }, [pathname]);
  if (!run) return null;
  if (pathname?.startsWith("/admin/data-quality") && new URLSearchParams(typeof window !== "undefined" ? window.location.search : "").get("tab") === "progress") return null;
  return (
    <Link href={`/admin/data-quality?tab=progress&run=${run.id}`} className="dq-pill" title="A data-quality run is in progress — open the live progress screen">
      <span className="dq-pill__dot" style={run.status === "paused" ? { animation: "none", background: "var(--asb-amber)" } : undefined} />
      <span>{run.status === "paused" ? "Paused" : "Run"} {run.pct}% · {run.done}/{run.total} batches</span>
      <span className="dq-pill__bar"><span style={{ width: `${run.pct}%` }} /></span>
    </Link>
  );
}

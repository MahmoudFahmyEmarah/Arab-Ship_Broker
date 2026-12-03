"use client";

// The pieces every Manual Review queue shares: the list frame, the status filter, the modal shell and the form
// styles. Moved out of ManualReviewView (25 Nov 2026) when the sender and commodity-mapping screens got their
// own files; nothing here holds state.

import { useEffect, useRef } from "react";
import { Loader2, X } from "lucide-react";
import { Badge, Card, Seg, C } from "./ui";

export const spin: React.CSSProperties = { animation: "ds-spin 1s linear infinite" };
export const listStyle: React.CSSProperties = {
  border: "2px ridge var(--asb-line)", borderRadius: "var(--r-soft-16)", overflow: "hidden",
  background: C.card, boxShadow: "var(--sh-card)",
};
export const iconChip: React.CSSProperties = {
  width: 34, height: 34, borderRadius: "var(--r-soft-10)", background: C.brassBg, color: C.brassDeep,
  display: "flex", alignItems: "center", justifyContent: "center", flex: "none",
};
export const rowStyle = (i: number): React.CSSProperties => ({
  display: "flex", alignItems: "center", gap: 14, flexWrap: "wrap",
  padding: "12px 16px", borderTop: i ? "1px solid var(--ccx-line2)" : "none",
});

export const fieldStyle: React.CSSProperties = { width: "100%", padding: "8px 10px", borderRadius: 7, border: `1px solid ${C.line}`, font: "inherit", fontSize: 13.5, color: C.ink, background: C.card };
export const labelStyle: React.CSSProperties = { fontSize: 12, fontWeight: 600, color: C.ink2, marginBottom: 5, display: "block" };
export const hintStyle: React.CSSProperties = { fontSize: 12, color: C.ink3, marginTop: 6, lineHeight: 1.5 };
export const choiceStyle = (on: boolean): React.CSSProperties => ({
  flex: 1, padding: "11px 13px", borderRadius: 9, cursor: "pointer", textAlign: "left",
  border: `1px solid ${on ? C.brass : C.line}`, background: on ? C.brassBg : C.card, font: "inherit",
});

const cap = (s: string) => s.charAt(0).toUpperCase() + s.slice(1);

export function StatusFilter({ status, setStatus, mapped }: { status: string; setStatus: (s: string) => void; mapped: string }) {
  return (
    <div style={{ marginBottom: 12 }}>
      <Seg
        value={status} onChange={setStatus}
        options={["pending", mapped, "ignored"].map((s) => ({ value: s, label: cap(s) }))}
      />
    </div>
  );
}

export function StatusPill({ status, good }: { status: string; good: string }) {
  return <Badge tone={status === good ? "new" : "neutral"}>{status}</Badge>;
}

export function Loading() { return <div className="ds-empty"><Loader2 size={20} className="ds-spin" /></div>; }

export function Empty({ icon, text }: { icon: React.ReactNode; text: string }) {
  return (
    <Card>
      <div className="ds-empty">
        <div style={{ opacity: 0.4, marginBottom: 8 }}>{icon}</div>
        {text}
      </div>
    </Card>
  );
}

/**
 * A list to pick ONE row from. Two things a plain <select size> gets wrong (found in the browser, 25 Nov 2026):
 *   • with nothing chosen, React marks the first row as selected — it LOOKS chosen, and clicking it fires no
 *     change, so the form stays disabled on the very row the reviewer wants. Nothing chosen must show nothing.
 *   • a row chosen and then filtered out of sight by the search would still be submitted. A choice that is no
 *     longer on screen is dropped.
 */
export function PickList({ label, value, onChange, options }: { label: string; value: string; onChange: (v: string) => void; options: { value: string; label: string }[] }) {
  const ref = useRef<HTMLSelectElement>(null);
  const visible = options.some((o) => o.value === value);
  useEffect(() => { if (ref.current && !visible) ref.current.selectedIndex = -1; });
  useEffect(() => { if (value && !visible) onChange(""); }, [value, visible, onChange]);
  return (
    <select ref={ref} aria-label={label} size={8} value={visible ? value : ""} onChange={(e) => onChange(e.target.value)} style={{ ...fieldStyle, padding: 4, height: "auto" }}>
      {options.map((o) => <option key={o.value} value={o.value}>{o.label}</option>)}
    </select>
  );
}

/** A choice between two ways out, as in the port queue: a title and one line of what it means. */
export function Choice({ on, onClick, title, text }: { on: boolean; onClick: () => void; title: string; text: string }) {
  return (
    <button type="button" onClick={onClick} style={choiceStyle(on)} aria-pressed={on}>
      <div style={{ fontSize: 13.5, fontWeight: 600, color: on ? C.brassDeep : C.navy }}>{title}</div>
      <div style={{ fontSize: 12, color: C.ink3, marginTop: 3, lineHeight: 1.45 }}>{text}</div>
    </button>
  );
}

export function ModalShell({ innerRef, title, subtitle, onClose, children }: { innerRef: React.RefObject<HTMLDivElement | null>; title: string; subtitle?: string; onClose: () => void; children: React.ReactNode }) {
  return (
    <div ref={innerRef} onMouseDown={(e) => { if (e.target === innerRef.current) onClose(); }}
      style={{ position: "fixed", inset: 0, background: "rgba(10,26,47,.34)", zIndex: 60, display: "flex", alignItems: "center", justifyContent: "center", padding: 20 }}>
      <div role="dialog" aria-modal="true" aria-label={title} style={{ width: "min(560px, 96vw)", maxHeight: "92vh", overflowY: "auto", background: C.card, borderRadius: "var(--r-soft-16)", border: "2px ridge var(--asb-line)", boxShadow: "var(--sh-dropdown)" }}>
        <div style={{ display: "flex", alignItems: "flex-start", gap: 12, padding: "16px 20px", borderBottom: "1px solid var(--ccx-line2)" }}>
          <div style={{ flex: 1, minWidth: 0 }}>
            <div className="ds-drawer__title">{title}</div>
            {subtitle && <div className="ds-drawer__sub">{subtitle}</div>}
          </div>
          <button type="button" onClick={onClose} className="ds-close" aria-label="Close"><X size={16} /></button>
        </div>
        <div style={{ padding: "20px 22px" }}>{children}</div>
      </div>
    </div>
  );
}

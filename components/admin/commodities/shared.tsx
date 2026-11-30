"use client";

// Admin → Commodities — the pieces the rules editor's screens share: the words for a rule field, how a value is
// shown, the preview of a change and the "say why" form every change ends with. No state of its own beyond the
// form; no colours of its own — the admin token classes (admin.css / admin-dq.css) carry them.
import * as React from "react";
import type { ChangeOutcome, RulePreview } from "@/app/(admin)/admin/commodities/rules-actions";

export const REGIMES = [
  { value: "GRAIN", label: "GRAIN — International Grain Code", code: "GRAIN" },
  { value: "IMSBC", label: "IMSBC — solid bulk cargo with a schedule", code: "" },
  { value: "CSS", label: "CSS — stowed and secured (packed, steel, units)", code: "" },
  { value: "MULTI-PARCEL", label: "MULTI-PARCEL — several commodities in one order", code: "MULTI" },
] as const;
export const GROUPS = ["A", "B", "C", "A and B"] as const;
export const CSS_CODES = Array.from({ length: 12 }, (_, i) => `CSS-${String(i + 1).padStart(2, "0")}`);

export const FIELD_LABEL: Record<string, string> = {
  canonical_name: "Name", regime: "Regime", official_code: "Code", hazard_group: "IMSBC group", family: "Family",
  default_packing: "Default packing", dry_css: "Traded as dry bulk", ref_note: "Reference note", display_aliases: "Aliases",
  is_active: "In use", cargo_type: "Cargo type",
};
export const KIND_LABEL: Record<string, string> = {
  create: "Added", edit: "Edited", rename: "Renamed", aliases: "Aliases", retire: "Retired", reactivate: "Back in use",
  merge: "Merged", revert: "Reverted", review: "Manual Review",
};

export const plural = (n: number, one: string, many = `${one}s`) => `${n.toLocaleString("en-GB")} ${n === 1 ? one : many}`;

/** A rule value as a reader would say it. */
export function fmtValue(v: unknown): string {
  if (v === null || v === undefined || v === "") return "—";
  if (typeof v === "boolean") return v ? "yes" : "no";
  if (Array.isArray(v)) return v.length ? v.join(", ") : "none";
  return String(v);
}

export function Note({ tone = "info", children }: { tone?: "info" | "warn" | "error" | "ok"; children: React.ReactNode }) {
  const cls = tone === "error" ? "adm-alert adm-alert--error" : tone === "ok" ? "adm-alert adm-alert--success" : "adm-alert";
  const style: React.CSSProperties = { margin: 0, lineHeight: 1.55, ...(tone === "warn" ? { borderColor: "var(--adm-amber-bd)", background: "var(--adm-amber-bg)", color: "var(--adm-amber-fg)" } : {}) };
  return <div className={cls} role={tone === "error" ? "alert" : "status"} style={style}>{children}</div>;
}

/** What a change would do, in the reader's words. Shown before anything is saved (owner ruling 1). */
export function PreviewPanel({ p, isNew, revert }: { p: RulePreview; isNew?: boolean; /** a revert re-classifies every listing that is not at what the restored rule says */ revert?: boolean }) {
  if (p.errors.length)
    return <Note tone="error"><strong>This cannot be saved yet.</strong><ul style={{ margin: "4px 0 0", paddingLeft: 18 }}>{p.errors.map((e) => <li key={e}>{e.charAt(0).toUpperCase() + e.slice(1)}</li>)}</ul></Note>;
  const l = p.listings;
  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 8 }}>
      <Note>
        {!isNew && <div><strong>{revert ? "Goes back:" : "Changes:"}</strong> {p.fields.length ? p.fields.map((f) => FIELD_LABEL[f] ?? f).join(", ") : "nothing"}</div>}
        {revert && l && l.listings > 0 ? (
          <div>
            <strong>{plural(l.listings, "listing")}</strong> {l.listings === 1 ? "carries" : "carry"} this commodity today ({l.open.toLocaleString("en-GB")} open).{" "}
            {l.differs > 0
              ? <><strong>{plural(l.differs, "listing")}</strong> {l.differs === 1 ? "is" : "are"} not at what the restored rule says and would be re-classified at once — the ones that arrived after the change included. Their matches refresh.</>
              : <>All of them are already at what the restored rule says.</>}
          </div>
        ) : l && l.listings > 0 ? (
          <div>
            <strong>{plural(l.listings, "listing")}</strong> {l.listings === 1 ? "carries" : "carry"} this commodity ({l.open.toLocaleString("en-GB")} open).{" "}
            {l.wouldChange > 0
              ? <><strong>{plural(l.wouldChange, "listing")}</strong> would be re-classified at once: {[
                  l.cargoType ? `${l.cargoType} change cargo type` : "", l.grain ? `${l.grain} change the grain flag` : "",
                  l.regime ? `${l.regime} change regime or code` : "", l.packing ? `${l.packing} change packing` : "",
                ].filter(Boolean).join(", ") || "family or name only"}. Their matches refresh.</>
              : <>None of them would be re-classified by this change.</>}
            {l.sampleRefs.length > 0 && <div className="dq-muted num" style={{ marginTop: 2 }}>{l.sampleRefs.join(" · ")}</div>}
          </div>
        ) : !isNew && <div>No listing carries this commodity.</div>}
        {isNew && p.newlyMatching === 0 && <div>No listing carries this name yet. From now on a message that uses it resolves to this commodity.</div>}
        {p.newlyMatching > 0 && <div><strong>{plural(p.newlyMatching, "listing")}</strong> that {p.newlyMatching === 1 ? "carries" : "carry"} one of the new names and no commodity yet would be linked.</div>}
        {p.aliasesRemoved.length > 0 && <div>Removing a name ({p.aliasesRemoved.join(", ")}) applies to future messages only: a listing already classified keeps its commodity.</div>}
        {p.stagedRows > 0 && <div>{plural(p.stagedRows, "row")} of open batches would be re-classified and judged again by the gate.</div>}
      </Note>
      {p.gate?.blocked && <Note tone="error"><strong>Data quality would refuse this rule:</strong> {p.gate.text}</Note>}
    </div>
  );
}

/**
 * The end of every change: why (required — it is what the history shows), the commodity's name typed when the
 * change touches more than the threshold of listings (owner ruling, 26 Nov 2026), and the button.
 */
export function ConfirmChange({ label, danger, busy, needsName, onSubmit, onCancel, noteOptional, placeholder }: {
  label: string; danger?: boolean; busy: boolean; needsName: { name: string; listings: number } | null;
  onSubmit: (note: string, typedName: string) => void; onCancel?: () => void; noteOptional?: boolean; placeholder?: string;
}) {
  const uid = React.useId();   // several of these can be on one page (a drawer over the list)
  const [note, setNote] = React.useState("");
  const [typed, setTyped] = React.useState("");
  const blocked = busy || (!noteOptional && !note.trim()) || (!!needsName && typed.trim() !== needsName.name);
  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 10 }}>
      <div className="adm-field">
        <label className="adm-field__label" htmlFor={`${uid}-why`}>Why{noteOptional ? " (optional)" : " — shown in the history"}</label>
        <textarea id={`${uid}-why`} className="adm-textarea" rows={2} maxLength={1000} value={note} onChange={(e) => setNote(e.target.value)} placeholder={placeholder ?? "e.g. owner ruling of 26 Nov: bagged by default"} />
      </div>
      {needsName && (
        <div className="adm-field">
          <label htmlFor={`${uid}-typed`} style={{ fontSize: 12, fontWeight: 600, color: "var(--adm-ink)" }}>This touches {needsName.listings.toLocaleString("en-GB")} listings — type <span style={{ fontFamily: "var(--asb-font-mono, monospace)" }}>{needsName.name}</span> exactly to confirm</label>
          <input id={`${uid}-typed`} data-testid="rule-typed-name" className="adm-input" value={typed} onChange={(e) => setTyped(e.target.value)} autoComplete="off" />
        </div>
      )}
      <div style={{ display: "flex", gap: 6, justifyContent: "flex-end" }}>
        {onCancel && <button type="button" className="adm-btn ghost" onClick={onCancel} disabled={busy}>Cancel</button>}
        <button type="button" className={`adm-btn ${danger ? "reject" : "primary"}`} disabled={blocked} onClick={() => onSubmit(note.trim(), typed.trim())}>{busy ? "Working…" : label}</button>
      </div>
    </div>
  );
}

/** What saving a previewed change does to listings, for the button: "re-classify 2 listings", "link 1 listing", both, or "". */
export function changeVerb(p: RulePreview): string {
  const re = p.listings?.wouldChange ?? 0, link = p.newlyMatching;
  return [re ? `re-classify ${plural(re, "listing")}` : "", link ? `link ${plural(link, "listing")}` : ""].filter(Boolean).join(" and ");
}

/** The rule fields in the order a reader expects them, whatever order a statement stores them in. */
export const FIELD_ORDER = ["canonical_name", "regime", "official_code", "hazard_group", "family", "default_packing", "dry_css", "cargo_type", "display_aliases", "is_active", "ref_note"];
export const byFieldOrder = (a: string, b: string) => (FIELD_ORDER.indexOf(a) + 100) % 100 - (FIELD_ORDER.indexOf(b) + 100) % 100;

/** What a saved change did, in one line for the toast. */
export function describeOutcome(o: ChangeOutcome, lead: string): string {
  const parts = [
    o.listingsChanged ? `${plural(o.listingsChanged, "listing")} re-classified` : "no listing re-classified",
    o.cargoTypeChanged ? `${o.cargoTypeChanged} changed cargo type` : "",
    o.listingsLinked ? `${o.listingsLinked} linked` : "",
    o.listingsRestored ? `${o.listingsRestored} restored` : "",
    o.listingsLeft ? `${o.listingsLeft} left as they are (changed since)` : "",
    o.heldReleased ? `${plural(o.heldReleased, "held row")} released` : "",
    o.rowsHeldAgain ? `${plural(o.rowsHeldAgain, "row")} held again` : "",
    o.staged.rows ? `${plural(o.staged.rows, "row")} of open batches judged again` : "",
    o.twins ? `${plural(o.twins, "identity", "identities")} now shared by two listings — see Data Sync → Manual Review → Senders → Same cargo twice` : "",
  ].filter(Boolean).join(" · ");
  return `${lead} — ${parts}.${o.refVersion ? ` Reference version ${o.refVersion}.` : ""}`;
}

/** What went less than well in a change that was saved: said, never swallowed. */
export function outcomeWarnings(o: ChangeOutcome): string[] {
  const w: string[] = [];
  if (o.skipped.length) w.push(`${plural(o.skipped.length, "listing")} could not be re-classified and ${o.skipped.length === 1 ? "was" : "were"} left as ${o.skipped.length === 1 ? "it is" : "they are"}: ${o.skipped.slice(0, 5).map((s) => `${s.ref ?? "—"} (${s.error})`).join("; ")}`);
  if (o.staged.error || o.staged.failed) w.push(`The rule is saved, but ${o.staged.failed ? plural(o.staged.failed, "row") : "some rows"} of open batches could not be brought to it${o.staged.error ? ` (${o.staged.error})` : ""}. Their commit is refused until they are — use “Try again”.`);
  else if (o.staged.notRechecked) w.push(`${plural(o.staged.notRechecked, "row")} of open batches could not be judged again by the gate; their commit is refused until they are — use “Try again”.`);
  return w;
}

/** Did the pass over the rows of open batches leave something to run again? */
export const stagedIncomplete = (o: ChangeOutcome): boolean => !!o.staged.error || o.staged.failed > 0 || o.staged.notRechecked > 0;

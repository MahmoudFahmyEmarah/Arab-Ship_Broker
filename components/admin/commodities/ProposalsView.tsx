"use client";

// Admin → Commodities → Proposed changes (owner ruling 3, 25 Nov 2026).
//
// The workbook's classification sheet and the Database view may still SAY what a rule should be; neither writes
// it. What they say that differs from the platform waits here. Approving is an ordinary versioned change — the
// same preview, the same note, the same typed name above 25 listings — and can be reverted from the commodity's
// History. Rejecting is remembered: the same statement from the same source is not asked again.
import * as React from "react";
import { decideProposal, listProposals, previewRule, type ChangeOutcome, type ProposalView, type RulePatch, type RulePreview } from "@/app/(admin)/admin/commodities/rules-actions";
import { Badge, Empty, Loading, Seg, fmtDateTime } from "@/components/admin/data-quality/ui";
import { CSS_CODES, ConfirmChange, FIELD_LABEL, GROUPS, Note, PreviewPanel, byFieldOrder, changeVerb, fmtValue } from "./shared";

const SOURCE = { workbook: "Workbook · classification sheet", "database-view": "Database view" } as const;
const STATUS_BADGE: Record<string, string> = { pending: "pending", applied: "live", rejected: "rejected", superseded: "expired", reverted: "amber" };
const same = (a: unknown, b: unknown) => JSON.stringify(a ?? null) === JSON.stringify(b ?? null) || String(a ?? "").trim().toLowerCase() === String(b ?? "").trim().toLowerCase();

export function ProposalsView({ canEdit, families, packing, onDecided, onCount }: {
  canEdit: boolean; families: string[]; packing: string[];
  onDecided: (msg: string, o: ChangeOutcome | null) => void; onCount: (pending: number) => void;
}) {
  const [which, setWhich] = React.useState<"pending" | "decided">("pending");
  const [rows, setRows] = React.useState<ProposalView[] | null>(null);
  const [error, setError] = React.useState<string | null>(null);
  const [open, setOpen] = React.useState<string | null>(null);
  const [tick, setTick] = React.useState(0);

  React.useEffect(() => {
    let off = false;
    setRows(null);
    (async () => {
      const r = await listProposals(which);
      if (off) return;
      if (!r.success) { setError(r.error); return; }
      setError(null); setRows(r.data);
      if (which === "pending") onCount(r.data.length);
    })();
    return () => { off = true; };
  }, [which, tick]); // eslint-disable-line react-hooks/exhaustive-deps

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 12 }}>
      <div style={{ display: "flex", gap: 10, alignItems: "center", flexWrap: "wrap" }}>
        <Seg options={[{ id: "pending", label: "Waiting" }, { id: "decided", label: "Decided" }]} value={which} onChange={(v) => { setWhich(v); setOpen(null); }} />
        <span className="dq-muted" style={{ flex: 1, minWidth: 220 }}>
          What the workbook&apos;s classification sheet or the Database view says differently from the platform. Nothing here is applied until it is approved.
        </span>
      </div>
      {error && <Note tone="error">{error}</Note>}
      {!rows && !error && <Loading label="Reading the proposed changes…" />}
      {rows && rows.length === 0 && (
        <Empty title={which === "pending" ? "Nothing is waiting" : "Nothing has been decided yet"}>
          {which === "pending" ? "A workbook whose classification sheet says what the platform says queues nothing." : "Approved and rejected proposals are listed here."}
        </Empty>
      )}
      {rows?.map((p) => (
        <ProposalCard key={p.id} p={p} canEdit={canEdit} families={families} packing={packing} open={open === p.id} onOpen={() => setOpen(open === p.id ? null : p.id)}
          onDecided={(msg, o) => { setOpen(null); setTick((t) => t + 1); onDecided(msg, o); }} />
      ))}
    </div>
  );
}

function ProposalCard({ p, canEdit, families, packing, open, onOpen, onDecided }: {
  p: ProposalView; canEdit: boolean; families: string[]; packing: string[]; open: boolean; onOpen: () => void;
  onDecided: (msg: string, o: ChangeOutcome | null) => void;
}) {
  const isNew = !p.commodity;
  const stated = Object.keys(p.statement).sort(byFieldOrder);
  // a new name: the sheet states regime, code and group — family and default packing are the reviewer's to give
  const [family, setFamily] = React.useState("");
  const [pack, setPack] = React.useState("Unverified");
  // … and, for any name, the code or the IMSBC group when the source left them out or in doubt
  const [code, setCode] = React.useState("");
  const [group, setGroup] = React.useState("");
  const [preview, setPreview] = React.useState<RulePreview | null>(null);
  const [busy, setBusy] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);
  const [needsName, setNeedsName] = React.useState<{ name: string; listings: number } | null>(null);
  const [rejecting, setRejecting] = React.useState(false);

  const regime = String(p.statement.regime ?? p.commodity?.current["regime"] ?? "");
  const overrides = React.useMemo<RulePatch>(() => ({
    ...(isNew && !p.statement.family ? { family } : {}),
    ...(isNew && !p.statement.default_packing ? { default_packing: pack } : {}),
    ...(code.trim() ? { official_code: code.trim() } : {}),
    ...(group && regime === "IMSBC" ? { hazard_group: group } : {}),
  }), [isNew, p.statement, family, pack, code, group, regime]);
  const needsFamily = isNew && !p.statement.family && !family;

  React.useEffect(() => {
    // whatever was previewed before is for other values: it is not shown, and cannot be approved, while this one is read
    setPreview(null);
    if (!open || p.status !== "pending" || needsFamily) return;
    let off = false;
    (async () => {
      const r = await previewRule(p.commodity?.id ?? null, { ...(isNew ? { canonical_name: p.name } : {}), ...(p.statement as RulePatch), ...overrides });
      if (off) return;
      if (!r.success) { setError(r.error); return; }
      setError(null); setPreview(r.data);
      setNeedsName(r.data.affected > r.data.typedAbove ? { name: p.commodity?.name ?? p.name, listings: r.data.affected } : null);
    })();
    return () => { off = true; };
  }, [open, p, isNew, overrides, needsFamily]);

  const decide = async (decision: "approve" | "reject", note: string, typed: string) => {
    setBusy(true); setError(null);
    const r = await decideProposal(p.id, { decision, overrides: decision === "approve" ? overrides : null, note: note || null, expectedRev: p.commodity?.ruleRev ?? null, typedName: typed || null });
    setBusy(false);
    if (!r.success) { setError(r.error); if (r.needsName) setNeedsName(r.needsName); return; }
    onDecided(decision === "reject" ? `Rejected what was said about “${p.name}” — the same statement will not be asked again.`
      : r.data.changed ? `Approved: ${p.commodity?.name ?? p.name}` : `Closed — the platform already says this about “${p.name}”.`, r.data.outcome);
  };

  return (
    <div className="adm-card" style={{ padding: "12px 14px", display: "flex", flexDirection: "column", gap: 8 }}>
      <div style={{ display: "flex", gap: 8, alignItems: "center", flexWrap: "wrap" }}>
        <strong style={{ fontSize: 13, color: "var(--asb-navy)" }}>{p.name}</strong>
        {p.commodity && p.commodity.name.toLowerCase() !== p.name.toLowerCase() && <span className="dq-muted">a name of {p.commodity.name}</span>}
        {isNew && p.status === "pending" && <Badge cls="amber">not in the catalogue</Badge>}
        {p.status !== "pending" && <Badge cls={STATUS_BADGE[p.status] ?? "closed"}>{p.status}</Badge>}
        <span style={{ flex: 1 }} />
        <span className="dq-muted">{SOURCE[p.source]}{p.fileName ? ` · ${p.fileName}` : ""} · {p.seenCount > 1 ? `said ${p.seenCount} times, last ` : ""}{fmtDateTime(p.lastSeen)}</span>
      </div>
      <div className="adm-table" style={{ overflow: "visible" }}>
        <table>
          <thead><tr><th style={{ width: 150 }}>Field</th><th>The platform says</th><th>The {p.source === "workbook" ? "sheet" : "Database view"} says</th></tr></thead>
          <tbody>
            {stated.map((k) => {
              const cur = p.commodity?.current[k];
              const differs = isNew || !same(cur, p.statement[k]);
              return (
                <tr key={k} className="no-hover">
                  <td>{FIELD_LABEL[k] ?? k}</td>
                  <td style={{ color: "var(--adm-muted)" }}>{isNew ? "—" : fmtValue(cur)}</td>
                  <td style={differs ? { fontWeight: 600, color: "var(--adm-ink)" } : { color: "var(--adm-muted)" }}>{fmtValue(p.statement[k])}{!differs && " (same)"}</td>
                </tr>
              );
            })}
          </tbody>
        </table>
      </div>
      {p.status !== "pending" ? (
        <div className="dq-muted">{p.decidedBy ?? "—"} · {fmtDateTime(p.decidedAt)}{p.decisionNote ? ` · “${p.decisionNote}”` : ""}</div>
      ) : !canEdit ? (
        <div className="dq-muted">Only the owner or a super admin decides a proposed change.</div>
      ) : !open ? (
        <div style={{ display: "flex", justifyContent: "flex-end" }}><button type="button" className="adm-btn small primary" onClick={onOpen}>Review</button></div>
      ) : (
        <div style={{ borderTop: "0.5px solid var(--asb-gray-200)", paddingTop: 10, display: "flex", flexDirection: "column", gap: 10 }}>
          {isNew && (
            <>
              <Note>The catalogue does not know “{p.name}”. Approving adds it as a new commodity. The source states its regime, code and group; the family and the default packing are yours to give.</Note>
              <div style={{ display: "grid", gridTemplateColumns: "repeat(auto-fit, minmax(200px, 1fr))", gap: 12 }}>
                {!p.statement.family && (
                  <div className="adm-field"><label className="adm-field__label" htmlFor={`pf-${p.id}`}>Family</label>
                    <select id={`pf-${p.id}`} className="adm-select" value={family} onChange={(e) => setFamily(e.target.value)}>
                      <option value="">Choose…</option>
                      {families.map((x) => <option key={x} value={x}>{x}</option>)}
                    </select>
                  </div>
                )}
                {!p.statement.default_packing && (
                  <div className="adm-field"><label className="adm-field__label" htmlFor={`pp-${p.id}`}>Default packing</label>
                    <select id={`pp-${p.id}`} className="adm-select" value={pack} onChange={(e) => setPack(e.target.value)}>
                      {(packing.length ? packing : ["Unverified"]).map((x) => <option key={x} value={x}>{x}</option>)}
                    </select>
                  </div>
                )}
              </div>
            </>
          )}
          {(code !== "" || group !== "" || (preview?.errors.length ?? 0) > 0) && (
            <>
              <Note>The source left something out that the rule needs. Give it here to approve, or reject the proposal.</Note>
              <div style={{ display: "grid", gridTemplateColumns: "repeat(auto-fit, minmax(200px, 1fr))", gap: 12 }}>
                <div className="adm-field"><label className="adm-field__label" htmlFor={`pc-${p.id}`}>Code{p.statement.official_code ? ` (the source says ${String(p.statement.official_code)})` : ""}</label>
                  <input id={`pc-${p.id}`} className="adm-input" list={regime === "CSS" ? `pcl-${p.id}` : undefined} value={code} onChange={(e) => setCode(e.target.value)} placeholder={regime === "IMSBC" ? "the IMSBC schedule name" : regime === "CSS" ? "CSS-06, CSS-10, CSS-12…" : ""} />
                  <datalist id={`pcl-${p.id}`}>{CSS_CODES.map((x) => <option key={x} value={x} />)}</datalist>
                </div>
                {regime === "IMSBC" && (
                  <div className="adm-field"><label className="adm-field__label" htmlFor={`pg-${p.id}`}>IMSBC group</label>
                    <select id={`pg-${p.id}`} className="adm-select" value={group} onChange={(e) => setGroup(e.target.value)}>
                      <option value="">As the source says</option>
                      {GROUPS.map((g) => <option key={g} value={g}>{g}</option>)}
                    </select>
                  </div>
                )}
              </div>
            </>
          )}
          {error && <Note tone="error">{error}</Note>}
          {rejecting ? (
            <ConfirmChange label="Reject" danger busy={busy} needsName={null} noteOptional placeholder="e.g. the platform's value is the ruling" onCancel={() => setRejecting(false)} onSubmit={(note) => decide("reject", note, "")} />
          ) : (
            <>
              {needsFamily ? <span className="dq-muted">Choose the family to see what approving would do.</span> : !preview ? !error && <Loading label="Counting what it would change…" /> : <PreviewPanel p={preview} isNew={isNew} />}
              {preview && preview.errors.length === 0 && !preview.gate?.blocked && (
                <ConfirmChange busy={busy} needsName={needsName} noteOptional placeholder={`Left empty, the history says: proposed by the ${p.source === "workbook" ? "workbook's classification sheet" : "Database view"}`}
                  label={isNew ? "Approve and add the commodity" : changeVerb(preview) ? `Approve and ${changeVerb(preview)}` : "Approve"}
                  onSubmit={(note, typed) => decide("approve", note, typed)} />
              )}
              <div style={{ display: "flex", justifyContent: "space-between", gap: 6 }}>
                <button type="button" className="adm-btn small ghost" onClick={onOpen} disabled={busy}>Close</button>
                <button type="button" className="adm-btn small reject" onClick={() => setRejecting(true)} disabled={busy}>Reject…</button>
              </div>
            </>
          )}
        </div>
      )}
    </div>
  );
}

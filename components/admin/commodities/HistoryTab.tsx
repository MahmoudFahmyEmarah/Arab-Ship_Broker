"use client";

// Admin → Commodities → a commodity → History (owner ruling 2, 25 Nov 2026): every change of the rule is a
// version; a version can be reverted by the owner or a super admin. A revert puts back only the fields that
// change touched, as one more version; the database refuses it while a later change of the same fields is still
// in force — said here before the button is pressed.
import * as React from "react";
import { listRuleHistory, previewRevert, revertRuleChange, type ChangeOutcome, type HistoryRow, type RevertPreview } from "@/app/(admin)/admin/commodities/rules-actions";
import { Badge, Loading, fmtDateTime } from "@/components/admin/data-quality/ui";
import { ConfirmChange, FIELD_LABEL, KIND_LABEL, Note, PreviewPanel, fmtValue, plural } from "./shared";

const SOURCE_LABEL: Record<string, string> = { editor: "Editor", proposal: "Proposed change", "manual-review": "Manual Review", revert: "Revert" };
const KIND_BADGE: Record<string, string> = { create: "live", retire: "expired", reactivate: "live", merge: "tier", revert: "amber", review: "draft" };

export function HistoryTab({ commodityId, canEdit, revision, onChanged }: {
  commodityId: string; canEdit: boolean; /** changes when the rule changed, so the list is read again */ revision: number;
  onChanged: (o: ChangeOutcome, lead: string) => void;
}) {
  const [rows, setRows] = React.useState<HistoryRow[] | null>(null);
  const [error, setError] = React.useState<string | null>(null);
  const [reverting, setReverting] = React.useState<string | null>(null);
  const [needsName, setNeedsName] = React.useState<{ name: string; listings: number } | null>(null);
  const [busy, setBusy] = React.useState(false);
  const [failed, setFailed] = React.useState<string | null>(null);
  const [ahead, setAhead] = React.useState<RevertPreview | null>(null);

  // what the revert would touch TODAY — the listings that arrived since the change included (ruling 1: preview first)
  const open = async (h: HistoryRow) => {
    setReverting(h.id); setNeedsName(null); setFailed(null); setAhead(null);
    const r = await previewRevert(h.id);
    if (!r.success) { setFailed(r.error); return; }
    setAhead(r.data);
    setNeedsName(r.data.affected > r.data.typedAbove ? { name: r.data.name, listings: r.data.affected } : null);
  };
  const close = () => { setReverting(null); setNeedsName(null); setFailed(null); setAhead(null); };

  React.useEffect(() => {
    let off = false;
    (async () => {
      const r = await listRuleHistory(commodityId);
      if (off) return;
      if (!r.success) { setError(r.error); return; }
      setError(null); setRows(r.data);
    })();
    return () => { off = true; };
  }, [commodityId, revision]);

  const revert = async (h: HistoryRow, note: string, typed: string) => {
    setBusy(true); setFailed(null);
    const r = await revertRuleChange(h.id, note, typed || null);
    setBusy(false);
    if (!r.success) { setFailed(r.error); if (r.needsName) setNeedsName(r.needsName); return; }
    close();
    onChanged(r.data, h.kind === "merge" ? "Merge undone" : "Change reverted");
  };

  if (error) return <Note tone="error">{error}</Note>;
  if (!rows) return <Loading label="Reading the history…" />;
  if (rows.length === 0) return <Note>No change has been made to this rule since the platform became the source of the classification rules (24 Nov 2026).</Note>;

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 10 }}>
      {rows.map((h) => {
        const elsewhere = h.kind === "merge" && h.commodityId !== commodityId;
        return (
          <div key={h.id} className="adm-card" style={{ padding: "10px 12px", display: "flex", flexDirection: "column", gap: 6, opacity: h.revertedByChangeId ? 0.7 : 1 }}>
            <div style={{ display: "flex", gap: 8, alignItems: "center", flexWrap: "wrap" }}>
              <Badge cls={KIND_BADGE[h.kind] ?? "closed"}>{KIND_LABEL[h.kind] ?? h.kind}</Badge>
              <span style={{ fontSize: 12, color: "var(--adm-ink)", fontWeight: 600 }}>{fmtDateTime(h.createdAt)}</span>
              <span className="dq-muted">{h.actorName ?? "—"} · {SOURCE_LABEL[h.source] ?? h.source}{h.refVersion ? ` · reference v${h.refVersion}` : ""}</span>
              {h.revertedByChangeId && <Badge cls="expired">reverted</Badge>}
            </div>
            {h.kind === "merge"
              ? <div style={{ fontSize: 12 }}>{elsewhere ? <>This commodity was merged into <strong>{h.commodityName ?? "another commodity"}</strong>.</> : <><strong>{h.otherName ?? "Another commodity"}</strong> was merged into this one.</>}</div>
              : h.fields.length > 0 && (
                <div className="adm-kv" style={{ gridTemplateColumns: "130px 1fr", fontSize: 12 }}>
                  {h.fields.map((f) => (
                    <React.Fragment key={f}>
                      <span className="adm-kv__k">{FIELD_LABEL[f] ?? f}</span>
                      <span className="adm-kv__v" style={{ wordBreak: "break-word" }}>
                        {h.kind === "create" ? fmtValue(h.after?.[f]) : <><span style={{ color: "var(--adm-muted)", textDecoration: "line-through" }}>{fmtValue(h.before?.[f])}</span>{" → "}{fmtValue(h.after?.[f])}</>}
                      </span>
                    </React.Fragment>
                  ))}
                </div>
              )}
            {h.note && <div style={{ fontSize: 12, color: "var(--asb-ink-secondary)" }}>“{h.note}”</div>}
            <div className="dq-muted">
              {plural(h.listingsChanged, "listing")} re-classified{h.listingsSkipped ? ` · ${h.listingsSkipped} skipped` : ""}
            </div>
            {canEdit && (reverting === h.id ? (
              <div style={{ borderTop: "0.5px solid var(--asb-gray-200)", paddingTop: 10, display: "flex", flexDirection: "column", gap: 8 }}>
                <Note>{h.kind === "merge"
                  ? <>Undoing the merge brings the retired commodity back with its aliases; the listings the merge moved{ahead ? <> (<strong>{plural(ahead.affected, "listing")}</strong>)</> : ""} return to it while they are still as it left them.</>
                  : "Only the fields this change touched go back, as one more version. Listings it wrote are restored while they are still as it left them; every other listing of the commodity is re-classified under the restored rule."}</Note>
                {!ahead && !failed && <Loading label="Counting what it would touch today…" />}
                {ahead?.preview && <PreviewPanel p={ahead.preview} revert />}
                {failed && <Note tone="error">{failed}</Note>}
                {ahead && !ahead.preview?.gate?.blocked && (
                  <ConfirmChange label={h.kind === "merge" ? "Undo the merge" : ahead.affected ? `Revert and re-classify ${plural(ahead.affected, "listing")}` : "Revert this change"} danger busy={busy} needsName={needsName}
                    placeholder="e.g. made by mistake" onCancel={close} onSubmit={(note, typed) => revert(h, note, typed)} />
                )}
                {(!ahead || ahead.preview?.gate?.blocked) && <div style={{ display: "flex", justifyContent: "flex-end" }}><button type="button" className="adm-btn ghost" onClick={close}>Cancel</button></div>}
              </div>
            ) : (
              <div style={{ display: "flex", justifyContent: "flex-end", alignItems: "center", gap: 8 }}>
                {h.revertBlocked && !h.revertedByChangeId && <span className="dq-muted">{h.revertBlocked}</span>}
                {!h.revertBlocked && <button type="button" className="adm-btn small" onClick={() => open(h)}>{h.kind === "merge" ? "Undo merge" : "Revert"}</button>}
              </div>
            ))}
          </div>
        );
      })}
    </div>
  );
}

"use client";

// Admin → Commodities — the classification rules (owner rulings, 25 Nov 2026).
//
//   Rules              every commodity in use, with the rule that classifies its listings. Open one to change it.
//   Proposed changes   what the workbook's classification sheet or the Database view says differently.
//   Retired            commodities no longer in use, and those merged into another.
//
// The platform is the source of these rules (ruling of 24 Nov 2026). Only the owner and super admins change
// one; every other seat with access reads them, and keeps the fields that are not a rule (the Details tab).
import * as React from "react";
import { useRouter } from "next/navigation";
import type { AdminCommodityRow } from "@/lib/admin/types";
import { reclassifyOpenBatches, type ChangeOutcome } from "@/app/(admin)/admin/commodities/rules-actions";
import { Badge, Empty, Seg, useToast } from "@/components/admin/data-quality/ui";
import { ProposalsView } from "./ProposalsView";
import { RuleDrawer } from "./RuleDrawer";
import { Note, describeOutcome, outcomeWarnings, plural, stagedIncomplete } from "./shared";

type Tab = "rules" | "proposals" | "retired";
type Regime = "all" | "GRAIN" | "IMSBC" | "CSS" | "MULTI-PARCEL" | "none";

const GROUP_BADGE: Record<string, string> = { A: "rejected", B: "amber", C: "live", "A and B": "rejected" };

export function CommoditiesConsole({ rows, families, packing, pendingProposals, canEditRules, canEditDetails }: {
  rows: AdminCommodityRow[]; families: string[]; packing: string[]; pendingProposals: number; canEditRules: boolean; canEditDetails: boolean;
}) {
  const router = useRouter();
  const { toast, node } = useToast();
  const [tab, setTab] = React.useState<Tab>("rules");
  const [find, setFind] = React.useState("");
  const [regime, setRegime] = React.useState<Regime>("all");
  const [openId, setOpenId] = React.useState<string | "new" | null>(null);
  const [pending, setPending] = React.useState(pendingProposals);
  const [warnings, setWarnings] = React.useState<string[]>([]);
  // the commodity whose rows of open batches were not all brought to its rule: the pass can be run again
  const [again, setAgain] = React.useState<string | null>(null);
  const [retrying, setRetrying] = React.useState(false);
  const report = (o: ChangeOutcome) => { setWarnings(outcomeWarnings(o)); setAgain(stagedIncomplete(o) ? o.commodityId : null); };
  const retry = async () => {
    if (!again) return;
    setRetrying(true);
    const r = await reclassifyOpenBatches(again);
    setRetrying(false);
    if (!r.success) { setWarnings([`The rows of open batches could not be brought to the rule: ${r.error}. Their commit stays refused.`]); return; }
    const s = r.data;
    if (s.error || s.failed || s.notRechecked) { setWarnings([`${plural(s.failed + s.notRechecked, "row")} of open batches still could not be brought to the rule${s.error ? ` (${s.error})` : ""}. Their commit stays refused.`]); return; }
    setWarnings([]); setAgain(null);
    toast(`${plural(s.rows, "row")} of open batches judged again — ${s.changed} re-classified.`);
  };
  React.useEffect(() => setPending(pendingProposals), [pendingProposals]);

  const active = React.useMemo(() => rows.filter((c) => c.is_active && !c.merged_into), [rows]);
  const retired = React.useMemo(() => rows.filter((c) => !c.is_active || c.merged_into), [rows]);
  const unclassified = active.filter((c) => !c.regime || c.regime === "UNMAPPED").length;
  const nameOf = React.useMemo(() => new Map(rows.map((c) => [c.id, c.canonical_name])), [rows]);

  const shown = React.useMemo(() => {
    const q = find.trim().toLowerCase();
    return (tab === "retired" ? retired : active)
      .filter((c) => regime === "all" || (regime === "none" ? !c.regime || c.regime === "UNMAPPED" : c.regime === regime))
      .filter((c) => !q || c.canonical_name.toLowerCase().includes(q) || (c.display_aliases ?? []).some((a) => a.toLowerCase().includes(q))
        || (c.official_code ?? "").toLowerCase().includes(q) || (c.family ?? "").toLowerCase().includes(q))
      .sort((a, b) => a.canonical_name.localeCompare(b.canonical_name));
  }, [tab, active, retired, regime, find]);

  const openRow = openId && openId !== "new" ? rows.find((c) => c.id === openId) ?? null : null;

  const changed = (o: ChangeOutcome, lead: string) => {
    toast(describeOutcome(o, lead));
    report(o);
    // a new commodity stays open on what was just added; a merged one closes (it is no longer in use)
    if (openId === "new" && o.commodityId) setOpenId(o.commodityId);
    else if (o.kind === "merge" && openId !== o.commodityId) setOpenId(null);
    router.refresh();
  };

  const tabs: { id: Tab; label: string; n: number }[] = [
    { id: "rules", label: "Rules", n: active.length },
    { id: "proposals", label: "Proposed changes", n: pending },
    { id: "retired", label: "Retired", n: retired.length },
  ];

  return (
    <>
      <div className="dq-tabs" role="tablist">
        {tabs.map((t) => (
          <button key={t.id} type="button" role="tab" aria-selected={tab === t.id} className={`adm-tab${tab === t.id ? " is-on" : ""}`} style={{ whiteSpace: "nowrap" }} onClick={() => setTab(t.id)}>
            {t.label}{t.n > 0 && <span className="adm-tab__count">{t.n.toLocaleString("en-GB")}</span>}
          </button>
        ))}
      </div>

      {warnings.length > 0 && (
        <Note tone="warn">
          <div style={{ display: "flex", gap: 10, alignItems: "flex-start" }}>
            <div style={{ flex: 1 }}>{warnings.map((w) => <div key={w}>{w}</div>)}</div>
            {again && canEditRules && <button type="button" className="adm-btn small primary" disabled={retrying} onClick={retry}>{retrying ? "Working…" : "Try again"}</button>}
            <button type="button" className="adm-btn small ghost" onClick={() => { setWarnings([]); setAgain(null); }}>Dismiss</button>
          </div>
        </Note>
      )}

      {tab === "proposals" ? (
        <ProposalsView canEdit={canEditRules} families={families} packing={packing} onCount={setPending}
          onDecided={(msg, o) => { if (o) { toast(describeOutcome(o, msg)); report(o); } else toast(msg); router.refresh(); }} />
      ) : (
        <>
          {!canEditRules && <Note>Only the owner or a super admin changes a classification rule. You can read every rule and its history{canEditDetails ? ", and edit a commodity's details (sort order, stowage factor, UN number, IMO class, notes)" : ""}.</Note>}
          {tab === "rules" && unclassified > 0 && (
            <Note tone="warn">
              <strong>{unclassified}</strong> {unclassified === 1 ? "commodity in use has" : "commodities in use have"} no regime: listings that carry {unclassified === 1 ? "it" : "them"} are not classified by the contract.{" "}
              <button type="button" className="adm-link" style={{ border: 0, background: "none", padding: 0, cursor: "pointer", font: "inherit" }} onClick={() => setRegime("none")}>Show {unclassified === 1 ? "it" : "them"}</button>
            </Note>
          )}
          <div style={{ display: "flex", gap: 10, alignItems: "center", flexWrap: "wrap" }}>
            <input className="adm-search" aria-label="Search commodities" style={{ flex: "1 1 240px", maxWidth: 360 }} value={find} placeholder="Search a name, an alias, a code or a family…" onChange={(e) => setFind(e.target.value)} />
            <Seg value={regime} onChange={setRegime} options={[
              { id: "all", label: "All" }, { id: "GRAIN", label: "Grain" }, { id: "IMSBC", label: "IMSBC" }, { id: "CSS", label: "CSS" },
              { id: "MULTI-PARCEL", label: "Multi-parcel" }, ...(unclassified > 0 || regime === "none" ? [{ id: "none" as Regime, label: "No regime" }] : []),
            ]} />
            <span style={{ flex: 1 }} />
            {canEditRules && tab === "rules" && <button type="button" className="adm-btn primary" onClick={() => setOpenId("new")}>New commodity</button>}
          </div>
          {shown.length === 0 ? (
            <Empty title={tab === "retired" ? "No retired commodity matches" : "No commodity matches"}>{find || regime !== "all" ? "Clear the search or the regime filter." : tab === "retired" ? "Nothing has been retired or merged." : "The catalogue is empty."}</Empty>
          ) : (
            <div className="adm-table">
              <table>
                <thead><tr><th>Commodity</th><th>Regime</th><th>Code</th><th>Group</th><th>Family</th><th>Default packing</th><th>Cargo type</th><th className="num">Rule</th></tr></thead>
                <tbody>
                  {shown.map((c) => (
                    <tr key={c.id} role="button" tabIndex={0} aria-label={`Open ${c.canonical_name}`} className={openId === c.id ? "is-selected" : undefined} data-testid="commodity-row"
                      onClick={() => setOpenId(c.id)} onKeyDown={(e) => { if (e.key === "Enter" || e.key === " ") { e.preventDefault(); setOpenId(c.id); } }}>
                      <td>
                        <div style={{ fontWeight: 600, color: "var(--asb-navy)" }}>{c.canonical_name}</div>
                        {c.merged_into
                          ? <div className="dq-muted">merged into {nameOf.get(c.merged_into) ?? "another commodity"}</div>
                          : (c.display_aliases ?? []).length > 0 && <div className="dq-muted" style={{ maxWidth: 340, whiteSpace: "nowrap", overflow: "hidden", textOverflow: "ellipsis" }}>{(c.display_aliases ?? []).join(", ")}</div>}
                      </td>
                      <td>{c.regime && c.regime !== "UNMAPPED" ? c.regime : <Badge cls="amber">none</Badge>}</td>
                      <td className="mono">{c.official_code ?? "—"}</td>
                      <td>{c.hazard_group && c.hazard_group !== "-" ? <Badge cls={GROUP_BADGE[c.hazard_group] ?? "draft"} style={{ whiteSpace: "nowrap" }}>{c.hazard_group}</Badge> : "—"}</td>
                      <td>{c.family ?? "—"}</td>
                      <td>{c.default_packing ?? "—"}</td>
                      <td>{c.cargo_type}{c.dry_css && <span className="dq-muted"> · CSS, traded as bulk</span>}</td>
                      <td className="num">v{c.rule_rev ?? 0}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )}
        </>
      )}

      {openId && (openId === "new" || openRow) && (
        <RuleDrawer key={openId} row={openRow} all={rows} families={families} packing={packing} canEditRules={canEditRules} canEditDetails={canEditDetails}
          onClose={() => setOpenId(null)} onChanged={changed} onDetailsSaved={(msg) => { toast(msg); router.refresh(); }} />
      )}
      {node}
    </>
  );
}

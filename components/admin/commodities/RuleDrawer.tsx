"use client";

// Admin → Commodities → one commodity (owner rulings, 25 Nov 2026).
//
//   Classification · Aliases   the rule. A change is PREVIEWED first — how many listings it would re-classify —
//                              then saved with a note, as one version; above 25 listings the name is typed.
//   Merge                      this commodity is retired into another; its aliases and listings move.
//   History                    every version, with Revert.
//   Details                    what is not a rule: sort order, stowage factor, UN number, IMO class, notes.
//
// Only the owner and super admins change a rule; every other seat reads it here.
import * as React from "react";
import type { AdminCommodityRow } from "@/lib/admin/types";
import { updateCommodityDetails } from "@/app/(admin)/admin/commodities/actions";
import { applyRule, countCommodityListings, mergeCommodities, previewRule, type ChangeOutcome, type RulePreview } from "@/app/(admin)/admin/commodities/rules-actions";
import { Badge, Drawer } from "@/components/admin/data-quality/ui";
import { PickList } from "@/components/admin/data-sync/review-shared";
import { HistoryTab } from "./HistoryTab";
import { formOf, patchOf, type RuleForm as Form } from "./rule-form";
import { CSS_CODES, ConfirmChange, GROUPS, Note, PreviewPanel, REGIMES, changeVerb, plural } from "./shared";

type Tab = "classification" | "aliases" | "merge" | "history" | "details";

export function RuleDrawer({ row, all, families, packing, canEditRules, canEditDetails, onClose, onChanged, onDetailsSaved }: {
  /** null = a new commodity */
  row: AdminCommodityRow | null; all: AdminCommodityRow[]; families: string[]; packing: string[];
  canEditRules: boolean; canEditDetails: boolean; onClose: () => void;
  onChanged: (o: ChangeOutcome, lead: string) => void; onDetailsSaved: (msg: string) => void;
}) {
  const merged = !!row?.merged_into;
  const mergedInto = merged ? all.find((c) => c.id === row?.merged_into)?.canonical_name ?? "another commodity" : null;
  const editable = canEditRules && !merged;
  const [tab, setTab] = React.useState<Tab>("classification");
  const [f, setF] = React.useState<Form>(() => formOf(row));
  const [alias, setAlias] = React.useState("");
  const [preview, setPreview] = React.useState<{ key: string; data: RulePreview } | null>(null);
  const [busy, setBusy] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);
  const [needsName, setNeedsName] = React.useState<{ name: string; listings: number } | null>(null);

  // the stored rule moved (a save, a revert, someone else's change): the form starts again from it
  // (the rule's own revision — not updated_at, which a save of the Details tab moves too)
  const rev = row ? `${row.id}:${row.rule_rev}` : "new";
  React.useEffect(() => { setF(formOf(row)); setPreview(null); setError(null); setNeedsName(null); }, [rev]); // eslint-disable-line react-hooks/exhaustive-deps

  const patch = React.useMemo(() => patchOf(row, f), [row, f]);
  const key = JSON.stringify(patch);
  const dirty = Object.keys(patch).length > 0 && (row !== null || f.name.trim() !== "");
  const current = preview && preview.key === key ? preview.data : null;
  const upd = (next: Partial<Form>) => { setF((prev) => ({ ...prev, ...next })); setError(null); setNeedsName(null); };

  const changeRegime = (v: string) => {
    const preset = REGIMES.find((r) => r.value === v)?.code ?? "";
    // a code belongs to its regime: the one the commodity had cannot be kept under another
    upd({ regime: v, code: v === (row?.regime ?? "") ? row?.official_code ?? "" : preset, group: v === "IMSBC" ? f.group : "", dryCss: v === "CSS" ? f.dryCss : false });
  };
  const addAlias = () => {
    const a = alias.trim();
    if (!a) return;
    if (a.toLowerCase() !== f.name.trim().toLowerCase() && !f.aliases.some((x) => x.toLowerCase() === a.toLowerCase())) upd({ aliases: [...f.aliases, a] });
    setAlias("");
  };

  const runPreview = async () => {
    setBusy(true); setError(null);
    const r = await previewRule(row?.id ?? null, patch);
    setBusy(false);
    if (!r.success) { setError(r.error); return; }
    setPreview({ key, data: r.data });
    setNeedsName(r.data.affected > r.data.typedAbove ? { name: f.name.trim(), listings: r.data.affected } : null);
  };
  const save = async (note: string, typed: string) => {
    setBusy(true); setError(null);
    const r = await applyRule({ id: row?.id ?? null, patch, note, expectedRev: row?.rule_rev ?? null, typedName: typed || null });
    setBusy(false);
    if (!r.success) { setError(r.error); if (r.needsName) setNeedsName(r.needsName); return; }
    setPreview(null);
    onChanged(r.data, row ? `${r.data.name}: rule saved` : `${r.data.name} added`);
  };

  const tabs: { id: Tab; label: string }[] = row
    ? [{ id: "classification", label: "Classification" }, { id: "aliases", label: `Aliases (${f.aliases.length})` }, ...(editable && row.is_active ? [{ id: "merge" as Tab, label: "Merge" }] : []), { id: "history", label: "History" }, { id: "details", label: "Details" }]
    : [{ id: "classification", label: "Classification" }, { id: "aliases", label: `Aliases (${f.aliases.length})` }];
  const ruleTab = tab === "classification" || tab === "aliases";

  return (
    <Drawer label={row ? `Commodity ${row.canonical_name}` : "New commodity"} testId="commodity-rule-drawer" onClose={onClose}
      guard={() => !dirty || !editable || window.confirm("Leave without saving the change?")}
      head={<div style={{ display: "flex", gap: 6, flexWrap: "wrap" }}>
        {row ? <><Badge cls={row.is_active ? "live" : "expired"}>{merged ? "merged" : row.is_active ? "in use" : "retired"}</Badge><Badge cls="draft">{row.cargo_type}</Badge><Badge cls="closed">rule v{row.rule_rev}</Badge></> : <Badge cls="pending">new</Badge>}
      </div>}
      title={row ? row.canonical_name : "New commodity"}>
      <div className="adm-tabs" style={{ borderRadius: 0, padding: "0 10px" }} role="tablist">
        {tabs.map((t) => <button key={t.id} type="button" role="tab" aria-selected={tab === t.id} className={`adm-tab${tab === t.id ? " is-on" : ""}`} onClick={() => setTab(t.id)}>{t.label}</button>)}
      </div>
      <div className="dq-drawer__body">
        {merged && <Note tone="warn">This commodity was merged into <strong>{mergedInto}</strong>: its names resolve to that commodity. To edit it again, undo the merge from the History below.</Note>}
        {!canEditRules && !merged && ruleTab && <Note>Only the owner or a super admin changes a classification rule. You can read the rule and its history.</Note>}

        {tab === "classification" && (
          <>
            <div className="adm-field">
              <label className="adm-field__label" htmlFor="cr-name">Name in the catalogue</label>
              <input id="cr-name" className="adm-input" value={f.name} disabled={!editable} onChange={(e) => upd({ name: e.target.value })} />
              {row && f.name.trim() !== row.canonical_name && f.name.trim() !== "" && <span className="dq-muted">A rename keeps “{row.canonical_name}” as an alias, so messages that use it still resolve.</span>}
              {!row && <span className="dq-muted">The plain commodity, without packing or grade (“Urea”, not “Urea in bags”).</span>}
            </div>
            <div style={{ display: "grid", gridTemplateColumns: "repeat(auto-fit, minmax(220px, 1fr))", gap: 12 }}>
              <div className="adm-field"><label className="adm-field__label" htmlFor="cr-family">Family</label>
                <select id="cr-family" className="adm-select" value={f.family} disabled={!editable} onChange={(e) => upd({ family: e.target.value })}>
                  <option value="">Choose…</option>
                  {families.map((x) => <option key={x} value={x}>{x}</option>)}
                </select>
              </div>
              <div className="adm-field"><label className="adm-field__label" htmlFor="cr-regime">Regime</label>
                <select id="cr-regime" className="adm-select" value={f.regime} disabled={!editable} onChange={(e) => changeRegime(e.target.value)}>
                  <option value="">Choose…</option>
                  {REGIMES.map((r) => <option key={r.value} value={r.value}>{r.label}</option>)}
                </select>
              </div>
              <div className="adm-field"><label className="adm-field__label" htmlFor="cr-code">Code</label>
                <input id="cr-code" className="adm-input" list={f.regime === "CSS" ? "cr-css-codes" : undefined} value={f.code} disabled={!editable || f.regime === "GRAIN" || f.regime === "MULTI-PARCEL"}
                  placeholder={f.regime === "IMSBC" ? "the IMSBC schedule name" : f.regime === "CSS" ? "CSS-06, CSS-10, CSS-12…" : ""} onChange={(e) => upd({ code: e.target.value })} />
                <datalist id="cr-css-codes">{CSS_CODES.map((c) => <option key={c} value={c} />)}</datalist>
              </div>
              {f.regime === "IMSBC" && (
                <div className="adm-field"><label className="adm-field__label" htmlFor="cr-group">IMSBC group</label>
                  <select id="cr-group" className="adm-select" value={f.group} disabled={!editable} onChange={(e) => upd({ group: e.target.value })}>
                    <option value="">Choose…</option>
                    {GROUPS.map((g) => <option key={g} value={g}>{g}</option>)}
                  </select>
                </div>
              )}
              <div className="adm-field"><label className="adm-field__label" htmlFor="cr-packing">Default packing</label>
                <select id="cr-packing" className="adm-select" value={f.packing} disabled={!editable} onChange={(e) => upd({ packing: e.target.value })}>
                  {(packing.length ? packing : ["Unverified"]).map((x) => <option key={x} value={x}>{x}</option>)}
                </select>
              </div>
              {f.regime === "MULTI-PARCEL" && (
                <div className="adm-field"><label className="adm-field__label" htmlFor="cr-type">Dominant cargo type</label>
                  <select id="cr-type" className="adm-select" value={f.cargoType} disabled={!editable} onChange={(e) => upd({ cargoType: e.target.value })}>
                    <option value="Dry Bulk">Dry Bulk</option><option value="Break Bulk">Break Bulk</option>
                  </select>
                </div>
              )}
            </div>
            <span className="dq-muted" style={{ marginTop: -6 }}>Default packing is what is assumed when a message does not say. Choose Unverified unless the commodity is only ever carried one way — a guess here classifies listings wrongly.</span>
            {f.regime === "CSS" && (
              <label style={{ display: "flex", alignItems: "flex-start", gap: 8, fontSize: 12, color: "var(--adm-ink)", cursor: editable ? "pointer" : "default", lineHeight: 1.45 }}>
                <input type="checkbox" checked={f.dryCss} disabled={!editable} onChange={(e) => upd({ dryCss: e.target.checked })} style={{ marginTop: 2 }} />
                <span>Traded as dry bulk when carried in bulk <span className="dq-muted">(scrap, slag, pig iron: stowed under the CSS Code, but the cargo type stays Dry Bulk)</span></span>
              </label>
            )}
            <div className="adm-field"><label className="adm-field__label" htmlFor="cr-refnote">Reference note — why these values (a default, a verify, a ruling)</label>
              <textarea id="cr-refnote" className="adm-textarea" rows={2} value={f.refNote} disabled={!editable} onChange={(e) => upd({ refNote: e.target.value })} />
            </div>
            {row && editable && (
              <div style={{ display: "flex", alignItems: "center", gap: 10, flexWrap: "wrap" }}>
                {f.active
                  ? <button type="button" className="adm-btn small" onClick={() => upd({ active: false })}>Retire this commodity…</button>
                  : <button type="button" className="adm-btn small approve" onClick={() => upd({ active: true })}>{row.is_active ? "Keep it in use" : "Bring it back into use…"}</button>}
                <span className="dq-muted" style={{ flex: 1, minWidth: 200 }}>
                  {f.active ? "Retiring stops its names resolving for new messages and hides it from the cargo form; listings that carry it keep it." : row.is_active ? "It will be retired when you save." : "It is retired: its names do not resolve for new messages."}
                </span>
              </div>
            )}
          </>
        )}

        {tab === "aliases" && (
          <>
            <Note>Every name here resolves to <strong>{f.name || "this commodity"}</strong>, whatever its spelling or case. A name can belong to one commodity only.</Note>
            {f.aliases.length === 0
              ? <div className="adm-empty" style={{ padding: 18 }}>No alias. The commodity is found by its own name only.</div>
              : <div style={{ display: "flex", flexWrap: "wrap", gap: 6 }}>
                  {f.aliases.map((a) => (
                    <span key={a} className="adm-badge draft" style={{ display: "inline-flex", alignItems: "center", gap: 6, textTransform: "none", letterSpacing: 0, fontSize: 12, padding: "3px 8px" }}>
                      {a}
                      {editable && <button type="button" aria-label={`Remove ${a}`} onClick={() => upd({ aliases: f.aliases.filter((x) => x !== a) })} style={{ border: 0, background: "none", cursor: "pointer", color: "inherit", padding: 0, font: "inherit" }}>✕</button>}
                    </span>
                  ))}
                </div>}
            {editable && (
              <div style={{ display: "flex", gap: 6 }}>
                <input className="adm-input" aria-label="New alias" style={{ flex: 1 }} value={alias} placeholder="Another name for this commodity" onChange={(e) => setAlias(e.target.value)} onKeyDown={(e) => { if (e.key === "Enter") { e.preventDefault(); addAlias(); } }} />
                <button type="button" className="adm-btn" onClick={addAlias} disabled={!alias.trim()}>Add</button>
              </div>
            )}
            <span className="dq-muted">Adding a name links the listings that carry it and have no commodity yet. Removing one applies to future messages only — a listing already classified keeps its commodity, because the wording it arrived with was replaced by the master name.</span>
          </>
        )}

        {ruleTab && editable && dirty && (
          <div style={{ borderTop: "0.5px solid var(--asb-gray-200)", paddingTop: 12, display: "flex", flexDirection: "column", gap: 10 }}>
            {error && <Note tone="error">{error}</Note>}
            {!current ? (
              <div style={{ display: "flex", gap: 6, justifyContent: "flex-end", alignItems: "center" }}>
                <span className="dq-muted" style={{ flex: 1 }}>Nothing is saved until you have seen what it changes.</span>
                <button type="button" className="adm-btn ghost" disabled={busy} onClick={() => { setF(formOf(row)); setPreview(null); setError(null); }}>Discard</button>
                <button type="button" className="adm-btn primary" disabled={busy} onClick={runPreview}>{busy ? "Counting…" : "Preview the change"}</button>
              </div>
            ) : (
              <>
                <PreviewPanel p={current} isNew={!row} />
                {current.errors.length === 0 && !current.gate?.blocked && (
                  <ConfirmChange busy={busy} needsName={needsName}
                    label={row ? (changeVerb(current) ? `Save and ${changeVerb(current)}` : "Save the change") : changeVerb(current) ? `Add the commodity and ${changeVerb(current)}` : "Add the commodity"}
                    danger={!!row && patch.is_active === false} onSubmit={save} onCancel={() => setPreview(null)} />
                )}
              </>
            )}
          </div>
        )}

        {tab === "merge" && row && <MergeTab row={row} all={all} onChanged={onChanged} />}
        {tab === "history" && row && <HistoryTab commodityId={row.id} canEdit={canEditRules} revision={row.rule_rev} onChanged={onChanged} />}
        {tab === "details" && row && <DetailsTab row={row} canEdit={canEditDetails} onSaved={onDetailsSaved} />}
      </div>
    </Drawer>
  );
}

function MergeTab({ row, all, onChanged }: { row: AdminCommodityRow; all: AdminCommodityRow[]; onChanged: (o: ChangeOutcome, lead: string) => void }) {
  const [find, setFind] = React.useState("");
  const [into, setInto] = React.useState("");
  const [count, setCount] = React.useState<number | null>(null);
  const [busy, setBusy] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);
  const [needsName, setNeedsName] = React.useState<{ name: string; listings: number } | null>(null);

  React.useEffect(() => {
    let off = false;
    (async () => {
      const r = await countCommodityListings(row.id);
      if (off || !r.success) return;
      const n = r.data.listings;
      setCount(n);
      if (n > r.data.typedAbove) setNeedsName({ name: row.canonical_name, listings: n });
    })();
    return () => { off = true; };
  }, [row.id, row.canonical_name, row.rule_rev]);

  const options = React.useMemo(() => {
    const q = find.trim().toLowerCase();
    return all
      .filter((c) => c.id !== row.id && c.is_active && !c.merged_into && c.regime && c.regime !== "UNMAPPED")
      .filter((c) => !q || c.canonical_name.toLowerCase().includes(q) || (c.display_aliases ?? []).some((a) => a.toLowerCase().includes(q)))
      .map((c) => ({ value: c.id, label: `${c.canonical_name} · ${c.regime}${c.official_code && c.official_code !== c.regime ? ` · ${c.official_code}` : ""}` }));
  }, [all, find, row.id]);
  const target = all.find((c) => c.id === into) ?? null;

  const merge = async (note: string, typed: string) => {
    setBusy(true); setError(null);
    const r = await mergeCommodities(row.id, into, note, typed || null);
    setBusy(false);
    if (!r.success) { setError(r.error); if (r.needsName) setNeedsName(r.needsName); return; }
    onChanged(r.data, `${row.canonical_name} merged into ${r.data.name}`);
  };

  return (
    <>
      <Note>
        Use this when <strong>{row.canonical_name}</strong> and another commodity are the same thing. {row.canonical_name} is retired; its name and aliases become aliases of the one that stays;
        {" "}{count === null ? "its listings" : <strong>{plural(count, "listing")}</strong>} {count === 1 ? "moves to it and is" : "move to it and are"} re-classified under its rule. Two listings that end up being the same cargo are reported, never merged. The merge can be undone from the History of the commodity that stays.
      </Note>
      <div className="adm-field">
        <label className="adm-field__label" htmlFor="cm-into">The commodity that stays</label>
        <input id="cm-into" className="adm-input" value={find} onChange={(e) => setFind(e.target.value)} placeholder="Search by name or alias…" style={{ marginBottom: 6 }} />
        <PickList label="The commodity that stays" value={into} onChange={setInto} options={options} />
      </div>
      {target && (
        <>
          <Note tone="warn">
            Listings of {row.canonical_name} will be classified as <strong>{target.canonical_name}</strong>: {target.regime}{target.official_code && target.official_code !== target.regime ? ` · ${target.official_code}` : ""}, {target.family ?? "no family"}, default packing {target.default_packing ?? "Unverified"}.
          </Note>
          {error && <Note tone="error">{error}</Note>}
          <ConfirmChange label={`Merge into ${target.canonical_name}`} danger busy={busy} needsName={needsName} placeholder="e.g. a spelling of the same product" onSubmit={merge} />
        </>
      )}
    </>
  );
}

function DetailsTab({ row, canEdit, onSaved }: { row: AdminCommodityRow; canEdit: boolean; onSaved: (msg: string) => void }) {
  const [sort, setSort] = React.useState(String(row.sort_order ?? 0));
  const [sf, setSf] = React.useState(row.default_sf_m3t == null ? "" : String(row.default_sf_m3t));
  const [un, setUn] = React.useState(row.un_number ?? "");
  const [imo, setImo] = React.useState(row.imo_class ?? "");
  const [notes, setNotes] = React.useState(row.notes ?? "");
  const [busy, setBusy] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);

  const save = async () => {
    const sortN = Number.parseInt(sort, 10), sfN = sf.trim() === "" ? null : Number(sf);
    if (Number.isNaN(sortN)) { setError("The sort order is a whole number."); return; }
    if (sfN !== null && !(sfN > 0)) { setError("The stowage factor is a positive number, or empty."); return; }
    setBusy(true); setError(null);
    const r = await updateCommodityDetails(row.id, { sort_order: sortN, default_sf_m3t: sfN, un_number: un, imo_class: imo, notes });
    setBusy(false);
    if (!r.success) { setError(r.error ?? "Could not save."); return; }
    onSaved(`${row.canonical_name}: details saved.`);
  };

  return (
    <>
      <Note>None of these fields classifies a listing, so they are saved at once and have no versions.</Note>
      <div style={{ display: "grid", gridTemplateColumns: "repeat(auto-fit, minmax(180px, 1fr))", gap: 12 }}>
        <div className="adm-field"><label className="adm-field__label" htmlFor="cd-sort">Sort order in the picker</label><input id="cd-sort" className="adm-input" type="number" value={sort} disabled={!canEdit} onChange={(e) => setSort(e.target.value)} /></div>
        <div className="adm-field"><label className="adm-field__label" htmlFor="cd-sf">Stowage factor (m³/t)</label><input id="cd-sf" className="adm-input" type="number" step="0.01" min="0" value={sf} disabled={!canEdit} onChange={(e) => setSf(e.target.value)} /></div>
        <div className="adm-field"><label className="adm-field__label" htmlFor="cd-un">UN number</label><input id="cd-un" className="adm-input" value={un} disabled={!canEdit} onChange={(e) => setUn(e.target.value)} /></div>
        <div className="adm-field"><label className="adm-field__label" htmlFor="cd-imo">IMO class</label><input id="cd-imo" className="adm-input" value={imo} disabled={!canEdit} onChange={(e) => setImo(e.target.value)} /></div>
      </div>
      <div className="adm-field"><label className="adm-field__label" htmlFor="cd-notes">Notes</label><textarea id="cd-notes" className="adm-textarea" rows={3} value={notes} disabled={!canEdit} onChange={(e) => setNotes(e.target.value)} /></div>
      {error && <Note tone="error">{error}</Note>}
      {canEdit && <div style={{ display: "flex", justifyContent: "flex-end" }}><button type="button" className="adm-btn primary" disabled={busy} onClick={save}>{busy ? "Saving…" : "Save details"}</button></div>}
    </>
  );
}

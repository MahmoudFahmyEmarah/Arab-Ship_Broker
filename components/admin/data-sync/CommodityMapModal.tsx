"use client";

// Manual Review → Commodities → "Map this name" (owner rulings, 25 Nov 2026).
//
// Two ways out for a name the catalogue does not know: it is another name for a commodity we already hold (the
// name is saved as an alias), or it is a new commodity, entered with the classification contract's fields —
// family, regime, code, hazard group, default packing. Before saving, the form says how many live listings and
// how many held rows use the name; saving relinks them all in one audited step that the Mapped tab can undo.

import { useEffect, useMemo, useRef, useState } from "react";
import { toast } from "sonner";
import { Check, Loader2 } from "lucide-react";
import type { CommodityQueueRow } from "@/app/(admin)/admin/data-sync/actions";
import { getCommodityMappingContext, mapCommodity, type MappingContext } from "@/app/(admin)/admin/data-sync/review-actions";
import { C, btn } from "./ui";
import { Choice, ModalShell, PickList, fieldStyle, hintStyle, labelStyle, spin } from "./review-shared";

const REGIMES = [
  { value: "GRAIN", label: "GRAIN — International Grain Code", code: "GRAIN" },
  { value: "IMSBC", label: "IMSBC — solid bulk cargo with a schedule", code: "" },
  { value: "CSS", label: "CSS — stowed and secured (packed, steel, units)", code: "CSS-12" },
  { value: "MULTI-PARCEL", label: "MULTI-PARCEL — several commodities in one order", code: "MULTI-PARCEL" },
] as const;
const GROUPS = ["A", "B", "C", "A and B"] as const;

const plural = (n: number, one: string, many = `${one}s`) => `${n} ${n === 1 ? one : many}`;

export function CommodityMapModal({ row, onClose, onDone }: { row: CommodityQueueRow; onClose: () => void; onDone: () => void }) {
  const [ctx, setCtx] = useState<MappingContext | null>(null);
  const [loadError, setLoadError] = useState<string | null>(null);
  const [kind, setKind] = useState<"alias" | "new">("alias");
  const [find, setFind] = useState("");
  const [commodityId, setCommodityId] = useState("");
  const [name, setName] = useState(row.raw_name);
  const [family, setFamily] = useState("");
  const [regime, setRegime] = useState<string>("");
  const [code, setCode] = useState("");
  const [hazardGroup, setHazardGroup] = useState("");
  const [defaultPacking, setDefaultPacking] = useState("Unverified");
  const [dryCss, setDryCss] = useState(false);
  const [note, setNote] = useState("");
  const [saving, setSaving] = useState(false);
  const ref = useRef<HTMLDivElement>(null);

  useEffect(() => { const k = (e: KeyboardEvent) => { if (e.key === "Escape") onClose(); }; window.addEventListener("keydown", k); return () => window.removeEventListener("keydown", k); }, [onClose]);
  useEffect(() => {
    let c = false;
    (async () => {
      const res = await getCommodityMappingContext(row.id);
      if (c) return;
      if (!res.success) { setLoadError(res.error); return; }
      setCtx(res.data);
    })();
    return () => { c = true; };
  }, [row.id]);

  const shown = useMemo(() => {
    const q = find.trim().toLowerCase();
    const all = ctx?.catalogue ?? [];
    if (!q) return all;
    return all.filter((o) => o.name.toLowerCase().includes(q) || o.aliases.some((a) => a.toLowerCase().includes(q)));
  }, [ctx, find]);
  const picked = ctx?.catalogue.find((o) => o.id === commodityId) ?? null;

  const changeRegime = (v: string) => {
    setRegime(v);
    const preset = REGIMES.find((r) => r.value === v)?.code ?? "";
    // only fill a code the reviewer has not written themselves
    if (!code.trim() || REGIMES.some((r) => r.code && r.code === code.trim())) setCode(preset);
    if (v !== "IMSBC") setHazardGroup("");
    if (v !== "CSS") setDryCss(false);
  };

  const incomplete = kind === "alias"
    ? !commodityId
    : !name.trim() || !family || !regime || !code.trim() || !defaultPacking || (regime === "IMSBC" && !hazardGroup);

  const submit = async () => {
    setSaving(true);
    const res = await mapCommodity(row.id, kind === "alias"
      ? { mode: "alias", commodityId }
      : { mode: "new", name, family, regime, code, hazardGroup: regime === "IMSBC" ? hazardGroup : null, defaultPacking, dryCss, note: note || null });
    setSaving(false);
    if (!res.success) { toast.error(res.error); return; }
    const d = res.data;
    const parts = [
      `${plural(d.relinked, "listing")} relinked`,
      d.cargoTypeChanged ? `${d.cargoTypeChanged} changed cargo type` : "",
      d.release?.released ? `${plural(d.release.released, "held row")} released` : "",
      d.release?.heldAsDuplicate ? `${plural(d.release.heldAsDuplicate, "row")} now held as a possible duplicate` : "",
    ].filter(Boolean).join(" · ");
    toast.success(`"${row.raw_name}" now resolves to ${d.masterName}${d.created ? " (new commodity)" : ""} — ${parts}.`);
    if (d.skipped.length)
      toast.warning(`${plural(d.skipped.length, "listing")} could not be relinked and ${d.skipped.length === 1 ? "was" : "were"} left as ${d.skipped.length === 1 ? "it is" : "they are"}: ${d.skipped.slice(0, 5).map((s) => `${s.ref ?? "—"} (${s.error})`).join("; ")}`, { duration: 15000 });
    if (d.releaseError)
      toast.warning(`The name is mapped, but the held rows were not released: ${d.releaseError}. Run the gate again on their batch.`, { duration: 15000 });
    onDone();
  };

  const u = ctx?.usage;
  return (
    <ModalShell innerRef={ref} onClose={onClose} title={`Map "${row.raw_name}"`} subtitle="A commodity name the catalogue does not know. Choose what it is.">
      <div style={{ display: "flex", flexDirection: "column", gap: 16 }}>
        <div role="status" style={{ padding: "10px 12px", borderRadius: 9, background: C.sunken, border: `1px solid ${C.line}`, fontSize: 12.5, color: C.ink2, lineHeight: 1.55 }}>
          {loadError ? <span style={{ color: C.red }}>{loadError}</span> : !u ? <span><Loader2 size={13} style={{ ...spin, verticalAlign: "-2px", marginRight: 6 }} />Counting what uses this name…</span> : (
            <>
              <strong style={{ color: C.navy }}>{plural(u.live, "live listing")}</strong> {u.live === 1 ? "uses" : "use"} this name{u.live ? ` (${u.open} open)` : ""}
              {" · "}<strong style={{ color: C.navy }}>{plural(u.held, "held row")}</strong> waiting in open batches.
              {u.sampleRefs.length > 0 && <span style={{ fontFamily: C.mono, color: C.ink3 }}> {u.sampleRefs.join(" · ")}</span>}
              <div style={{ marginTop: 4, color: C.ink3 }}>
                Saving relinks them all at once. Each listing is re-classified, so its cargo type, regime or grain flag can change and its matches refresh. You can undo it from the Mapped tab.
              </div>
            </>
          )}
        </div>

        <div style={{ display: "flex", gap: 10 }}>
          <Choice on={kind === "alias"} onClick={() => setKind("alias")} title="Another name for a commodity we hold" text="A spelling, a trade name or a grade of something already in the catalogue. Saved as an alias." />
          <Choice on={kind === "new"} onClick={() => setKind("new")} title="A new commodity" text="Not in the catalogue yet. Added with its family, regime, code and default packing." />
        </div>

        {kind === "alias" ? (
          <div>
            <label style={labelStyle} htmlFor="cm-find">The commodity it belongs to</label>
            <input id="cm-find" value={find} onChange={(e) => setFind(e.target.value)} placeholder="Search by name or alias…" style={{ ...fieldStyle, marginBottom: 8 }} />
            <PickList label="Commodity" value={commodityId} onChange={setCommodityId}
              options={shown.map((o) => ({ value: o.id, label: `${o.name} · ${o.regime}${o.code && o.code !== o.regime ? ` · ${o.code}` : ""}` }))} />
            <div style={hintStyle}>
              {picked
                ? <>&ldquo;{row.raw_name}&rdquo; will resolve to <strong>{picked.name}</strong> — {picked.family ?? "no family"}, {picked.regime}{picked.code && picked.code !== picked.regime ? `, ${picked.code}` : ""}. Packing still comes from each message.</>
                : ctx && shown.length === 0 ? "Nothing in the catalogue matches. If it really is new, choose “A new commodity”." : "Pick the commodity; nothing about that commodity changes."}
            </div>
          </div>
        ) : (
          <>
            <div><label style={labelStyle} htmlFor="cm-name">Name in the catalogue</label><input id="cm-name" value={name} onChange={(e) => setName(e.target.value)} style={fieldStyle} />
              <div style={hintStyle}>The plain commodity, without packing or grade (&ldquo;Urea&rdquo;, not &ldquo;Urea in bags&rdquo;). If it differs from the queued name, that name is kept as an alias.</div>
            </div>
            <div style={{ display: "grid", gridTemplateColumns: "repeat(auto-fit, minmax(230px, 1fr))", gap: 14 }}>
              <div><label style={labelStyle} htmlFor="cm-family">Family</label>
                <select id="cm-family" value={family} onChange={(e) => setFamily(e.target.value)} style={fieldStyle}>
                  <option value="">Choose…</option>
                  {(ctx?.families ?? []).map((f) => <option key={f} value={f}>{f}</option>)}
                </select>
              </div>
              <div><label style={labelStyle} htmlFor="cm-regime">Regime</label>
                <select id="cm-regime" value={regime} onChange={(e) => changeRegime(e.target.value)} style={fieldStyle}>
                  <option value="">Choose…</option>
                  {REGIMES.map((r) => <option key={r.value} value={r.value}>{r.label}</option>)}
                </select>
              </div>
              <div><label style={labelStyle} htmlFor="cm-code">Code</label>
                <input id="cm-code" value={code} onChange={(e) => setCode(e.target.value)} placeholder={regime === "IMSBC" ? "the IMSBC schedule name" : regime === "CSS" ? "CSS-06, CSS-10, CSS-12…" : ""} style={fieldStyle} />
              </div>
              {regime === "IMSBC" && (
                <div><label style={labelStyle} htmlFor="cm-group">IMSBC group</label>
                  <select id="cm-group" value={hazardGroup} onChange={(e) => setHazardGroup(e.target.value)} style={fieldStyle}>
                    <option value="">Choose…</option>
                    {GROUPS.map((g) => <option key={g} value={g}>{g}</option>)}
                  </select>
                </div>
              )}
              <div><label style={labelStyle} htmlFor="cm-packing">Default packing</label>
                <select id="cm-packing" value={defaultPacking} onChange={(e) => setDefaultPacking(e.target.value)} style={fieldStyle}>
                  {(ctx?.packing ?? ["Unverified"]).map((p) => <option key={p} value={p}>{p}</option>)}
                </select>
              </div>
            </div>
            <div style={{ ...hintStyle, marginTop: -6 }}>
              Default packing is what is assumed when a message does not say. Choose <strong>Unverified</strong> unless the commodity is only ever carried one way — a guess here would classify listings wrongly.
            </div>
            {regime === "CSS" && (
              <label style={{ display: "flex", alignItems: "flex-start", gap: 8, fontSize: 13, color: C.ink2, cursor: "pointer", lineHeight: 1.45 }}>
                <input type="checkbox" checked={dryCss} onChange={(e) => setDryCss(e.target.checked)} style={{ marginTop: 3 }} />
                <span>Traded as dry bulk when carried in bulk <span style={{ color: C.ink3 }}>(like scrap, slag or pig iron: stowed under the CSS Code, but the cargo type stays Dry Bulk)</span></span>
              </label>
            )}
            <div><label style={labelStyle} htmlFor="cm-note">Note <span style={{ color: C.ink3, fontWeight: 400 }}>(optional — why these values)</span></label>
              <textarea id="cm-note" value={note} onChange={(e) => setNote(e.target.value)} rows={2} style={{ ...fieldStyle, resize: "vertical" }} />
            </div>
          </>
        )}
      </div>
      <div style={{ display: "flex", gap: 10, marginTop: 22 }}>
        <button onClick={submit} disabled={saving || incomplete || !ctx} style={{ ...btn("primary"), opacity: saving || incomplete || !ctx ? 0.5 : 1 }}>
          {saving ? <Loader2 size={15} style={spin} /> : <Check size={15} />}
          {kind === "alias" ? "Save alias" : "Add commodity"}{u && u.live + u.held > 0 ? ` and relink ${u.live + u.held}` : ""}
        </button>
        <button onClick={onClose} style={btn("ghost")}>Cancel</button>
      </div>
    </ModalShell>
  );
}

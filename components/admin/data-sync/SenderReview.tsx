"use client";

// Manual Review → Senders (owner rulings, 25 Nov 2026).
//
// A cargo's identity includes who circulates it. Email names that party by a mail domain, WhatsApp by a phone
// number, the workbook by what was typed in a cell — so one broker's cargo only meets itself across the three
// sources once every way the broker is written points at one broker. Senders no alias knows are let through
// (never held) and wait here:
//   • Pending / Linked / Ignored — link a sender to a broker (existing or new), ignore it, undo a link
//   • Brokers                    — the list itself: rename, merge two entries for one broker, undo a merge,
//                                  take an alias off
//   • Same cargo twice           — listings that now share an identity. Read-only: nothing is merged here.

import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { toast } from "sonner";
import { ArrowRight, Ban, Check, ChevronDown, ChevronRight, CopyCheck, GitMerge, Link2, Loader2, Pencil, Undo2, Unlink, UserRound, Users } from "lucide-react";
import {
  linkSender, listBrokers, listLiveTwins, listSenderQueue, mergeBrokers, renameBroker, setSenderStatus, unlinkSender, unmergeBroker,
  type BrokerRow, type SenderQueueRow, type SenderStatus, type TwinGroup,
} from "@/app/(admin)/admin/data-sync/review-actions";
import { describeSenderKey } from "@/lib/sync/sender-key";
import { Badge, Seg, C, btn, relTime } from "./ui";
import { Choice, Empty, Loading, ModalShell, PickList, fieldStyle, hintStyle, iconChip, labelStyle, listStyle, rowStyle, spin } from "./review-shared";

type View = SenderStatus | "brokers" | "twins";

const SOURCE_LABEL: Record<string, string> = { email: "email", whatsapp: "WhatsApp", upload: "workbook" };
const plural = (n: number, one: string, many = `${one}s`) => `${n} ${n === 1 ? one : many}`;
const twinNote = (n: number) => (n ? ` ${plural(n, "cargo", "cargoes")} now ${n === 1 ? "sits" : "sit"} on two listings — see “Same cargo twice”.` : "");
/** Rows of open batches follow a re-key; one the gate could not re-check must be re-gated before its batch commits. */
const stagedNote = (s: { rows: number; notRechecked: number }) =>
  !s.rows ? "" : ` ${plural(s.rows, "row")} waiting in Review moved too${s.notRechecked ? ` — ${s.notRechecked} could not be re-checked: run the gate again on that batch before committing it` : ""}.`;

export function SenderQueue({ onChange }: { onChange: () => void }) {
  const [view, setView] = useState<View>("pending");
  return (
    <>
      <div style={{ marginBottom: 12 }}>
        <Seg
          value={view} onChange={setView}
          options={[
            { value: "pending", label: "Pending" }, { value: "linked", label: "Linked" }, { value: "ignored", label: "Ignored" },
            { value: "brokers", label: "Brokers" }, { value: "twins", label: "Same cargo twice" },
          ] as const}
        />
      </div>
      {view === "brokers" ? <BrokerList onChange={onChange} />
        : view === "twins" ? <TwinList />
        : <SenderList key={view} status={view} onChange={onChange} />}
    </>
  );
}

// ── the queue ────────────────────────────────────────────────────────────────
function SenderList({ status, onChange }: { status: SenderStatus; onChange: () => void }) {
  const [rows, setRows] = useState<SenderQueueRow[] | null>(null);
  const [linking, setLinking] = useState<SenderQueueRow | null>(null);
  const [busy, setBusy] = useState<string | null>(null);

  const reload = useCallback(async () => {
    const res = await listSenderQueue(status);
    if (!res.success) { toast.error(res.error); setRows([]); return; }
    setRows(res.data);
    onChange();
  }, [status, onChange]);
  useEffect(() => { let c = false; (async () => { await Promise.resolve(); if (!c) await reload(); })(); return () => { c = true; }; }, [reload]);

  const act = async (r: SenderQueueRow, what: "ignore" | "restore" | "unlink") => {
    if (what === "unlink" && !confirm(`Unlink this sender from ${r.broker_name ?? "its broker"}? Its listings go back to the unlinked sender, and the sender returns to Pending.`)) return;
    setBusy(r.sender_key);
    if (what === "unlink") {
      const res = await unlinkSender(r.sender_key);
      setBusy(null);
      if (!res.success) { toast.error(res.error); return; }
      toast.success(`Unlinked — ${plural(res.data.rekeyed, "listing")} returned to the unlinked sender.${stagedNote(res.data.staged)}`);
    } else {
      const res = await setSenderStatus(r.sender_key, what === "ignore" ? "ignored" : "pending");
      setBusy(null);
      if (!res.success) { toast.error(res.error); return; }
      toast.success(what === "ignore" ? "Sender moved out of the queue." : "Sender returned to Pending.");
    }
    await reload();
  };

  return (
    <>
      {status === "pending" && (
        <p style={{ fontSize: 12.5, color: C.ink3, margin: "0 0 14px", lineHeight: 1.55, maxWidth: 700 }}>
          Senders no broker is linked to yet. Their cargoes are not held — they are listed under the sender as written.
          Linking a sender to a broker lets its cargoes meet the same broker&rsquo;s cargoes from the other sources,
          so the same cargo is recognised whether it arrived by email, WhatsApp or the workbook.
        </p>
      )}
      {rows === null ? <Loading /> : rows.length === 0 ? (
        <Empty icon={<UserRound size={26} />} text={status === "pending" ? "Nothing to review — every sender is linked to a broker." : `No ${status} senders.`} />
      ) : (
        <div style={listStyle}>
          {rows.map((r, i) => {
            const d = describeSenderKey(r.sender_key);
            return (
              <div key={r.sender_key} style={rowStyle(i)}>
                <span style={iconChip}><UserRound size={17} /></span>
                <div style={{ minWidth: 0, flex: 1 }}>
                  <div style={{ fontSize: 14, fontWeight: 600, color: C.navy, overflowWrap: "anywhere" }}>
                    {d.value}
                    {r.seen_count > 1 && <span style={{ marginLeft: 8, fontSize: 11.5, fontWeight: 600, color: C.ink3 }}>&times;{r.seen_count}</span>}
                  </div>
                  <div style={{ fontSize: 12, color: C.ink3, fontFamily: C.mono, overflowWrap: "anywhere" }}>
                    {d.kind}
                    {r.raw && r.raw !== d.value ? ` · written “${r.raw}”` : ""}
                    {r.source ? ` · ${SOURCE_LABEL[r.source] ?? r.source}` : ""}
                    {r.sample_ref ? ` · ${r.sample_ref}` : ""}
                    {` · last seen ${relTime(r.last_seen)}`}
                  </div>
                </div>
                {status === "pending" ? (
                  <>
                    <button onClick={() => act(r, "ignore")} disabled={busy === r.sender_key} style={btn("ghost")}>
                      {busy === r.sender_key ? <Loader2 size={14} style={spin} /> : <Ban size={14} />} Ignore
                    </button>
                    <button onClick={() => setLinking(r)} style={btn("primary")}>Link to a broker <ArrowRight size={14} /></button>
                  </>
                ) : status === "linked" ? (
                  <div style={{ display: "flex", alignItems: "center", gap: 10 }}>
                    <span style={{ fontSize: 13, color: C.ink2 }}><Link2 size={13} style={{ verticalAlign: "-2px", marginRight: 5 }} />{r.broker_name ?? "—"}</span>
                    <button onClick={() => act(r, "unlink")} disabled={busy === r.sender_key} style={btn("ghost")}>
                      {busy === r.sender_key ? <Loader2 size={14} style={spin} /> : <Unlink size={14} />} Unlink
                    </button>
                  </div>
                ) : (
                  <button onClick={() => act(r, "restore")} disabled={busy === r.sender_key} style={btn("ghost")}>
                    {busy === r.sender_key ? <Loader2 size={14} style={spin} /> : <Undo2 size={14} />} Restore
                  </button>
                )}
              </div>
            );
          })}
        </div>
      )}
      {linking && <LinkModal row={linking} onClose={() => setLinking(null)} onDone={async () => { setLinking(null); await reload(); }} />}
    </>
  );
}

function LinkModal({ row, onClose, onDone }: { row: SenderQueueRow; onClose: () => void; onDone: () => void }) {
  const d = describeSenderKey(row.sender_key);
  const [kind, setKind] = useState<"existing" | "new">("existing");
  const [brokers, setBrokers] = useState<BrokerRow[] | null>(null);
  const [find, setFind] = useState("");
  const [brokerId, setBrokerId] = useState("");
  const [newName, setNewName] = useState(row.sender_key.startsWith("n:") ? (row.raw ?? "") : "");
  const [saving, setSaving] = useState(false);
  const ref = useRef<HTMLDivElement>(null);
  useEffect(() => { const k = (e: KeyboardEvent) => { if (e.key === "Escape") onClose(); }; window.addEventListener("keydown", k); return () => window.removeEventListener("keydown", k); }, [onClose]);
  useEffect(() => { let c = false; (async () => { const res = await listBrokers(); if (c) return; if (!res.success) { toast.error(res.error); setBrokers([]); return; } setBrokers(res.data.filter((b) => b.is_active && !b.merged_into)); })(); return () => { c = true; }; }, []);

  const shown = useMemo(() => {
    const q = find.trim().toLowerCase();
    const all = brokers ?? [];
    return q ? all.filter((b) => b.name.toLowerCase().includes(q) || b.aliases.some((a) => (a.raw ?? "").toLowerCase().includes(q) || a.alias_key.includes(q))) : all;
  }, [brokers, find]);
  const incomplete = kind === "existing" ? !brokerId : !newName.trim();

  const submit = async () => {
    setSaving(true);
    const res = await linkSender(row.sender_key, kind === "existing" ? { brokerId } : { newName });
    setSaving(false);
    if (!res.success) { toast.error(res.error); return; }
    const r = res.data;
    toast.success(`Linked to ${r.brokerName}${r.created ? " (new broker)" : ""} — ${plural(r.rekeyed, "listing")} moved onto the broker.${stagedNote(r.staged)}${twinNote(r.twins.length)}`, { duration: r.twins.length || r.staged.notRechecked ? 12000 : 5000 });
    onDone();
  };

  return (
    <ModalShell innerRef={ref} onClose={onClose} title={`Link ${d.value}`} subtitle={`${d.kind} — the link covers ${d.scope}${row.seen_count > 1 ? `, seen ${row.seen_count} times` : ""}.`}>
      <div style={{ display: "flex", flexDirection: "column", gap: 16 }}>
        <div style={{ display: "flex", gap: 10 }}>
          <Choice on={kind === "existing"} onClick={() => setKind("existing")} title="A broker on the list" text="This is one more way an existing broker is written. Saved as an alias of it." />
          <Choice on={kind === "new"} onClick={() => setKind("new")} title="A new broker" text="Nobody on the list. Adds the broker and links this sender to it." />
        </div>
        {kind === "existing" ? (
          <div>
            <label style={labelStyle} htmlFor="sl-find">The broker</label>
            <input id="sl-find" value={find} onChange={(e) => setFind(e.target.value)} placeholder="Search by name, domain or number…" style={{ ...fieldStyle, marginBottom: 8 }} />
            {brokers === null ? <Loading /> : (
              <PickList label="Broker" value={brokerId} onChange={setBrokerId}
                options={shown.map((b) => ({ value: b.id, label: `${b.name}${b.listings ? ` · ${plural(b.listings, "listing")}` : ""}` }))} />
            )}
            {brokers !== null && shown.length === 0 && <div style={hintStyle}>No broker matches. If this is a new one, choose &ldquo;A new broker&rdquo;.</div>}
          </div>
        ) : (
          <div>
            <label style={labelStyle} htmlFor="sl-name">Broker name</label>
            <input id="sl-name" value={newName} onChange={(e) => setNewName(e.target.value)} placeholder="The firm as you want it shown" style={fieldStyle} />
            <div style={hintStyle}>If a broker with this name already exists, the sender is linked to it instead of adding a second entry.</div>
          </div>
        )}
        <div style={hintStyle}>
          Every listing that arrived from this sender moves onto the broker. Nothing is merged or removed: if that makes
          two listings the same cargo, they are listed under &ldquo;Same cargo twice&rdquo; for your decision. You can undo the link from the Linked tab.
        </div>
      </div>
      <div style={{ display: "flex", gap: 10, marginTop: 22 }}>
        <button onClick={submit} disabled={saving || incomplete} style={{ ...btn("primary"), opacity: saving || incomplete ? 0.5 : 1 }}>
          {saving ? <Loader2 size={15} style={spin} /> : <Check size={15} />} {kind === "existing" ? "Link sender" : "Add broker and link"}
        </button>
        <button onClick={onClose} style={btn("ghost")}>Cancel</button>
      </div>
    </ModalShell>
  );
}

// ── the broker list ──────────────────────────────────────────────────────────
function BrokerList({ onChange }: { onChange: () => void }) {
  const [rows, setRows] = useState<BrokerRow[] | null>(null);
  const [find, setFind] = useState("");
  const [open, setOpen] = useState<string | null>(null);
  const [renaming, setRenaming] = useState<BrokerRow | null>(null);
  const [merging, setMerging] = useState<BrokerRow | null>(null);
  const [busy, setBusy] = useState<string | null>(null);

  const reload = useCallback(async () => {
    const res = await listBrokers();
    if (!res.success) { toast.error(res.error); setRows([]); return; }
    setRows(res.data);
    onChange();
  }, [onChange]);
  useEffect(() => { let c = false; (async () => { await Promise.resolve(); if (!c) await reload(); })(); return () => { c = true; }; }, [reload]);

  const shown = useMemo(() => {
    const q = find.trim().toLowerCase();
    const all = rows ?? [];
    return q ? all.filter((b) => b.name.toLowerCase().includes(q) || b.aliases.some((a) => (a.raw ?? "").toLowerCase().includes(q) || a.alias_key.includes(q))) : all;
  }, [rows, find]);

  const undoMerge = async (b: BrokerRow) => {
    if (!confirm(`Separate ${b.name} from ${b.merged_into_name ?? "the broker it was merged into"} again? Its own aliases and the listings that arrived under them return to it.`)) return;
    setBusy(b.id);
    const res = await unmergeBroker(b.id);
    setBusy(null);
    if (!res.success) { toast.error(res.error); return; }
    toast.success(`${b.name} is a separate broker again — ${plural(res.data.aliases, "alias", "aliases")} and ${plural(res.data.rekeyed, "listing")} returned.${stagedNote(res.data.staged)}`);
    await reload();
  };
  const dropAlias = async (b: BrokerRow, aliasKey: string) => {
    const d = describeSenderKey(aliasKey);
    if (!confirm(`Take "${d.value}" off ${b.name}? Listings that arrived under it go back to the unlinked sender, and it returns to the Pending queue.`)) return;
    setBusy(aliasKey);
    const res = await unlinkSender(aliasKey);
    setBusy(null);
    if (!res.success) { toast.error(res.error); return; }
    toast.success(`Alias removed — ${plural(res.data.rekeyed, "listing")} returned to the unlinked sender.${stagedNote(res.data.staged)}`);
    await reload();
  };

  if (rows === null) return <Loading />;
  if (rows.length === 0) return <Empty icon={<Users size={26} />} text="The broker list is empty. It is filled once from the vault's brokers and the platform's own listings; after that, brokers are added here." />;
  return (
    <>
      <div style={{ display: "flex", alignItems: "center", gap: 12, marginBottom: 12, flexWrap: "wrap" }}>
        <input aria-label="Search brokers" value={find} onChange={(e) => setFind(e.target.value)} placeholder="Search by name, domain or number…" style={{ ...fieldStyle, maxWidth: 340 }} />
        <span style={{ fontSize: 12.5, color: C.ink3 }}>{plural(rows.filter((b) => !b.merged_into).length, "broker")} · {plural(rows.filter((b) => b.merged_into).length, "merged entry", "merged entries")}</span>
      </div>
      {shown.length === 0 ? <Empty icon={<Users size={26} />} text="No broker matches that search." /> : (
        <div style={listStyle}>
          {shown.map((b, i) => {
            const isOpen = open === b.id;
            return (
              <div key={b.id} style={{ borderTop: i ? "1px solid var(--ccx-line2)" : "none" }}>
                <div style={{ ...rowStyle(0), opacity: b.merged_into ? 0.75 : 1 }}>
                  <button type="button" onClick={() => setOpen(isOpen ? null : b.id)} aria-expanded={isOpen} aria-label={`${isOpen ? "Hide" : "Show"} the ways ${b.name} is written`}
                    style={{ ...iconChip, border: "none", cursor: "pointer" }}>
                    {isOpen ? <ChevronDown size={17} /> : <ChevronRight size={17} />}
                  </button>
                  <div style={{ minWidth: 0, flex: 1 }}>
                    <div style={{ fontSize: 14, fontWeight: 600, color: C.navy, overflowWrap: "anywhere" }}>{b.name}</div>
                    <div style={{ fontSize: 12, color: C.ink3, fontFamily: C.mono }}>
                      {b.merged_into ? `merged into ${b.merged_into_name ?? "another broker"}` : `${plural(b.aliases.length, "alias", "aliases")} · ${plural(b.listings, "listing")}`}
                      {b.source ? ` · ${b.source.startsWith("vault") ? "from the vault" : b.source === "platform" ? "from the platform's listings" : b.source === "review" ? "added in review" : b.source}` : ""}
                    </div>
                  </div>
                  {b.merged_into ? (
                    <button onClick={() => undoMerge(b)} disabled={busy === b.id} style={btn("ghost")}>
                      {busy === b.id ? <Loader2 size={14} style={spin} /> : <Undo2 size={14} />} Undo merge
                    </button>
                  ) : (
                    <>
                      <button onClick={() => setRenaming(b)} style={btn("ghost")}><Pencil size={14} /> Rename</button>
                      <button onClick={() => setMerging(b)} style={btn("ghost")}><GitMerge size={14} /> Merge into…</button>
                    </>
                  )}
                </div>
                {isOpen && (
                  <div style={{ padding: "0 16px 14px 64px" }}>
                    {b.aliases.length === 0 ? <div style={{ fontSize: 12.5, color: C.ink3 }}>{b.merged_into ? "Its aliases moved to the broker it was merged into." : "No alias yet — nothing resolves to this broker."}</div> : (
                      <ul style={{ listStyle: "none", margin: 0, padding: 0, display: "flex", flexDirection: "column", gap: 6 }}>
                        {b.aliases.map((a) => {
                          const d = describeSenderKey(a.alias_key);
                          return (
                            <li key={a.alias_key} style={{ display: "flex", alignItems: "center", gap: 10, fontSize: 12.5, color: C.ink2 }}>
                              <span style={{ flex: 1, minWidth: 0, overflowWrap: "anywhere" }}>
                                <span style={{ fontFamily: C.mono }}>{d.value}</span>
                                <span style={{ color: C.ink3 }}> · {d.kind.toLowerCase()}{a.moved ? " · came with a merge" : ""}</span>
                              </span>
                              <button onClick={() => dropAlias(b, a.alias_key)} disabled={busy === a.alias_key} style={{ ...btn("ghost"), padding: "4px 9px", fontSize: 12 }}>
                                {busy === a.alias_key ? <Loader2 size={12} style={spin} /> : <Unlink size={12} />} Remove
                              </button>
                            </li>
                          );
                        })}
                      </ul>
                    )}
                  </div>
                )}
              </div>
            );
          })}
        </div>
      )}
      {renaming && <RenameModal broker={renaming} onClose={() => setRenaming(null)} onDone={async () => { setRenaming(null); await reload(); }} />}
      {merging && <MergeModal broker={merging} others={rows.filter((b) => b.id !== merging.id && !b.merged_into)} onClose={() => setMerging(null)} onDone={async () => { setMerging(null); await reload(); }} />}
    </>
  );
}

function RenameModal({ broker, onClose, onDone }: { broker: BrokerRow; onClose: () => void; onDone: () => void }) {
  const [name, setName] = useState(broker.name);
  const [saving, setSaving] = useState(false);
  const ref = useRef<HTMLDivElement>(null);
  useEffect(() => { const k = (e: KeyboardEvent) => { if (e.key === "Escape") onClose(); }; window.addEventListener("keydown", k); return () => window.removeEventListener("keydown", k); }, [onClose]);
  const same = name.trim() === broker.name.trim();
  const submit = async () => {
    setSaving(true);
    const res = await renameBroker(broker.id, name);
    setSaving(false);
    if (!res.success) { toast.error(res.error); return; }
    toast.success("Broker renamed. The old name still resolves to it.");
    onDone();
  };
  return (
    <ModalShell innerRef={ref} onClose={onClose} title="Rename broker" subtitle="Changes how the broker is shown. No listing is touched.">
      <label style={labelStyle} htmlFor="br-name">Name</label>
      <input id="br-name" value={name} onChange={(e) => setName(e.target.value)} style={fieldStyle} />
      <div style={hintStyle}>The old name stays as an alias, so mail and workbooks that still use it keep resolving to this broker. If another broker already has the new name, merge the two instead.</div>
      <div style={{ display: "flex", gap: 10, marginTop: 22 }}>
        <button onClick={submit} disabled={saving || same || !name.trim()} style={{ ...btn("primary"), opacity: saving || same || !name.trim() ? 0.5 : 1 }}>
          {saving ? <Loader2 size={15} style={spin} /> : <Check size={15} />} Save name
        </button>
        <button onClick={onClose} style={btn("ghost")}>Cancel</button>
      </div>
    </ModalShell>
  );
}

function MergeModal({ broker, others, onClose, onDone }: { broker: BrokerRow; others: BrokerRow[]; onClose: () => void; onDone: () => void }) {
  const [find, setFind] = useState("");
  const [intoId, setIntoId] = useState("");
  const [saving, setSaving] = useState(false);
  const ref = useRef<HTMLDivElement>(null);
  useEffect(() => { const k = (e: KeyboardEvent) => { if (e.key === "Escape") onClose(); }; window.addEventListener("keydown", k); return () => window.removeEventListener("keydown", k); }, [onClose]);
  const shown = useMemo(() => { const q = find.trim().toLowerCase(); return q ? others.filter((b) => b.name.toLowerCase().includes(q)) : others; }, [others, find]);
  const into = others.find((b) => b.id === intoId) ?? null;
  const submit = async () => {
    setSaving(true);
    const res = await mergeBrokers(broker.id, intoId);
    setSaving(false);
    if (!res.success) { toast.error(res.error); return; }
    toast.success(`${broker.name} merged into ${into?.name ?? "the broker"} — ${plural(res.data.aliases, "alias", "aliases")} and ${plural(res.data.rekeyed, "listing")} moved.${stagedNote(res.data.staged)}${twinNote(res.data.twins.length)}`, { duration: res.data.twins.length || res.data.staged.notRechecked ? 12000 : 5000 });
    onDone();
  };
  return (
    <ModalShell innerRef={ref} onClose={onClose} title={`Merge ${broker.name} into…`} subtitle="Two entries for one broker become one. The entry you pick below is the one that stays.">
      <label style={labelStyle} htmlFor="bm-find">The broker that stays</label>
      <input id="bm-find" value={find} onChange={(e) => setFind(e.target.value)} placeholder="Search by name…" style={{ ...fieldStyle, marginBottom: 8 }} />
      <PickList label="Broker that stays" value={intoId} onChange={setIntoId}
        options={shown.map((b) => ({ value: b.id, label: `${b.name}${b.listings ? ` · ${plural(b.listings, "listing")}` : ""}` }))} />
      <div style={hintStyle}>
        {into
          ? <><strong>{broker.name}</strong> is retired; its {plural(broker.aliases.length, "alias", "aliases")} and {plural(broker.listings, "listing")} move to <strong>{into.name}</strong>. </>
          : "Pick the entry to keep. "}
        No listing is merged or removed: cargoes that end up on two listings are shown under &ldquo;Same cargo twice&rdquo;. A merge can be undone from this list.
      </div>
      <div style={{ display: "flex", gap: 10, marginTop: 22 }}>
        <button onClick={submit} disabled={saving || !intoId} style={{ ...btn("primary"), opacity: saving || !intoId ? 0.5 : 1 }}>
          {saving ? <Loader2 size={15} style={spin} /> : <GitMerge size={15} />} Merge brokers
        </button>
        <button onClick={onClose} style={btn("ghost")}>Cancel</button>
      </div>
    </ModalShell>
  );
}

// ── the same cargo on two listings (read-only) ───────────────────────────────
function TwinList() {
  const [rows, setRows] = useState<TwinGroup[] | null>(null);
  useEffect(() => {
    let c = false;
    (async () => {
      const res = await listLiveTwins();
      if (c) return;
      if (!res.success) { toast.error(res.error); setRows([]); return; }
      setRows(res.data);
    })();
    return () => { c = true; };
  }, []);
  const qty = (a: number | null, b: number | null) => (a == null && b == null ? "—" : a === b || b == null ? `${a} mt` : a == null ? `${b} mt` : `${a}–${b} mt`);

  return (
    <>
      <p style={{ fontSize: 12.5, color: C.ink3, margin: "0 0 14px", lineHeight: 1.55, maxWidth: 700 }}>
        Listings that share one identity — the same broker, ports, commodity and quantity. Nothing is merged here:
        this list is for your ruling. A pair more than three weeks apart is usually the cargo coming back to the market, not a duplicate.
      </p>
      {rows === null ? <Loading /> : rows.length === 0 ? (
        <Empty icon={<CopyCheck size={26} />} text="No two open listings share an identity." />
      ) : (
        <div style={{ display: "flex", flexDirection: "column", gap: 12 }}>
          {rows.map((g) => (
            <div key={g.identity_key} style={listStyle}>
              <div style={{ padding: "10px 16px", display: "flex", alignItems: "center", gap: 10, background: C.sunken, borderBottom: "1px solid var(--ccx-line2)" }}>
                <span style={{ fontSize: 13.5, fontWeight: 600, color: C.navy }}>{g.commodity ?? "—"}</span>
                <Badge tone="updated">{g.count} listings</Badge>
                <span style={{ marginLeft: "auto", fontSize: 12, color: C.ink3 }}>last seen {relTime(g.last_seen)}</span>
              </div>
              {g.listings.map((l, i) => (
                <div key={l.ref ?? i} style={rowStyle(i)}>
                  <span style={{ fontFamily: C.mono, fontSize: 12.5, fontWeight: 600, color: C.navy, minWidth: 120 }}>{l.ref ?? "—"}</span>
                  <span style={{ flex: 1, minWidth: 200, fontSize: 12.5, color: C.ink2 }}>
                    {l.load ?? "—"} → {l.disch ?? "—"} · {qty(l.qty_min, l.qty_max)}{l.laycan_from ? ` · laycan ${l.laycan_from}` : ""}
                    <span style={{ color: C.ink3 }}>{l.broker ? ` · ${l.broker}` : ""} · seen {relTime(l.seen)}</span>
                  </span>
                  <Badge tone={l.status === "IN" ? "new" : "neutral"}>{l.status ?? "—"}</Badge>
                </div>
              ))}
            </div>
          ))}
        </div>
      )}
    </>
  );
}

"use client";

// The right rail as designed (nr-rail): counterparty reveal, the recap slots
// that mirror the term strips, the subjects checklist, the messages and the
// activity log. Every panel renders the masked read model as the server sent
// it and issues commands through the room's runner.
import * as React from "react";
import { searchOrganizations, type OrgSearchResult } from "@/app/(dashboard)/dashboard/account/company-actions";
import Link from "next/link";
import type { FixtureEventView, FixtureRoomView } from "@/lib/fixture-room/types";
import { relativeTime, shortDateTime } from "@/lib/fixture-room/format";
import { roleLabel } from "@/lib/fixture-room/permissions";
import { missingStandardSubjects, pendingExtension } from "@/lib/fixture-room/subjects";
import type { RunCommand } from "./FixtureRoomClient";
import { Gloss } from "./Gloss";
import { IcLock } from "./icons";
import { PromptDialog, type PromptConfig } from "./PromptDialog";

const initials = (s: string) => s.split(/\s+/).slice(0, 2).map((w) => w[0] ?? "").join("").toUpperCase();

export function CounterpartyCard({ view, run, busy, actForPartyId }: { view: FixtureRoomView; run: RunCommand; busy: boolean; actForPartyId: string | null }) {
  const caps = view.viewer.capabilities;
  const disclosed = view.room.counterpartyDisclosed;
  const principals = view.parties.filter((p) => p.capacity === "principal" && (p.side === "cargo" || p.side === "vessel"));
  const others = view.parties.filter((p) => !(p.capacity === "principal" && (p.side === "cargo" || p.side === "vessel")));
  const mySide = view.viewer.side;
  const myPrincipal = principals.find((p) => p.isViewer);
  const counterparty = principals.find((p) => !p.isViewer && p.side !== mySide) ?? principals.find((p) => !p.isViewer) ?? null;
  const cargoP = principals.find((p) => p.side === "cargo");
  const vesselP = principals.find((p) => p.side === "vessel");
  const actingRelayed = actForPartyId ? view.parties.find((p) => p.id === actForPartyId) : null;
  const [inviteOpen, setInviteOpen] = React.useState(false);
  const [inviteId, setInviteId] = React.useState("");
  const [inviteKind, setInviteKind] = React.useState<"org" | "user">("org");
  const [orgQuery, setOrgQuery] = React.useState("");
  const [orgHits, setOrgHits] = React.useState<OrgSearchResult[]>([]);
  const [pickedOrg, setPickedOrg] = React.useState<OrgSearchResult | null>(null);
  React.useEffect(() => {
    const q = orgQuery.trim();
    if (inviteKind !== "org" || q.length < 2 || pickedOrg) { setOrgHits([]); return; }
    let live = true;
    const t = setTimeout(() => { void searchOrganizations(q).then((rows) => { if (live) setOrgHits(rows.slice(0, 8)); }); }, 250);
    return () => { live = false; clearTimeout(t); };
  }, [orgQuery, inviteKind, pickedOrg]);
  // A principal invites onto its own side only. A mediator has no side of its own, so it
  // must name one explicitly each time: nothing is inferred, and nothing is preselected,
  // so a viewer can never be granted a side's private visibility by default (C2O-012 item 2).
  const ownSide: "cargo" | "vessel" | null = mySide === "cargo" || mySide === "vessel" ? mySide : null;
  const [mediatorSide, setMediatorSide] = React.useState<"cargo" | "vessel" | null>(null);
  const inviteSide = ownSide ?? (view.viewer.isMediator ? mediatorSide : null);
  const canAgree = caps.canAgreeDisclosure && ((myPrincipal && !myPrincipal.disclosureAgreed) || (actingRelayed && actingRelayed.capacity === "principal" && !actingRelayed.disclosureAgreed));
  return (
    <div className="nr-rail__sec" data-testid="counterparty-card">
      <div className="nr-rail__hd">Counterparty <span className="cnt">{disclosed ? "released" : "protected"}</span></div>
      <div className={`nr-cp ${disclosed ? "is-revealed" : "is-locked"}`}>
        <div className="nr-cp__idrow">
          <div className="nr-cp__avatar" aria-hidden="true">{disclosed && counterparty?.name ? initials(counterparty.name) : <IcLock />}</div>
          <div className="nr-cp__id">
            <div className={`nr-cp__name${disclosed && counterparty?.name ? "" : " is-blur"}`}>{counterparty ? (disclosed && counterparty.name ? counterparty.name : counterparty.label) : "Counterparty"}</div>
            <div className={`nr-cp__meta${disclosed ? "" : " is-blur"}`}>{counterparty ? roleLabel(counterparty.side, counterparty.capacity, counterparty.isPlatform) : "—"}{counterparty?.participationMode === "relayed" ? " · relayed by ASB" : ""}</div>
          </div>
        </div>
        {disclosed ? (
          <div className="nr-cp__rows">
            {counterparty?.deskLabel && <div className="nr-cp__row"><span>Desk</span><b>{counterparty.deskLabel}</b></div>}
            <div className="nr-cp__row"><span>Contact</span><b>via the ASB desk</b></div>
            <div className="nr-cp__row"><span>Status</span><b>{counterparty?.status ?? "—"}</b></div>
          </div>
        ) : (
          <>
            <p className="nr-cp__note">Released once both principals agree to disclose. Personal email and phone are never shown in the room.</p>
            <div className="nr-cp__pays">
              <span className={`nr-cp__pay ${cargoP?.disclosureAgreed ? "is-paid" : ""}`}>{cargoP?.disclosureAgreed ? "✓" : "○"} Cargo{cargoP?.isViewer ? " (you)" : ""}</span>
              <span className={`nr-cp__pay ${vesselP?.disclosureAgreed ? "is-paid" : ""}`}>{vesselP?.disclosureAgreed ? "✓" : "○"} Vessel{vesselP?.isViewer ? " (you)" : ""}</span>
            </div>
            {canAgree ? (
              <button type="button" className="asb-btn primary nr-cp__cta" disabled={busy} data-testid="disclosure-agree"
                onClick={() => run("disclosure", (b) => ({ ...b, onBehalfOfPartyId: actForPartyId }))}>
                {actingRelayed ? `Record disclosure consent for ${actingRelayed.label}` : "Agree to disclose our identity"}
              </button>
            ) : myPrincipal?.disclosureAgreed ? (
              <div className="nr-cp__waiting">◷ You&apos;ve agreed · awaiting the other side…</div>
            ) : null}
          </>
        )}
      </div>
      {others.length > 0 && (
        <div className="nr-cp__rows" style={{ marginTop: 8 }}>
          {others.map((p) => (
            <div className="nr-cp__row" key={p.id}><span>{roleLabel(p.side, p.capacity, p.isPlatform)}</span><b>{p.isPlatform ? "Arab ShipBroker" : p.name ?? p.label}{p.status !== "active" ? ` · ${p.status}` : ""}</b></div>
          ))}
        </div>
      )}
      {caps.canInvite && (ownSide || view.viewer.isMediator) && (
        <details open={inviteOpen} onToggle={(e) => setInviteOpen((e.target as HTMLDetailsElement).open)} style={{ marginTop: 8 }} data-testid="invite-panel">
          <summary className="fx-link" style={{ cursor: "pointer" }}>{ownSide ? "Invite a viewer or broker onto your side" : "Invite a viewer onto one side"}</summary>
          {!ownSide && (
            <fieldset className="fx-invite-side" data-testid="invite-side">
              <legend>Which side does the viewer join? They will see that side&apos;s private notes.</legend>
              <label><input type="radio" name="fx-invite-side" value="cargo" checked={mediatorSide === "cargo"} onChange={() => setMediatorSide("cargo")} data-testid="invite-side-cargo" /> Cargo side</label>
              <label><input type="radio" name="fx-invite-side" value="vessel" checked={mediatorSide === "vessel"} onChange={() => setMediatorSide("vessel")} data-testid="invite-side-vessel" /> Vessel side</label>
            </fieldset>
          )}
          <div className="fx-fields" style={{ marginTop: 6 }}>
            <div className="fx-field" style={{ flex: "0 0 120px" }}>
              <label htmlFor="fx-invite-kind">Invite by</label>
              <select id="fx-invite-kind" value={inviteKind} onChange={(e) => setInviteKind(e.target.value as "org" | "user")}><option value="org">Company</option><option value="user">Member id</option></select>
            </div>
            {inviteKind === "org" && (
              <div className="fx-field" style={{ position: "relative" }}>
                <label htmlFor="fx-invite-search">Find a company</label>
                {pickedOrg ? (
                  <div data-testid="invite-picked" style={{ display: "flex", gap: 6, alignItems: "center" }}>
                    <strong>{pickedOrg.name}</strong>
                    <button type="button" className="fx-link" onClick={() => { setPickedOrg(null); setInviteId(""); setOrgQuery(""); }}>Change</button>
                  </div>
                ) : (
                  <input id="fx-invite-search" value={orgQuery} onChange={(e) => setOrgQuery(e.target.value)} placeholder="Type at least 2 letters of the company name" autoComplete="off" />
                )}
                {!pickedOrg && orgHits.length > 0 && (
                  <ul role="listbox" data-testid="invite-hits" style={{ listStyle: "none", margin: "2px 0 0", padding: 0, border: "var(--bd)", background: "var(--asb-white)", maxHeight: 180, overflow: "auto" }}>
                    {orgHits.map((o) => (
                      <li key={o.id} role="option" aria-selected="false">
                        <button type="button" className="fx-link" style={{ display: "block", width: "100%", textAlign: "left", padding: "5px 8px" }}
                          onClick={() => { setPickedOrg(o); setInviteId(o.id); setOrgHits([]); }}>
                          {o.name}{o.country ? ` · ${o.country}` : ""}
                        </button>
                      </li>
                    ))}
                  </ul>
                )}
              </div>
            )}
            <details style={{ flex: "1 0 100%" }}>
              <summary className="nr-muted" style={{ cursor: "pointer" }}>{inviteKind === "org" ? "Or paste a company id" : "Paste the member's id"}</summary>
              <div className="fx-field"><label htmlFor="fx-invite-id">Id</label><input id="fx-invite-id" value={inviteId} onChange={(e) => { setInviteId(e.target.value); setPickedOrg(null); }} placeholder="uuid" /></div>
            </details>
          </div>
          <div className="fx-acts2" style={{ marginTop: 6 }}>
            <button type="button" className="asb-btn" data-testid="invite-submit" disabled={busy || !inviteSide || !/^[0-9a-f-]{36}$/i.test(inviteId)} onClick={() => {
              if (!inviteSide) return;
              void run("invite", (b) => ({
                ...b, side: inviteSide, capacity: "viewer", orgId: inviteKind === "org" ? inviteId : null, userId: inviteKind === "user" ? inviteId : null,
              })).then((ok) => { if (ok) { setInviteId(""); setMediatorSide(null); setPickedOrg(null); setOrgQuery(""); } });
            }}>{inviteSide ? `Invite as ${inviteSide} viewer` : "Choose a side first"}</button>
            <span className="nr-muted">{ownSide ? "Colleagues of your organisation already have access; use this for another firm." : "The side is required every time; nothing is assumed."}</span>
          </div>
        </details>
      )}
    </div>
  );
}

export function RecapRail({ view, run, busy, actForPartyId, hoverSlot, onHover, justAgreed }: {
  view: FixtureRoomView; run: RunCommand; busy: boolean; actForPartyId: string | null; hoverSlot: string | null; onHover: (id: string | null) => void; justAgreed?: Set<string>;
}) {
  const caps = view.viewer.capabilities;
  const latest = view.recaps[0] ?? null;
  const agreed = view.terms.filter((t) => t.status === "agreed").length;
  const vessel = view.snapshot.vessel.vessel;
  return (
    <div className="nr-rail__sec" data-testid="recap-rail">
      <div className="nr-rail__hd">Fixture Recap <span className="cnt">{agreed}/{view.terms.length} agreed</span></div>
      <div className="nr-rail__cap">Each side&apos;s latest per item · a term is agreed when one side accepts the other&apos;s figure.</div>
      <div className="nr-recap">
        <div className="nr-recap__line nr-recap__vessel">
          <span className="nr-recap__k">Vessel</span><span className="nr-recap__v">{String(vessel.vessel_name ?? "TBN")}</span>
        </div>
        {view.terms.map((t) => {
          const locked = t.status === "agreed";
          const cv = locked ? t.agreed?.displayValue ?? "" : t.cargoPosition?.displayValue ?? "—";
          const vv = locked ? t.agreed?.displayValue ?? "" : t.vesselPosition?.displayValue ?? "—";
          return (
            <div key={t.id} className={`rc-item${locked ? " is-locked" : ""}${hoverSlot === t.id ? " is-linked" : ""}${justAgreed?.has(t.id) ? " is-just-filled" : ""}`} data-testid={`recap-slot-${t.code}`}
              onMouseEnter={() => onHover(t.id)} onMouseLeave={() => onHover(null)} title={cv === vv ? cv : `Cargo ${cv} · Vessel ${vv}`}>
              <div className="rc-item__top"><span className="rc-item__k">{t.sortOrder} · {t.label}</span>{locked && <span className="rc-item__lock">✓ agreed</span>}{t.status === "withdrawn" && <span className="rc-item__lock">withdrawn</span>}</div>
              <div className="rc-item__vals">
                <span className={`rc-val c${t.cargoPosition?.isFinal || locked ? " is-set" : ""}`}><em>Cargo</em><Gloss text={cv} /></span>
                <span className={`rc-val v${t.vesselPosition?.isFinal || locked ? " is-set" : ""}`}><em>Vessel</em><Gloss text={vv} /></span>
              </div>
            </div>
          );
        })}
      </div>
      <div className="fx-acts2" style={{ marginTop: 8 }}>
        {caps.canPublishRecap && (
          <button type="button" className="asb-btn" disabled={busy} data-testid="recap-publish" onClick={() => run("publishRecap", (b) => ({ ...b }))}>
            Publish recap v{(latest?.versionNo ?? 0) + 1}
          </button>
        )}
        {latest && <Link href={`/dashboard/fixture-room/${view.room.id}/recap?v=${latest.versionNo}`} className="fx-link">View v{latest.versionNo} ↗</Link>}
      </div>
      {latest && (
        <div className="nr-rail__cap" style={{ marginTop: 6 }} data-testid="recap-latest">
          v{latest.versionNo} published {shortDateTime(latest.publishedAt)} by {latest.publishedByLabel ?? "—"}
          {latest.invalidatedAt ? " · superseded by a later change" : latest.acknowledgedByAllPrincipals ? " · acknowledged by both principals" : ` · ${latest.acknowledgements.length} acknowledgement${latest.acknowledgements.length === 1 ? "" : "s"}`}
          {" "}
          {!latest.invalidatedAt && caps.canAcknowledgeRecap && !latest.viewerAcknowledged && (
            <button type="button" className="fx-link" disabled={busy} data-testid="recap-ack" onClick={() => run("ackRecap", (b) => ({ ...b, recapVersionId: latest.id, onBehalfOfPartyId: actForPartyId }))}>Acknowledge</button>
          )}
        </div>
      )}
    </div>
  );
}

export function SubjectsRail({ view, run, busy, actForPartyId, now }: { view: FixtureRoomView; run: RunCommand; busy: boolean; actForPartyId: string | null; now: number }) {
  const caps = view.viewer.capabilities;
  const [title, setTitle] = React.useState("");
  const [side, setSide] = React.useState<"" | "cargo" | "vessel" | "mediator">("");
  const [due, setDue] = React.useState("");
  const lifted = view.subjects.filter((s) => s.status === "lifted").length;
  const onSubs = view.room.status === "on_subjects";
  const [prompt, setPrompt] = React.useState<PromptConfig | null>(null);
  const closePrompt = React.useCallback(() => setPrompt(null), []);
  return (
    <div className="nr-rail__sec" data-testid="subjects-rail">
      <div className="nr-rail__hd">Subjects <span className="cnt">{lifted}/{view.subjects.length} lifted</span></div>
      {view.room.status === "negotiating" && (
        <div className="nr-subj__hint">{view.subjects.length === 0 ? "Add the subjects the fixture will be on (stem, management approval, C/P details). With none recorded, fixing lands clean." : "Subjects open once every required term is agreed and the deal is fixed on subs."}</div>
      )}
      {view.subjects.map((s) => {
        const canLiftThis = onSubs && s.status === "open" && caps.canLiftSubject;
        return (
          <div key={s.id} data-testid={`subject-row-${s.id}`}>
            <button type="button" className={`nr-subj ${s.status === "lifted" ? "is-lifted" : ""}`} disabled={busy || !canLiftThis} data-testid={`subject-lift-${s.id}`}
              title={canLiftThis ? "Lift this subject" : s.status === "open" ? "Lifting opens once the deal is fixed on subs" : s.status}
              onClick={() => run("liftSubject", (b) => ({ ...b, subjectId: s.id, onBehalfOfPartyId: actForPartyId }))}>
              <span className="nr-subj__box" aria-hidden="true">{s.status === "lifted" ? "✓" : s.status === "failed" ? "✕" : ""}</span>
              <span className="nr-subj__body">
                <span className="nr-subj__name">{s.title}</span>
                <span className="nr-subj__desc">
                  {s.responsibleSide ? `${s.responsibleSide} side` : "either side"}{s.deadlineAt ? ` · by ${shortDateTime(s.deadlineAt)}` : ""}{s.status !== "open" ? ` · ${s.status} ${relativeTime(s.resolvedAt, now)}` : ""}
                  {/* O2ALL-005: flagged, never failed automatically — the parties lift, extend or fail it */}
                  {s.status === "open" && s.deadlineAt && now > 0 && Date.parse(s.deadlineAt) <= now && (
                    <span className="nr-subj__flag is-overdue" data-testid={`subject-overdue-${s.id}`} title="The deadline has passed. Nothing fails automatically: lift it, agree an extension or fail it.">OVERDUE</span>
                  )}
                  {s.status === "open" && s.deadlineAt && now > 0 && Date.parse(s.deadlineAt) > now && Date.parse(s.deadlineAt) - now <= 2 * 3600_000 && (
                    <span className="nr-subj__flag is-due" data-testid={`subject-due-${s.id}`} title="Due within two hours">DUE SOON</span>
                  )}
                </span>
              </span>
            </button>
            {s.status === "open" && onSubs && (caps.canExtendSubject || caps.canFailSubject) && (
              <div className="fx-acts2" style={{ margin: "2px 0 6px 28px" }}>
                {/* O2ALL-006: a new deadline is proposed by one side and takes effect only when the other side accepts */}
                {(() => {
                  const pend = pendingExtension(view.events, s.id);
                  if (!pend) return null;
                  const answerSide = actForPartyId ? view.parties.find((p) => p.id === actForPartyId)?.side ?? null : view.viewer.side;
                  const canAnswer = caps.canExtendSubject && (answerSide === "cargo" || answerSide === "vessel") && answerSide !== pend.proposedBySide;
                  return (
                    <span className="nr-subj__pending" data-testid={`subject-extension-pending-${s.id}`}>
                      New deadline proposed by the {pend.proposedBySide === "cargo" ? "charterer" : "owner"} side: {shortDateTime(pend.deadlineAt)}
                      {canAnswer ? (
                        <>
                          {" · "}<button type="button" className="fx-link" disabled={busy} data-testid={`subject-extension-accept-${s.id}`}
                            onClick={() => { void run("respondExtension", (b) => ({ ...b, subjectId: s.id, accept: true, onBehalfOfPartyId: actForPartyId })); }}>Accept</button>
                          {" · "}<button type="button" className="fx-link" disabled={busy} data-testid={`subject-extension-decline-${s.id}`}
                            onClick={() => { void run("respondExtension", (b) => ({ ...b, subjectId: s.id, accept: false, onBehalfOfPartyId: actForPartyId })); }}>Decline</button>
                        </>
                      ) : " · awaiting the other side"}
                    </span>
                  );
                })()}
                {caps.canExtendSubject && <button type="button" className="fx-link" disabled={busy} data-testid={`subject-extend-${s.id}`} onClick={() => setPrompt({
                  title: "Propose a new subject deadline", testId: "extend-subject",
                  description: `${s.title} · the other side must accept it; until then the current deadline stands.`,
                  fields: [{ name: "date", label: "New deadline (17:00 UTC)", kind: "date", required: true,
                    min: (s.deadlineAt && Date.parse(s.deadlineAt) > Date.now() ? new Date(Date.parse(s.deadlineAt) + 86_400_000) : new Date()).toISOString().slice(0, 10) }],
                  confirmLabel: "Propose",
                  onSubmit: (v) => { void run("extendSubject", (b) => ({ ...b, subjectId: s.id, deadlineAt: `${v.date}T17:00:00Z`, onBehalfOfPartyId: actForPartyId })); },
                })}>Propose new deadline</button>}
                {caps.canFailSubject && <button type="button" className="fx-link" disabled={busy} data-testid={`subject-fail-${s.id}`} onClick={() => setPrompt({
                  title: "Mark the subject failed", testId: "fail-subject", danger: true, description: `${s.title} · failing a subject fails the whole fixture.`,
                  fields: [{ name: "reason", label: "Why did it fail?", kind: "textarea", required: true, maxLength: 500 }],
                  confirmLabel: "Fail the subject and the fixture",
                  onSubmit: (v) => { void run("failSubject", (b) => ({ ...b, subjectId: s.id, reason: v.reason, onBehalfOfPartyId: actForPartyId })); },
                })}>Mark failed</button>}
              </div>
            )}
          </div>
        );
      })}
      {caps.canAddSubject && (
        <div style={{ marginTop: 8 }}>
          {missingStandardSubjects(view.subjects).length > 0 && (
            <div className="fx-acts2" style={{ marginBottom: 6 }} data-testid="subject-standard">
              {missingStandardSubjects(view.subjects).map((std) => (
                <button key={std.key} type="button" className="fx-chip2" disabled={busy} data-testid={`subject-std-${std.key}`} title={std.hint}
                  onClick={() => run("addSubject", (b) => ({ ...b, title: std.title, description: std.hint, responsibleSide: std.responsibleSide, deadlineAt: null }))}>
                  + {std.title.replace(/^Subject /, "")}
                </button>
              ))}
            </div>
          )}
          <div className="fx-fields">
            <div className="fx-field"><label htmlFor="fx-subject-title">New subject</label><input id="fx-subject-title" value={title} maxLength={200} onChange={(e) => setTitle(e.target.value)} placeholder="Sub shippers' / stem approval" /></div>
            <div className="fx-field" style={{ flex: "0 0 120px" }}>
              <label htmlFor="fx-subject-side">Responsible</label>
              <select id="fx-subject-side" value={side} onChange={(e) => setSide(e.target.value as typeof side)}><option value="">either side</option><option value="cargo">cargo side</option><option value="vessel">vessel side</option><option value="mediator">mediator</option></select>
            </div>
            <div className="fx-field" style={{ flex: "0 0 140px" }}>
              <label htmlFor="fx-subject-due">Deadline (17:00 UTC)</label>
              <input id="fx-subject-due" type="date" value={due} min={new Date().toISOString().slice(0, 10)} onChange={(e) => setDue(e.target.value)} />
            </div>
          </div>
          <div className="fx-acts2" style={{ marginTop: 6 }}>
            <button type="button" className="asb-btn" disabled={busy || title.trim().length === 0} data-testid="subject-add"
              onClick={() => run("addSubject", (b) => ({ ...b, title: title.trim(), description: null, responsibleSide: side || null, deadlineAt: due ? `${due}T17:00:00Z` : null })).then((ok) => { if (ok) { setTitle(""); setSide(""); setDue(""); } })}>Add subject</button>
          </div>
        </div>
      )}
      {prompt && <PromptDialog config={prompt} onClose={closePrompt} />}
    </div>
  );
}

export function MessagesPanel({ view, run, busy, now }: { view: FixtureRoomView; run: RunCommand; busy: boolean; now: number }) {
  const caps = view.viewer.capabilities;
  const [body, setBody] = React.useState("");
  const [visibility, setVisibility] = React.useState<"room" | "side" | "mediator">("room");
  const canSide = view.viewer.side === "cargo" || view.viewer.side === "vessel";
  return (
    <div className="nr-rail__sec" data-testid="messages-panel">
      <div className="nr-rail__hd">Messages <span className="cnt">{view.messages.length}</span></div>
      <div className="nr-msgs">
        {view.messages.length === 0 && <div className="nr-rail__cap">No messages yet.</div>}
        {view.messages.map((m) => (
          <div className={`fx-msg lane-${m.side === "mediator" ? "broker" : m.side}`} key={m.id}>
            <div className="fx-bubble">
              <div className="fx-bubble__top"><span className="fx-bubble__who">{m.isMine ? "You" : m.label}</span><span className={`fx-bubble__tag k-${m.kind === "nudge" ? "offer" : "note"}`}>{m.kind === "nudge" ? "NUDGE" : m.visibility === "room" ? "NOTE" : m.visibility === "side" ? "SIDE" : "MEDIATOR"}</span><span className="fx-bubble__t">{relativeTime(m.createdAt, now)}</span></div>
              <div className="fx-bubble__val" style={{ fontWeight: 400 }}>{m.redacted ? <i className="nr-muted">Redacted by an administrator.</i> : m.body}</div>
            </div>
          </div>
        ))}
      </div>
      {caps.canMessage && (
        <div style={{ marginTop: 8 }}>
          <div className="fx-field"><label htmlFor="fx-msg-body">Message</label><textarea id="fx-msg-body" rows={2} maxLength={4000} value={body} onChange={(e) => setBody(e.target.value)} /></div>
          <div className="fx-acts2" style={{ marginTop: 6 }}>
            <select aria-label="Visibility" className="asb-input" value={visibility} onChange={(e) => setVisibility(e.target.value as typeof visibility)}>
              <option value="room">Whole room</option>
              {canSide && <option value="side">My side only</option>}
              {view.viewer.isMediator && <option value="mediator">Mediator only</option>}
            </select>
            <button type="button" className="asb-btn" disabled={busy || body.trim().length === 0} data-testid="message-send"
              onClick={() => run("message", (b) => ({ ...b, body: body.trim(), kind: "note", visibility, termId: null })).then((ok) => { if (ok) setBody(""); })}>Send</button>
          </div>
        </div>
      )}
    </div>
  );
}

export const EVENT_TEXT: Record<string, (p: Record<string, unknown>) => string> = {
  "room.created": () => "opened the room",
  "party.invited": (p) => `invited ${p.label ?? "a party"}`,
  "party.accepted": () => "joined the room",
  "party.declined": () => "declined the invitation",
  "party.disclosure_agreed": () => "agreed to disclose identity",
  "room.counterparty_disclosed": () => "both principals agreed · identities disclosed",
  "proposal.submitted": (p) => `${p.kind === "bid" ? "bid" : "offered"} ${p.displayValue ?? ""} on ${String(p.termLabel ?? "").toLowerCase()}${p.comment ? ` · “${p.comment}”` : ""}`,
  "proposal.withdrawn": (p) => `withdrew ${p.displayValue ?? ""} on ${String(p.termLabel ?? "").toLowerCase()}`,
  "proposal.lapsed": (p) => `the ${p.side} side's ${p.displayValue ?? ""} lapsed`,
  "term.agreed": (p) => `accepted ${p.displayValue ?? ""} · ${String(p.termLabel ?? "").toLowerCase()} agreed`,
  "term.reopened": (p) => `reopened ${String(p.termLabel ?? "").toLowerCase()}${p.reason ? ` · ${p.reason}` : ""}`,
  "term.held": (p) => `put ${String(p.termLabel ?? "").toLowerCase()} on hold`,
  "term.resumed": (p) => `resumed ${String(p.termLabel ?? "").toLowerCase()}`,
  "term.referred": (p) => `referred ${String(p.termLabel ?? "").toLowerCase()} to principal`,
  "term.referral_cleared": (p) => `cleared the referral on ${String(p.termLabel ?? "").toLowerCase()}`,
  "room.continued_from": (p) => `started this negotiation again · continues ${p.previousRef ?? "an earlier room"}`,
  "term.bridge_suggested": (p) => `suggested ${p.displayValue ?? ""} on ${String(p.termLabel ?? "").toLowerCase()} to bridge the gap${p.comment ? ` · “${p.comment}”` : ""}`,
  "subject.added": (p) => `added subject “${p.title}”`,
  "subject.lifted": (p) => `lifted “${p.title}”`,
  "subject.failed": (p) => `failed “${p.title}”${p.reason ? ` · ${p.reason}` : ""}`,
  "subject.extended": (p) => `extended “${p.title}”`,
  "subject.reinstated": (p) => `“${p.title}” is open again · a term was reopened`,
  "subject.deadline_near": (p) => `subject ${p.seq} is due within two hours`,
  "subject.extension_proposed": (p) => `proposed a new deadline for subject ${p.seq}`,
  "subject.extension_declined": (p) => `declined the new deadline proposed for subject ${p.seq}`,
  "subject.overdue": (p) => `subject ${p.seq} passed its deadline · nothing fails automatically`,
  "room.fix_confirmed": (p) => p.awaitingSide ? `confirmed the fixture · awaiting the ${p.awaitingSide === "cargo" ? "charterer" : "owner"} side` : "confirmed the fixture · both sides agree",
  "room.window_extended": () => "extended the negotiation window",
  "room.fixed_on_subjects": () => "recorded FIXED ON SUBS",
  "room.fixed": () => "all subjects lifted · CLEAN FIXED",
  "room.returned_to_negotiation": () => "returned the room to negotiation",
  "recap.published": (p) => `published recap v${p.versionNo}`,
  "recap.acknowledged": (p) => `acknowledged recap v${p.versionNo}`,
  "recap.invalidated": (p) => `recap v${p.versionNo} superseded · ${p.reason ?? ""}`,
  "message.posted": (p) => `posted a ${p.visibility === "room" ? "" : `${p.visibility}-private `}message`,
  "message.redacted": () => "redacted a message",
  "listing_sync.required": (p) => `listing status now required: cargo ${(p.target as Record<string, string> | undefined)?.cargo_status ?? "—"} · vessel ${(p.target as Record<string, string> | undefined)?.vessel_status ?? "—"}`,
  "room.closed": (p) => `closed the room · ${p.reason}${p.note ? ` · ${p.note}` : ""}`,
};

export function eventText(e: FixtureEventView): string {
  return (EVENT_TEXT[e.type] ?? (() => e.type))(e.payload);
}

// newSeqs: the events the room counts as new (other parties' events after the last visit,
// the same list as the banner); lastVisitSeq only places the divider
export function ActivityFeed({ view, now, lastVisitSeq = null, newSeqs }: { view: FixtureRoomView; now: number; lastVisitSeq?: number | null; newSeqs?: Set<number> }) {
  const items = [...view.events].reverse().slice(0, 60);
  const me = new Set(view.viewer.partyIds);
  const lane = (e: FixtureEventView) => (e.actorPartyId && me.has(e.actorPartyId) ? "you" : !e.actorPartyId || e.actorLabel === "System" || e.actorLabel === "Arab ShipBroker" ? "system" : "owner");
  return (
    <div className="nr-rail__sec" data-testid="activity-feed">
      <div className="nr-rail__hd">Activity <span className="cnt">v{view.room.version}</span></div>
      <div className="nr-log">
        {items.map((e) => {
          const l = lane(e);
          return (
            <React.Fragment key={e.id}>
            {lastVisitSeq != null && e.seq === lastVisitSeq && <div className="nr-log__since" data-testid="new-since-divider">Since your last visit ↑</div>}
            <div className={`nr-log__item by-${l}${newSeqs?.has(e.seq) ? " is-new" : ""}`} data-testid={`event-${e.seq}`}>
              <div className={`nr-log__who ${l === "you" ? "you" : ""}`}>{l === "you" ? "You" : e.actorLabel}{e.onBehalfOfLabel ? ` (for ${e.onBehalfOfLabel})` : ""}</div>
              <div className="nr-log__txt">{eventText(e)}</div>
              <div className="nr-log__time">#{e.seq} · {relativeTime(e.at, now)}</div>
            </div>
            </React.Fragment>
          );
        })}
      </div>
    </div>
  );
}

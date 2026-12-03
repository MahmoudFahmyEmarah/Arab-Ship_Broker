"use server";

// Admin → Commodities — the classification rules editor (owner rulings, 25 Nov 2026).
//
//   1. a rule change re-classifies the commodity's listings at once, after a preview;
//   2. every change is a version: History, with Revert;
//   3. the workbook's classification sheet and the Database view do not write a rule — what they say waits in
//      Proposed changes;
//   4. only the owner and super admins change a rule, an alias, a merge, a revert or decide a proposal.
//
// Every write goes through one database function (migration 20261126100000), which asserts the super admin
// again, takes the catalogue's lock, opens a reference version and writes the history row. This file adds what
// the database cannot do by itself: the strict data-quality gate on the commodity as it would be, the typed
// confirmation above 25 listings, the rows of open batches (re-classified and judged again by the gate) and
// the module's audit trail. Any seat with Commodities access reads the rules and their history.

import { revalidatePath } from "next/cache";
import { unstable_rethrow } from "next/navigation";
import { validateRow } from "@/lib/dq/gate";
import { refusalText } from "@/lib/dq/admin-gate";
import { logAudit } from "@/lib/admin/data-sync-audit";
import { getSupabaseAdminClient } from "@/lib/supabase/admin";
import { requireAdmin } from "@/lib/admin/require-admin";
import { findStagedRowsOf, reclassifyStagedRows, releaseHeldRows, type StagedRef } from "@/lib/sync/review";

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
/** Owner ruling, 26 Nov 2026: above this many listings a change is confirmed by typing the commodity's name. */
const TYPED_ABOVE = 25;
const PATCH_KEYS = ["canonical_name", "regime", "official_code", "hazard_group", "family", "default_packing", "dry_css", "ref_note", "display_aliases", "is_active", "cargo_type"] as const;

type Result<T = undefined> =
  | ({ success: true } & (T extends undefined ? object : { data: T }))
  | { success: false; error: string; /** the change needs the commodity's name typed: how many listings it touches */ needsName?: { name: string; listings: number } };

export type RulePatch = Partial<{
  canonical_name: string; regime: string; official_code: string; hazard_group: string; family: string;
  default_packing: string; dry_css: boolean; ref_note: string | null; display_aliases: string[]; is_active: boolean; cargo_type: string;
}>;

type Client = ReturnType<typeof getSupabaseAdminClient>;

async function reader() {
  const u = await requireAdmin({ section: "commodities" });
  return { c: getSupabaseAdminClient(), canEdit: u.tier === "super" };
}
/** The owner or a super admin (ruling 4). The database asserts the same on the actor it is given. */
async function ruleWriter() {
  const u = await requireAdmin({ section: "commodities", edit: true });
  if (u.tier !== "super") throw new Error("Only the owner or a super admin can change a classification rule.");
  return { c: getSupabaseAdminClient(), actor: u.rowId, who: { id: u.rowId, name: u.fullName } };
}
const fail = (e: unknown, fallback: string): { success: false; error: string } => {
  unstable_rethrow(e);
  return { success: false, error: e instanceof Error ? e.message : fallback };
};
/** "RULE_INVALID: the code is required" → the sentence, without the code the database prefixes. */
const plain = (msg: string): string =>
  /lock timeout/i.test(msg)
    ? "The catalogue or its listings are being written by another operation just now (a sync commit, most likely). Nothing was changed — try again in a moment."
    : msg.replace(/^[A-Z_]+:\s*/, "").replace(/^[a-z]/, (ch) => ch.toUpperCase());

function cleanPatch(patch: unknown): Record<string, unknown> | null {
  if (!patch || typeof patch !== "object" || Array.isArray(patch)) return null;
  const out: Record<string, unknown> = {};
  for (const k of PATCH_KEYS) {
    const v = (patch as Record<string, unknown>)[k];
    if (v === undefined) continue;
    if (k === "display_aliases") {
      if (!Array.isArray(v) || v.some((a) => typeof a !== "string")) return null;
      out[k] = (v as string[]).map((a) => a.trim()).filter(Boolean);
    } else if (k === "dry_css" || k === "is_active") {
      if (typeof v !== "boolean") return null;
      out[k] = v;
    } else if (k === "ref_note") {
      out[k] = typeof v === "string" && v.trim() ? v.trim() : null;
    } else {
      if (typeof v !== "string") return null;
      out[k] = v.trim();
    }
  }
  return out;
}

// ── read ─────────────────────────────────────────────────────────────────────
export interface RulePreview {
  errors: string[];
  fields: string[];
  aliasesAdded: string[];
  aliasesRemoved: string[];
  ruleRev: number;
  /** the commodity's listings and how many of them the change would re-classify; null when the patch is invalid */
  listings: { listings: number; open: number; wouldChange: number; /** every listing not at what the rule would say, whatever the change */ differs: number; cargoType: number; grain: number; regime: number; packing: number; sampleRefs: string[] } | null;
  /** listings that carry one of the added names and no commodity yet: they would be linked */
  newlyMatching: number;
  /** uncommitted rows of open batches that carry the commodity: re-classified and gated again */
  stagedRows: number;
  /** what the data-quality gate says about the commodity as it would be */
  gate: { blocked: boolean; text: string } | null;
  /** listings the change touches; above the threshold the name must be typed */
  affected: number;
  typedAbove: number;
}

type RawPreview = {
  errors: string[]; fields: string[]; aliases_added: string[]; aliases_removed: string[]; rule_rev: number; row?: Record<string, unknown>;
  listings: { listings: number; open: number; would_change: number; differs?: number; cargo_type: number; grain: number; regime: number; packing: number; sample_refs: string[] } | null;
  newly_matching: number; staged_rows: number;
};

async function readPreview(c: Client, id: string | null, patch: Record<string, unknown>): Promise<{ raw: RawPreview } | { error: string }> {
  const { data, error } = await c.rpc("fn_commodity_rule_preview", { p_id: id, p_patch: patch });
  if (error) return { error: plain(error.message) };
  return { raw: data as RawPreview };
}

/** The strict gate on the commodity as it would be. An inactive commodity is evaluated for the record, never refused. */
async function gateRule(c: Client, row: Record<string, unknown>, actor: { id: string | null; name: string }, log: boolean): Promise<{ blocked: boolean; text: string }> {
  const strict = row["is_active"] !== false;
  const gate = await validateRow(c, "commodities", row, "admin", actor, log, { strict });
  return { blocked: strict && !!gate.blocked, text: gate.blocked ? refusalText(gate) : "" };
}

const toPreview = (p: RawPreview, gate: RulePreview["gate"]): RulePreview => {
  const l = p.listings;
  return {
    errors: p.errors ?? [], fields: p.fields ?? [], aliasesAdded: p.aliases_added ?? [], aliasesRemoved: p.aliases_removed ?? [], ruleRev: Number(p.rule_rev ?? 0),
    listings: l ? { listings: Number(l.listings), open: Number(l.open), wouldChange: Number(l.would_change), differs: Number(l.differs ?? l.would_change), cargoType: Number(l.cargo_type), grain: Number(l.grain), regime: Number(l.regime), packing: Number(l.packing), sampleRefs: l.sample_refs ?? [] } : null,
    newlyMatching: Number(p.newly_matching ?? 0), stagedRows: Number(p.staged_rows ?? 0), gate,
    affected: Number(l?.would_change ?? 0) + Number(p.newly_matching ?? 0), typedAbove: TYPED_ABOVE,
  };
};

/** What a change would do, before it is made. Writes nothing (the gate is asked without logging). */
export async function previewRule(id: string | null, patch: RulePatch): Promise<Result<RulePreview>> {
  if (id !== null && !UUID_RE.test(id)) return { success: false, error: "Invalid commodity." };
  const clean = cleanPatch(patch);
  if (!clean) return { success: false, error: "That is not a rule change." };
  try {
    const { c } = await reader();
    const p = await readPreview(c, id, clean);
    if ("error" in p) return { success: false, error: p.error };
    const gate = p.raw.errors.length === 0 && p.raw.row ? await gateRule(c, p.raw.row, { id: null, name: "Admin commodities · preview" }, false) : null;
    return { success: true, data: toPreview(p.raw, gate) };
  } catch (e) {
    return fail(e, "Could not preview the change.");
  }
}

/** The listings that carry a commodity or one merged into it — what a merge moves. */
async function countListings(c: Client, id: string): Promise<{ name: string; listings: number } | { error: string }> {
  const [{ data: row, error: rErr }, { data: ids, error: fErr }] = await Promise.all([
    c.from("commodities").select("canonical_name").eq("id", id).maybeSingle(),
    c.rpc("fn_commodity_family_ids", { p_id: id }),
  ]);
  if (rErr ?? fErr) return { error: (rErr ?? fErr)!.message };
  if (!row) return { error: "That commodity no longer exists." };
  const { count, error } = await c.from("cargo_listings").select("id", { count: "exact", head: true }).in("commodity_id", (ids as string[] | null) ?? [id]);
  if (error) return { error: error.message };
  return { name: String((row as { canonical_name: string }).canonical_name), listings: count ?? 0 };
}

/** For the Merge tab: how many listings would move, and from which count the name must be typed. */
export async function countCommodityListings(id: string): Promise<Result<{ listings: number; typedAbove: number }>> {
  if (!UUID_RE.test(id)) return { success: false, error: "Invalid commodity." };
  try {
    const { c } = await reader();
    const n = await countListings(c, id);
    if ("error" in n) return { success: false, error: n.error };
    return { success: true, data: { listings: n.listings, typedAbove: TYPED_ABOVE } };
  } catch (e) {
    return fail(e, "Could not count the listings.");
  }
}

export interface HistoryRow {
  id: string; seq: number; commodityId: string; commodityName: string | null; kind: string; fields: string[]; before: Record<string, unknown> | null; after: Record<string, unknown> | null;
  note: string | null; source: string; refVersion: number | null; otherName: string | null; listingsChanged: number; listingsSkipped: number;
  detail: Record<string, unknown>; revertsChangeId: string | null; revertedByChangeId: string | null; actorName: string | null; createdAt: string;
  /** null = it can be reverted; otherwise why not */
  revertBlocked: string | null;
}

/** The versions of one commodity's rule, newest first. */
export async function listRuleHistory(id: string): Promise<Result<HistoryRow[]>> {
  if (!UUID_RE.test(id)) return { success: false, error: "Invalid commodity." };
  try {
    const { c } = await reader();
    const { data, error } = await c
      .from("classification_changes")
      .select("id, seq, commodity_id, kind, fields, before, after, note, source, ref_version, other_commodity_id, listings_changed, listings_skipped, detail, reverts_change_id, reverted_by_change_id, actor, created_at")
      .or(`commodity_id.eq.${id},other_commodity_id.eq.${id}`)
      .order("seq", { ascending: false })
      .limit(200);
    if (error) return { success: false, error: error.message };
    type Raw = { id: string; seq: number; commodity_id: string; kind: string; fields: string[] | null; before: Record<string, unknown> | null; after: Record<string, unknown> | null; note: string | null; source: string; ref_version: number | null; other_commodity_id: string | null; listings_changed: number; listings_skipped: number; detail: Record<string, unknown> | null; reverts_change_id: string | null; reverted_by_change_id: string | null; actor: string | null; created_at: string };
    const rows = (data ?? []) as Raw[];
    const actorIds = [...new Set(rows.map((r) => r.actor).filter((a): a is string => !!a))];
    const otherIds = [...new Set(rows.flatMap((r) => [r.other_commodity_id, r.commodity_id]).filter((a): a is string => !!a))];
    const [people, others] = await Promise.all([
      actorIds.length ? c.from("users").select("id, full_name").in("id", actorIds) : Promise.resolve({ data: [] as { id: string; full_name: string | null }[] }),
      otherIds.length ? c.from("commodities").select("id, canonical_name").in("id", otherIds) : Promise.resolve({ data: [] as { id: string; canonical_name: string }[] }),
    ]);
    const nameOf = new Map(((people.data ?? []) as { id: string; full_name: string | null }[]).map((p) => [p.id, p.full_name]));
    const otherOf = new Map(((others.data ?? []) as { id: string; canonical_name: string }[]).map((o) => [o.id, o.canonical_name]));
    const blocked = (r: Raw): string | null => {
      if (r.reverted_by_change_id) return "Reverted";
      if (r.kind === "revert") return "A revert is not reverted — make the change again";
      if (r.kind === "create") return "A commodity that was created is retired, not un-created";
      if (r.kind === "review") return "Made in Manual Review — undo the mapping there";
      if (r.kind === "merge") return null;      // undone by fn_commodity_unmerge, whatever was edited since
      const later = rows.find((x) => x.seq > r.seq && x.id !== r.id && !x.reverted_by_change_id && x.kind !== "revert"
        && (x.kind === "merge" || (x.fields ?? []).some((f) => (r.fields ?? []).includes(f))));
      return later ? "A later change of the same fields is still in force — revert that one first" : null;
    };
    return { success: true, data: rows.map((r) => ({
      id: r.id, seq: Number(r.seq), commodityId: r.commodity_id, commodityName: otherOf.get(r.commodity_id) ?? null, kind: r.kind, fields: r.fields ?? [], before: r.before, after: r.after, note: r.note, source: r.source, refVersion: r.ref_version,
      otherName: r.other_commodity_id ? otherOf.get(r.other_commodity_id) ?? null : null, listingsChanged: Number(r.listings_changed ?? 0), listingsSkipped: Number(r.listings_skipped ?? 0),
      detail: r.detail ?? {}, revertsChangeId: r.reverts_change_id, revertedByChangeId: r.reverted_by_change_id, actorName: r.actor ? nameOf.get(r.actor) ?? null : null, createdAt: r.created_at,
      revertBlocked: blocked(r),
    })) };
  } catch (e) {
    return fail(e, "Could not read the history.");
  }
}

// ── what a change did, said once ─────────────────────────────────────────────
export interface StagedOutcome { rows: number; changed: number; notRechecked: number; /** rows that could not be brought to the new rule; their commit is refused until they are */ failed: number; error: string | null }
export interface ChangeOutcome {
  changeId: string | null; commodityId: string | null; name: string; kind: string; ruleRev: number | null; refVersion: number | null;
  listingsChanged: number; cargoTypeChanged: number; listingsLinked: number; listingsRestored: number; listingsLeft: number;
  skipped: { ref: string | null; error: string }[]; staged: StagedOutcome; heldReleased: number; rowsHeldAgain: number;
  /** identities two live listings now share (a merge reports them; nothing is merged) */
  twins: number;
}

type RawChange = {
  change_id?: string; commodity_id?: string; name?: string; kind?: string; rule_rev?: number; ref_version?: number;
  listings_changed?: number; cargo_type_changed?: number; listings_linked?: number; listings_restored?: number; listings_rederived?: number; listings_left?: number;
  skipped?: { ref: string | null; error: string }[]; names_added?: string[]; rows_held_again?: number; staged?: unknown; twins?: unknown[];
};

/**
 * The rows of open batches after a change: re-classified, validated and gated again; the rows held under a name
 * the commodity answers to from now on, released. A failure here is reported, never swallowed — the rule change
 * stands, the rows that were not reached stay refused by the commit (reclassifyStagedRows), and
 * reclassifyOpenBatches runs this again.
 */
async function settle(c: Client, r: RawChange, actor: string): Promise<{ staged: StagedOutcome; heldReleased: number }> {
  const refs = (Array.isArray(r.staged) ? r.staged : []) as StagedRef[];
  const staged: StagedOutcome = { rows: refs.length, changed: 0, notRechecked: 0, failed: 0, error: null };
  let heldReleased = 0;
  try {
    const o = await reclassifyStagedRows(c, refs, actor);
    staged.changed = o.changed; staged.notRechecked = o.notRechecked; staged.failed = o.failed; staged.error = o.firstError;
  } catch (e) {
    staged.failed = refs.length;
    staged.error = e instanceof Error ? e.message : "the rows of open batches could not be brought to the new rule";
  }
  // marked with this change, so that reverting it holds them again (fn_commodity_rule_apply, p_reverts)
  if (r.change_id) for (const name of r.names_added ?? []) {
    try { heldReleased += (await releaseHeldRows(c, name, r.change_id)).released; }
    catch (e) { staged.error ??= e instanceof Error ? e.message : `the rows held under "${name}" could not be released`; }
  }
  return { staged, heldReleased };
}
const wentWell = (o: ChangeOutcome): boolean => o.skipped.length === 0 && !o.staged.error && o.staged.notRechecked === 0 && o.staged.failed === 0;

const outcome = (r: RawChange, s: { staged: StagedOutcome; heldReleased: number }): ChangeOutcome => ({
  changeId: r.change_id ?? null, commodityId: r.commodity_id ?? null, name: r.name ?? "", kind: r.kind ?? "edit", ruleRev: r.rule_rev ?? null, refVersion: r.ref_version ?? null,
  listingsChanged: Number(r.listings_changed ?? 0) + Number(r.listings_rederived ?? 0), cargoTypeChanged: Number(r.cargo_type_changed ?? 0), listingsLinked: Number(r.listings_linked ?? 0),
  listingsRestored: Number(r.listings_restored ?? 0), listingsLeft: Number(r.listings_left ?? 0), skipped: r.skipped ?? [], staged: s.staged, heldReleased: s.heldReleased,
  rowsHeldAgain: Number(r.rows_held_again ?? 0), twins: Array.isArray(r.twins) ? r.twins.length : 0,
});

const tally = (o: ChangeOutcome): string => [
  `${o.listingsChanged} listing(s) re-classified`,
  o.cargoTypeChanged ? `${o.cargoTypeChanged} changed cargo type` : "",
  o.listingsLinked ? `${o.listingsLinked} linked` : "",
  o.listingsRestored ? `${o.listingsRestored} restored` : "",
  o.listingsLeft ? `${o.listingsLeft} left as they are` : "",
  o.staged.rows ? `${o.staged.rows} row(s) of open batches judged again` : "",
  o.heldReleased ? `${o.heldReleased} held row(s) released` : "",
  o.skipped.length ? `${o.skipped.length} skipped` : "",
  o.twins ? `${o.twins} identities now shared by two listings` : "",
].filter(Boolean).join(", ");

function refresh() {
  revalidatePath("/admin/commodities");
  revalidatePath("/admin/data-sync");
}

// ── write: one versioned change ──────────────────────────────────────────────
export interface ApplyInput { id: string | null; patch: RulePatch; note: string; expectedRev: number | null; typedName?: string | null }

/** Create or change a rule: edit, rename, aliases, retire, reactivate. One version, listings re-classified at once. */
export async function applyRule(input: ApplyInput): Promise<Result<ChangeOutcome>> {
  if (input.id !== null && !UUID_RE.test(input.id)) return { success: false, error: "Invalid commodity." };
  const clean = cleanPatch(input.patch);
  if (!clean || Object.keys(clean).length === 0) return { success: false, error: "Nothing to change." };
  const note = (input.note ?? "").trim();
  if (!note) return { success: false, error: "Say why in the note — it is what the history shows." };
  try {
    const { c, actor, who } = await ruleWriter();
    const p = await readPreview(c, input.id, clean);
    if ("error" in p) return { success: false, error: p.error };
    if (p.raw.errors.length) return { success: false, error: p.raw.errors.join(" · ") };
    const name = String(p.raw.row?.["canonical_name"] ?? "");
    const affected = Number(p.raw.listings?.would_change ?? 0) + Number(p.raw.newly_matching ?? 0);
    if (affected > TYPED_ABOVE && (input.typedName ?? "").trim() !== name)
      return { success: false, error: `This change re-classifies ${affected} listings — type the commodity's name to confirm.`, needsName: { name, listings: affected } };
    // the strict commodity gate: a rule that data quality refuses is not published
    const gate = await gateRule(c, p.raw.row ?? {}, { id: actor, name: `Admin commodities · ${input.id ? "rule change" : "new commodity"}` }, true);
    if (gate.blocked) return { success: false, error: `Data quality refused this rule: ${gate.text}. Nothing was changed.` };

    const { data, error } = await c.rpc("fn_commodity_rule_apply", { p_id: input.id, p_patch: clean, p_note: note, p_expected_rev: input.expectedRev, p_actor: actor });
    if (error) return { success: false, error: plain(error.message) };
    const r = data as RawChange;
    const o = outcome(r, await settle(c, r, "classification rule changed"));
    await logAudit(c, { actor: who, action: `rule.${o.kind}`, targetKind: "commodity", targetId: o.commodityId, ok: wentWell(o),
      summary: `${o.kind === "create" ? "Added commodity" : "Changed the rule of"} ${o.name} (${(p.raw.fields ?? []).join(", ") || "new"}) — ${tally(o)}`,
      detail: { patch: clean, note, changeId: o.changeId, refVersion: o.refVersion, outcome: o } });
    refresh();
    return { success: true, data: o };
  } catch (e) {
    return fail(e, "Could not change the rule.");
  }
}

export interface RevertPreview {
  kind: string; name: string;
  /** listings the revert touches: every listing of the commodity that is not at what the restored rule says (a revert always re-classifies), or what a merge moved */
  affected: number; typedAbove: number;
  /** the restored rule against today's listings; null for a merge */
  preview: RulePreview | null;
}
type RevertRead = { error: string } | { kind: string; commodityId: string; name: string; affected: number; raw: RawPreview | null };

/** What reverting a change would do today — not what the change did when it was made. Reads only. */
async function readRevert(c: Client, changeId: string): Promise<RevertRead> {
  const { data: ch, error: chErr } = await c.from("classification_changes").select("commodity_id, kind, before, listings_changed").eq("id", changeId).maybeSingle();
  if (chErr) return { error: chErr.message };
  if (!ch) return { error: "That change no longer exists." };
  const row = ch as { commodity_id: string; kind: string; before: Record<string, unknown> | null; listings_changed: number };
  const { data: owner } = await c.from("commodities").select("canonical_name").eq("id", row.commodity_id).maybeSingle();
  const name = String((owner as { canonical_name?: string } | null)?.canonical_name ?? "");
  // a merge is undone by returning the listings it moved
  if (row.kind === "merge") return { kind: row.kind, commodityId: row.commodity_id, name, affected: Number(row.listings_changed ?? 0), raw: null };
  const p = await readPreview(c, row.commodity_id, row.before ?? {});
  if ("error" in p) return { error: p.error };
  // the restored rule is applied to EVERY listing of the commodity, the ones that arrived since included
  const affected = Number(p.raw.listings?.differs ?? p.raw.listings?.would_change ?? 0) + Number(p.raw.newly_matching ?? 0);
  return { kind: row.kind, commodityId: row.commodity_id, name, affected, raw: p.raw };
}

/** History → Revert, before the button: what it would touch today. */
export async function previewRevert(changeId: string): Promise<Result<RevertPreview>> {
  if (!UUID_RE.test(changeId)) return { success: false, error: "Invalid change." };
  try {
    const { c } = await reader();
    const r = await readRevert(c, changeId);
    if ("error" in r) return { success: false, error: r.error };
    const gate = r.raw && r.raw.errors.length === 0 && r.raw.row ? await gateRule(c, r.raw.row, { id: null, name: "Admin commodities · revert preview" }, false) : null;
    return { success: true, data: { kind: r.kind, name: r.name, affected: r.affected, typedAbove: TYPED_ABOVE, preview: r.raw ? toPreview(r.raw, gate) : null } };
  } catch (e) {
    return fail(e, "Could not preview the revert.");
  }
}

/** History → Revert. A merge is undone by the same button. */
export async function revertRuleChange(changeId: string, note: string, typedName?: string | null): Promise<Result<ChangeOutcome>> {
  if (!UUID_RE.test(changeId)) return { success: false, error: "Invalid change." };
  const why = (note ?? "").trim();
  if (!why) return { success: false, error: "Say why in the note — it is what the history shows." };
  try {
    const { c, actor, who } = await ruleWriter();
    const row = await readRevert(c, changeId);
    if ("error" in row) return { success: false, error: row.error };
    const name = row.name;
    if (row.affected > TYPED_ABOVE && (typedName ?? "").trim() !== name)
      return { success: false, error: `Reverting this touches ${row.affected} listings — type the commodity's name to confirm.`, needsName: { name, listings: row.affected } };
    // the strict commodity gate on the rule that comes back (reverting a retirement publishes the commodity again)
    if (row.raw && row.raw.errors.length === 0 && row.raw.row) {
      const gate = await gateRule(c, row.raw.row, { id: actor, name: "Admin commodities · revert" }, true);
      if (gate.blocked) return { success: false, error: `Data quality refused the rule this revert restores: ${gate.text}. Nothing was changed.` };
    }

    const { data, error } = await c.rpc("fn_commodity_rule_revert", { p_change_id: changeId, p_note: why, p_actor: actor });
    if (error) return { success: false, error: plain(error.message) };
    const r = data as RawChange;
    const o = outcome(r, await settle(c, r, "classification rule reverted"));
    await logAudit(c, { actor: who, action: row.kind === "merge" ? "rule.unmerge" : "rule.revert", targetKind: "commodity", targetId: o.commodityId, ok: wentWell(o),
      summary: `${row.kind === "merge" ? "Undid a merge into" : "Reverted a rule change of"} ${o.name || name} — ${tally(o)}`, detail: { reverts: changeId, note: why, changeId: o.changeId, outcome: o } });
    refresh();
    return { success: true, data: o };
  } catch (e) {
    return fail(e, "Could not revert the change.");
  }
}

/**
 * Bring the rows of open batches to a commodity's rule again — after a change whose own pass over them failed
 * or was cut short. The same pass, on the rows that carry the commodity (or one merged into it) now.
 */
export async function reclassifyOpenBatches(commodityId: string): Promise<Result<StagedOutcome>> {
  if (!UUID_RE.test(commodityId)) return { success: false, error: "Invalid commodity." };
  try {
    const { c, who } = await ruleWriter();
    const { data: ids, error: fErr } = await c.rpc("fn_commodity_family_ids", { p_id: commodityId });
    if (fErr) return { success: false, error: fErr.message };
    const refs = await findStagedRowsOf(c, (ids as string[] | null) ?? [commodityId]);
    const o = await reclassifyStagedRows(c, refs, "classification rule changed (again)");
    const staged: StagedOutcome = { rows: o.rows, changed: o.changed, notRechecked: o.notRechecked, failed: o.failed, error: o.firstError };
    await logAudit(c, { actor: who, action: "rule.reclassify_staged", targetKind: "commodity", targetId: commodityId, ok: !staged.error && staged.failed === 0 && staged.notRechecked === 0,
      summary: `Brought ${staged.rows} row(s) of open batches to the commodity's rule again — ${staged.changed} re-classified${staged.failed ? `, ${staged.failed} failed` : ""}${staged.notRechecked ? `, ${staged.notRechecked} not judged by the gate` : ""}`, detail: { staged } });
    revalidatePath("/admin/data-sync");
    return { success: true, data: staged };
  } catch (e) {
    return fail(e, "Could not re-classify the rows of open batches.");
  }
}

/** Two commodities for one thing become one: `fromId` is retired into `intoId`. */
export async function mergeCommodities(fromId: string, intoId: string, note: string, typedName?: string | null): Promise<Result<ChangeOutcome>> {
  if (!UUID_RE.test(fromId) || !UUID_RE.test(intoId)) return { success: false, error: "Invalid commodity." };
  if (fromId === intoId) return { success: false, error: "Choose two different commodities." };
  const why = (note ?? "").trim();
  if (!why) return { success: false, error: "Say why in the note — it is what the history shows." };
  try {
    const { c, actor, who } = await ruleWriter();
    // every listing of the commodity that goes is moved and re-classified
    const n = await countListings(c, fromId);
    if ("error" in n) return { success: false, error: n.error };
    const name = n.name, moving = n.listings;
    if (moving > TYPED_ABOVE && (typedName ?? "").trim() !== name)
      return { success: false, error: `This merge moves ${moving} listings — type the name of the commodity that goes ("${name}") to confirm.`, needsName: { name, listings: moving } };

    const { data, error } = await c.rpc("fn_commodity_merge", { p_from: fromId, p_into: intoId, p_note: why, p_actor: actor });
    if (error) return { success: false, error: plain(error.message) };
    const r = data as RawChange & { merged?: string };
    const o = outcome(r, await settle(c, r, "commodities merged"));
    await logAudit(c, { actor: who, action: "rule.merge", targetKind: "commodity", targetId: intoId, ok: wentWell(o),
      summary: `Merged ${r.merged ?? name} into ${o.name} — ${tally(o)}`, detail: { from: fromId, into: intoId, note: why, changeId: o.changeId, outcome: o } });
    refresh();
    return { success: true, data: o };
  } catch (e) {
    return fail(e, "Could not merge the commodities.");
  }
}

// ── proposed changes ─────────────────────────────────────────────────────────
export type ProposalStatus = "pending" | "applied" | "rejected" | "superseded" | "reverted";
export interface ProposalView {
  id: string; source: "workbook" | "database-view"; name: string; statement: Record<string, unknown>; status: ProposalStatus;
  seenCount: number; firstSeen: string; lastSeen: string; fileName: string | null; decidedAt: string | null; decidedBy: string | null; decisionNote: string | null;
  /** the commodity the name belongs to today (null = the catalogue does not know the name: approving adds it) */
  commodity: { id: string; name: string; ruleRev: number; current: Record<string, unknown> } | null;
}

/**
 * The commodity a proposal about `name` would change: the one the catalogue answers to today, else the one it
 * was proposed against — the same choice fn_classification_proposal_decide makes. Null = a new commodity.
 */
async function proposalTarget(c: Client, name: string, proposedAgainst: string | null): Promise<string | null | { error: string }> {
  const { data, error } = await c.rpc("fn_commodity_by_name", { p_name: name });
  if (error) return { error: `the catalogue could not be asked about "${name}" (${error.message})` };
  return (data as string | null) ?? proposedAgainst ?? null;
}

export async function countPendingProposals(): Promise<number> {
  try {
    const { c } = await reader();
    const { count } = await c.from("classification_proposals").select("id", { count: "exact", head: true }).eq("status", "pending");
    return count ?? 0;
  } catch (e) {
    unstable_rethrow(e);
    return 0;
  }
}

/** The queue ("pending") or what was decided, newest first. */
export async function listProposals(which: "pending" | "decided" = "pending"): Promise<Result<ProposalView[]>> {
  try {
    const { c } = await reader();
    let q = c.from("classification_proposals")
      .select("id, source, name, statement, status, seen_count, first_seen, last_seen, decided_at, decided_by, decision_note, commodity_id, sync_batch ( file_name )");
    q = which === "pending" ? q.eq("status", "pending").order("seq", { ascending: false }) : q.neq("status", "pending").order("decided_at", { ascending: false, nullsFirst: false });
    const { data, error } = await q.limit(300);
    if (error) return { success: false, error: error.message };
    type Raw = { id: string; source: "workbook" | "database-view"; name: string; statement: Record<string, unknown>; status: ProposalStatus; seen_count: number; first_seen: string; last_seen: string; decided_at: string | null; decided_by: string | null; decision_note: string | null; commodity_id: string | null; sync_batch: { file_name?: string | null } | { file_name?: string | null }[] | null };
    const rows = (data ?? []) as unknown as Raw[];

    // A pending name is looked up as the resolver would look it up TODAY — it may have been mapped or merged
    // since — and, when the catalogue no longer answers to it, falls back to the commodity it was proposed
    // against: exactly what fn_classification_proposal_decide will write (proposalTarget).
    const ids = new Map<string, string | null>();
    if (which === "pending") {
      for (let i = 0; i < rows.length; i += 20) {
        const found = await Promise.all(rows.slice(i, i + 20).map((r) => proposalTarget(c, r.name, r.commodity_id)));
        const bad = found.find((f): f is { error: string } => typeof f === "object" && f !== null);
        if (bad) return { success: false, error: bad.error };
        rows.slice(i, i + 20).forEach((r, k) => ids.set(r.id, found[k] as string | null));
      }
    } else rows.forEach((r) => ids.set(r.id, r.commodity_id));
    const cids = [...new Set([...ids.values()].filter((x): x is string => !!x))];
    const people = [...new Set(rows.map((r) => r.decided_by).filter((x): x is string => !!x))];
    const cat: Record<string, unknown>[] = [];
    for (let i = 0; i < cids.length; i += 100) {
      const { data: part, error: cErr } = await c.from("commodities").select("id, canonical_name, rule_rev, regime, official_code, hazard_group, family, default_packing, dry_css, display_aliases, is_active, ref_note, cargo_type").in("id", cids.slice(i, i + 100));
      if (cErr) return { success: false, error: cErr.message };
      cat.push(...((part ?? []) as Record<string, unknown>[]));
    }
    const who = people.length ? await c.from("users").select("id, full_name").in("id", people) : { data: [] as { id: string; full_name: string | null }[] };
    const byId = new Map(cat.map((r) => [String(r["id"]), r]));
    const nameOf = new Map(((who.data ?? []) as { id: string; full_name: string | null }[]).map((p) => [p.id, p.full_name]));
    return { success: true, data: rows.map((r) => {
      const cur = byId.get(ids.get(r.id) ?? "");
      const batch = Array.isArray(r.sync_batch) ? r.sync_batch[0] : r.sync_batch;
      return {
        id: r.id, source: r.source, name: r.name, statement: r.statement ?? {}, status: r.status, seenCount: Number(r.seen_count ?? 1), firstSeen: r.first_seen, lastSeen: r.last_seen,
        fileName: batch?.file_name ?? null, decidedAt: r.decided_at, decidedBy: r.decided_by ? nameOf.get(r.decided_by) ?? null : null, decisionNote: r.decision_note,
        commodity: cur ? { id: String(cur["id"]), name: String(cur["canonical_name"]), ruleRev: Number(cur["rule_rev"] ?? 0), current: cur } : null,
      };
    }) };
  } catch (e) {
    return fail(e, "Could not read the proposed changes.");
  }
}

export interface DecideInput { decision: "approve" | "reject"; overrides?: RulePatch | null; note?: string | null; expectedRev?: number | null; typedName?: string | null }

/** Approve a proposal — an ordinary versioned change, with the reviewer's own values for what the source could not state — or reject it (remembered: the same statement is not asked again). */
export async function decideProposal(id: string, input: DecideInput): Promise<Result<{ status: string; changed: boolean; outcome: ChangeOutcome | null }>> {
  if (!UUID_RE.test(id)) return { success: false, error: "Invalid proposal." };
  if (input.decision !== "approve" && input.decision !== "reject") return { success: false, error: "The decision is approve or reject." };
  const overrides = input.overrides ? cleanPatch(input.overrides) : {};
  if (!overrides) return { success: false, error: "That is not a rule change." };
  const note = (input.note ?? "").trim() || null;
  try {
    const { c, actor, who } = await ruleWriter();
    const { data: pr, error: pErr } = await c.from("classification_proposals").select("name, statement, source, status, commodity_id").eq("id", id).maybeSingle();
    if (pErr) return { success: false, error: pErr.message };
    if (!pr) return { success: false, error: "That proposal no longer exists." };
    const prop = pr as { name: string; statement: Record<string, unknown>; source: string; status: string; commodity_id: string | null };

    if (input.decision === "approve") {
      const target = await proposalTarget(c, prop.name, prop.commodity_id);
      if (typeof target === "object" && target !== null) return { success: false, error: target.error };
      const commodityId = target;
      const patch = { ...(commodityId ? {} : { canonical_name: prop.name }), ...prop.statement, ...overrides };
      const p = await readPreview(c, commodityId, patch);
      if ("error" in p) return { success: false, error: p.error };
      if (p.raw.errors.length) return { success: false, error: p.raw.errors.join(" · ") };
      if ((p.raw.fields ?? []).length > 0 || !commodityId) {
        const name = String(p.raw.row?.["canonical_name"] ?? prop.name);
        const affected = Number(p.raw.listings?.would_change ?? 0) + Number(p.raw.newly_matching ?? 0);
        if (affected > TYPED_ABOVE && (input.typedName ?? "").trim() !== name)
          return { success: false, error: `Approving this re-classifies ${affected} listings — type the commodity's name to confirm.`, needsName: { name, listings: affected } };
        const gate = await gateRule(c, p.raw.row ?? {}, { id: actor, name: "Admin commodities · proposal approved" }, true);
        if (gate.blocked) return { success: false, error: `Data quality refused this rule: ${gate.text}. Nothing was changed.` };
      }
    }

    const { data, error } = await c.rpc("fn_classification_proposal_decide", {
      p_id: id, p_decision: input.decision, p_overrides: Object.keys(overrides).length ? overrides : null, p_note: note, p_expected_rev: input.expectedRev ?? null, p_actor: actor,
    });
    if (error) return { success: false, error: plain(error.message) };
    const r = data as RawChange & { status: string; changed?: boolean };
    const o = r.status === "applied" && r.changed ? outcome(r, await settle(c, r, "proposed rule change approved")) : null;
    await logAudit(c, { actor: who, action: input.decision === "approve" ? "rule.proposal.approve" : "rule.proposal.reject", targetKind: "proposal", targetId: id,
      ok: !o || wentWell(o),
      summary: input.decision === "reject"
        ? `Rejected what the ${prop.source === "workbook" ? "workbook" : "Database view"} says about "${prop.name}" — the same statement will not be asked again`
        : o ? `Approved what the ${prop.source === "workbook" ? "workbook" : "Database view"} says about "${prop.name}" — ${tally(o)}` : `Closed a proposal about "${prop.name}" — the platform already said it`,
      detail: { proposal: id, statement: prop.statement, overrides, note, outcome: o } });
    refresh();
    return { success: true, data: { status: r.status, changed: r.changed === true, outcome: o } };
  } catch (e) {
    return fail(e, "Could not decide the proposal.");
  }
}

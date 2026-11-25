"use server";

// Manual Review — senders, the broker list, and commodity names (owner rulings, 25 Nov 2026).
// Every mutation is gated by requireAdmin({ edit }), runs on the service role through one database function
// (migration 20261125100000) and is written to the module's audit trail. Nothing here merges a listing: a link
// or a merge that makes two live listings the same cargo REPORTS them (ruling: list them, decide later).

import { revalidatePath } from "next/cache";
import { unstable_rethrow } from "next/navigation";
import { validateRow } from "@/lib/dq/gate";
import { logAudit } from "@/lib/admin/data-sync-audit";
import { getSupabaseAdminClient } from "@/lib/supabase/admin";
import { requireAdmin } from "@/lib/admin/require-admin";
import { brokerNameAlias, commodityNameKey, findHeldRows, regateStagedRows, releaseHeldRows, type ReleaseOutcome, type StagedRef } from "@/lib/sync/review";

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const KEY_RE = /^[depn]:.+/;

type Result<T = undefined> =
  | ({ success: true } & (T extends undefined ? object : { data: T }))
  | { success: false; error: string };

async function adminClient() {
  await requireAdmin({ section: "datasync", edit: true });
  return getSupabaseAdminClient();
}
async function adminWrite() {
  const u = await requireAdmin({ section: "datasync", edit: true });
  return { c: getSupabaseAdminClient(), actor: u.rowId, who: { id: u.rowId, name: u.fullName } };
}
const fail = (e: unknown, fallback: string): { success: false; error: string } => {
  unstable_rethrow(e);
  return { success: false, error: e instanceof Error ? e.message : fallback };
};
/** "SENDER_LINK: this sender is already linked…" → the sentence, without the code the database prefixes. */
const plain = (msg: string): string =>
  /lock timeout/i.test(msg)
    ? "The listings are being written by another operation just now (a sync commit, most likely). Nothing was changed — try again in a moment."
    : msg.replace(/^[A-Z_]+:\s*/, "").replace(/^[a-z]/, (c) => c.toUpperCase());

/** What a re-key did to the rows of open batches: how many it moved, and how many the gate could not re-check. */
export interface StagedOutcome { rows: number; notRechecked: number }

// A link, an unlink or a merge also re-keys the uncommitted rows of open batches (otherwise their commit would
// write the old sender back). Their payload changed, so the gate judges them again here; a row it could not
// re-check stays refused by the commit until the gate is run on its batch.
async function settleStaged(c: Awaited<ReturnType<typeof adminClient>>, staged: unknown, actor: string): Promise<StagedOutcome> {
  const rows = (Array.isArray(staged) ? staged : []) as StagedRef[];
  if (rows.length === 0) return { rows: 0, notRechecked: 0 };
  const g = await regateStagedRows(c, rows, actor);
  return { rows: rows.length, notRechecked: g.failed };
}

// ── the same cargo on two listings (read-only) ───────────────────────────────
export interface TwinListing { ref: string | null; status: string | null; broker: string | null; load: string | null; disch: string | null; qty_min: number | null; qty_max: number | null; laycan_from: string | null; seen: string | null }
export interface TwinGroup { identity_key: string; commodity: string | null; count: number; last_seen: string | null; listings: TwinListing[] }

export async function listLiveTwins(): Promise<Result<TwinGroup[]>> {
  try {
    const c = await adminClient();
    const { data, error } = await c.rpc("fn_cargo_identity_twins", { p_keys: null, p_limit: 200 });
    if (error) return { success: false, error: error.message };
    return { success: true, data: (data ?? []) as TwinGroup[] };
  } catch (e) {
    return fail(e, "Could not read the listings that share an identity.");
  }
}

// ── the sender queue ─────────────────────────────────────────────────────────
export type SenderStatus = "pending" | "linked" | "ignored";
export interface SenderQueueRow {
  sender_key: string; raw: string | null; source: string | null; sample_ref: string | null; seen_count: number;
  first_seen: string; last_seen: string; status: SenderStatus; broker_id: string | null; broker_name: string | null;
}

export async function listSenderQueue(status: SenderStatus = "pending"): Promise<Result<SenderQueueRow[]>> {
  try {
    const c = await adminClient();
    const { data, error } = await c
      .from("broker_sender_queue")
      .select("sender_key, raw, source, sample_ref, seen_count, first_seen, last_seen, status, broker_id, broker_entities ( name )")
      .eq("status", status)
      .order("last_seen", { ascending: false })
      .limit(500);
    if (error) return { success: false, error: error.message };
    const rows = ((data ?? []) as unknown as (Omit<SenderQueueRow, "broker_name"> & { broker_entities: { name?: string } | { name?: string }[] | null })[]).map((r) => {
      const b = Array.isArray(r.broker_entities) ? r.broker_entities[0] : r.broker_entities;
      const { broker_entities: _drop, ...rest } = r;
      void _drop;
      return { ...rest, broker_name: b?.name ?? null };
    });
    return { success: true, data: rows };
  } catch (e) {
    return fail(e, "Could not read the sender queue.");
  }
}

export interface BrokerAlias { alias_key: string; raw: string | null; source: string | null; moved: boolean }
export interface BrokerRow {
  id: string; name: string; source: string; is_active: boolean; merged_into: string | null; merged_into_name: string | null;
  note: string | null; listings: number; aliases: BrokerAlias[];
}

export async function listBrokers(): Promise<Result<BrokerRow[]>> {
  try {
    const c = await adminClient();
    const { data, error } = await c.rpc("fn_broker_list");
    if (error) return { success: false, error: error.message };
    return { success: true, data: (data ?? []) as BrokerRow[] };
  } catch (e) {
    return fail(e, "Could not read the broker list.");
  }
}

export interface LinkOutcome { brokerId: string; brokerName: string; created: boolean; rekeyed: number; twins: TwinGroup[]; staged: StagedOutcome }

export async function linkSender(senderKey: string, to: { brokerId?: string | null; newName?: string | null }): Promise<Result<LinkOutcome>> {
  if (!KEY_RE.test(senderKey)) return { success: false, error: "Invalid sender." };
  const brokerId = to.brokerId?.trim() || null;
  const newName = to.newName?.trim() || null;
  if (brokerId && !UUID_RE.test(brokerId)) return { success: false, error: "Invalid broker." };
  if (!brokerId && !newName) return { success: false, error: "Choose a broker or name a new one." };
  if (newName && newName.length > 120) return { success: false, error: "That name is too long." };
  try {
    const { c, actor, who } = await adminWrite();
    const { data, error } = await c.rpc("fn_broker_link_sender", {
      p_sender_key: senderKey, p_broker_id: brokerId, p_new_name: brokerId ? null : newName,
      p_name_alias: brokerId ? null : brokerNameAlias(newName), p_actor: actor,
    });
    if (error) return { success: false, error: plain(error.message) };
    const r = data as { broker_id: string; broker_name: string; broker_created: boolean; listings_rekeyed: number; twins: TwinGroup[]; staged: unknown };
    const staged = await settleStaged(c, r.staged, "sender linked");
    await logAudit(c, { actor: who, action: "queue.sender.link", targetKind: "queue", targetId: senderKey, ok: staged.notRechecked === 0,
      summary: `Linked sender ${senderKey} to ${r.broker_created ? "a new broker" : "a broker"} — ${r.listings_rekeyed} listing(s) re-keyed${staged.rows ? `, ${staged.rows} row(s) of open batches too` : ""}${r.twins.length ? `, ${r.twins.length} now share an identity with another listing` : ""}`,
      detail: { senderKey, brokerId: r.broker_id, created: r.broker_created, rekeyed: r.listings_rekeyed, staged, twins: r.twins.map((t) => t.listings.map((l) => l.ref)) } });
    revalidatePath("/admin/data-sync");
    return { success: true, data: { brokerId: r.broker_id, brokerName: r.broker_name, created: r.broker_created, rekeyed: r.listings_rekeyed, twins: r.twins ?? [], staged } };
  } catch (e) {
    return fail(e, "Could not link the sender.");
  }
}

export async function unlinkSender(senderKey: string): Promise<Result<{ rekeyed: number; staged: StagedOutcome }>> {
  if (!KEY_RE.test(senderKey)) return { success: false, error: "Invalid sender." };
  try {
    const { c, actor, who } = await adminWrite();
    const { data, error } = await c.rpc("fn_broker_unlink_sender", { p_sender_key: senderKey, p_actor: actor });
    if (error) return { success: false, error: plain(error.message) };
    const r = data as { broker_id: string; listings_rekeyed: number; staged: unknown };
    const staged = await settleStaged(c, r.staged, "sender unlinked");
    await logAudit(c, { actor: who, action: "queue.sender.unlink", targetKind: "queue", targetId: senderKey, ok: staged.notRechecked === 0,
      summary: `Unlinked sender ${senderKey} from its broker — ${r.listings_rekeyed} listing(s) returned to the provisional sender${staged.rows ? `, ${staged.rows} row(s) of open batches too` : ""}`, detail: { senderKey, brokerId: r.broker_id, rekeyed: r.listings_rekeyed, staged } });
    revalidatePath("/admin/data-sync");
    return { success: true, data: { rekeyed: r.listings_rekeyed, staged } };
  } catch (e) {
    return fail(e, "Could not unlink the sender.");
  }
}

/** Ignore a pending sender, or bring an ignored one back. A linked sender is unlinked, not ignored. */
export async function setSenderStatus(senderKey: string, status: "ignored" | "pending"): Promise<Result> {
  if (!KEY_RE.test(senderKey)) return { success: false, error: "Invalid sender." };
  if (status !== "ignored" && status !== "pending") return { success: false, error: "Invalid status." };
  try {
    const { c, actor, who } = await adminWrite();
    const { data, error } = await c
      .from("broker_sender_queue")
      .update({ status, resolved_by: actor, resolved_at: new Date().toISOString() })
      .eq("sender_key", senderKey).eq("status", status === "ignored" ? "pending" : "ignored")
      .select("sender_key");
    if (error) return { success: false, error: error.message };
    if (!data?.length) return { success: false, error: status === "ignored" ? "Only a pending sender can be ignored." : "Only an ignored sender can be restored." };
    await logAudit(c, { actor: who, action: status === "ignored" ? "queue.sender.ignore" : "queue.sender.restore", targetKind: "queue", targetId: senderKey,
      summary: status === "ignored" ? `Ignored sender ${senderKey}` : `Returned sender ${senderKey} to the queue` });
    revalidatePath("/admin/data-sync");
    return { success: true };
  } catch (e) {
    return fail(e, "Could not update the queue.");
  }
}

// ── the broker list ──────────────────────────────────────────────────────────
export async function renameBroker(id: string, name: string): Promise<Result> {
  if (!UUID_RE.test(id)) return { success: false, error: "Invalid broker." };
  const clean = name.trim();
  if (!clean) return { success: false, error: "A name is required." };
  if (clean.length > 120) return { success: false, error: "That name is too long." };
  try {
    const { c, actor, who } = await adminWrite();
    const { data, error } = await c.rpc("fn_broker_rename", { p_id: id, p_name: clean, p_name_alias: brokerNameAlias(clean), p_actor: actor });
    if (error) return { success: false, error: plain(error.message) };
    await logAudit(c, { actor: who, action: "queue.broker.rename", targetKind: "broker", targetId: id, summary: "Renamed a broker", detail: { id, ...(data as Record<string, unknown>) } });
    revalidatePath("/admin/data-sync");
    return { success: true };
  } catch (e) {
    return fail(e, "Could not rename the broker.");
  }
}

export async function mergeBrokers(fromId: string, intoId: string): Promise<Result<{ aliases: number; rekeyed: number; twins: TwinGroup[]; staged: StagedOutcome }>> {
  if (!UUID_RE.test(fromId) || !UUID_RE.test(intoId)) return { success: false, error: "Invalid broker." };
  if (fromId === intoId) return { success: false, error: "Choose two different brokers." };
  try {
    const { c, actor, who } = await adminWrite();
    const { data, error } = await c.rpc("fn_broker_merge", { p_from: fromId, p_into: intoId, p_actor: actor });
    if (error) return { success: false, error: plain(error.message) };
    const r = data as { aliases_moved: number; listings_rekeyed: number; twins: TwinGroup[]; staged: unknown };
    const staged = await settleStaged(c, r.staged, "brokers merged");
    await logAudit(c, { actor: who, action: "queue.broker.merge", targetKind: "broker", targetId: fromId, ok: staged.notRechecked === 0,
      summary: `Merged one broker into another — ${r.aliases_moved} alias(es) moved, ${r.listings_rekeyed} listing(s) re-keyed${staged.rows ? `, ${staged.rows} row(s) of open batches too` : ""}${r.twins.length ? `, ${r.twins.length} identities now shared` : ""}`,
      detail: { from: fromId, into: intoId, aliases: r.aliases_moved, rekeyed: r.listings_rekeyed, staged, twins: r.twins.map((t) => t.listings.map((l) => l.ref)) } });
    revalidatePath("/admin/data-sync");
    return { success: true, data: { aliases: r.aliases_moved, rekeyed: r.listings_rekeyed, twins: r.twins ?? [], staged } };
  } catch (e) {
    return fail(e, "Could not merge the brokers.");
  }
}

export async function unmergeBroker(fromId: string): Promise<Result<{ aliases: number; rekeyed: number; staged: StagedOutcome }>> {
  if (!UUID_RE.test(fromId)) return { success: false, error: "Invalid broker." };
  try {
    const { c, actor, who } = await adminWrite();
    const { data, error } = await c.rpc("fn_broker_unmerge", { p_from: fromId, p_actor: actor });
    if (error) return { success: false, error: plain(error.message) };
    const r = data as { aliases_returned: number; listings_rekeyed: number; staged: unknown };
    const staged = await settleStaged(c, r.staged, "broker merge undone");
    await logAudit(c, { actor: who, action: "queue.broker.unmerge", targetKind: "broker", targetId: fromId, ok: staged.notRechecked === 0,
      summary: `Undid a broker merge — ${r.aliases_returned} alias(es) and ${r.listings_rekeyed} listing(s) returned${staged.rows ? `, ${staged.rows} row(s) of open batches too` : ""}`, detail: { from: fromId, aliases: r.aliases_returned, rekeyed: r.listings_rekeyed, staged } });
    revalidatePath("/admin/data-sync");
    return { success: true, data: { aliases: r.aliases_returned, rekeyed: r.listings_rekeyed, staged } };
  } catch (e) {
    return fail(e, "Could not undo the merge.");
  }
}

// ── an unknown commodity name ────────────────────────────────────────────────
export interface CatalogueOption { id: string; name: string; regime: string | null; code: string | null; family: string | null; aliases: string[] }
export interface MappingContext {
  usage: { live: number; open: number; held: number; sampleRefs: string[] };
  catalogue: CatalogueOption[];
  families: string[];
  packing: string[];
}

/** Everything the mapping form shows before saving: who uses the name, and the closed sets to choose from. */
export async function getCommodityMappingContext(queueId: string): Promise<Result<MappingContext>> {
  if (!UUID_RE.test(queueId)) return { success: false, error: "Invalid queue id." };
  try {
    const c = await adminClient();
    const { data: q, error: qErr } = await c.from("commodity_review_queue").select("raw_name").eq("id", queueId).maybeSingle();
    if (qErr) return { success: false, error: qErr.message };
    if (!q) return { success: false, error: "That queue entry no longer exists." };
    const rawName = String((q as { raw_name: string }).raw_name);
    const [usage, cat, fam, pack, held] = await Promise.all([
      c.rpc("fn_commodity_review_usage", { p_raw_name: rawName, p_name_key: commodityNameKey(rawName) }),
      c.from("commodities").select("id, canonical_name, regime, official_code, family, display_aliases").eq("is_active", true).is("merged_into", null).order("canonical_name").limit(2000),
      c.from("classification_families").select("name").order("sort_order"),
      c.from("packing_forms").select("name").order("sort_order"),
      findHeldRows(c, rawName),
    ]);
    const firstErr = usage.error ?? cat.error ?? fam.error ?? pack.error;
    if (firstErr) return { success: false, error: firstErr.message };
    const u = (usage.data ?? {}) as { live?: number; open?: number; sample_refs?: string[] };
    return { success: true, data: {
      usage: { live: Number(u.live ?? 0), open: Number(u.open ?? 0), held: held.length, sampleRefs: u.sample_refs ?? [] },
      catalogue: ((cat.data ?? []) as { id: string; canonical_name: string; regime: string | null; official_code: string | null; family: string | null; display_aliases: string[] | null }[])
        .filter((r) => r.regime && r.regime !== "UNMAPPED")
        .map((r) => ({ id: r.id, name: r.canonical_name, regime: r.regime, code: r.official_code, family: r.family, aliases: r.display_aliases ?? [] })),
      families: ((fam.data ?? []) as { name: string }[]).map((r) => r.name),
      packing: ((pack.data ?? []) as { name: string }[]).map((r) => r.name),
    } };
  } catch (e) {
    return fail(e, "Could not read what uses this name.");
  }
}

export type MapCommodityInput =
  | { mode: "alias"; commodityId: string }
  | { mode: "new"; name: string; family: string; regime: string; code: string; hazardGroup?: string | null; defaultPacking: string; dryCss?: boolean; note?: string | null };

export interface MapOutcome {
  commodityId: string; masterName: string; created: boolean; relinked: number; cargoTypeChanged: number;
  skipped: { ref: string | null; error: string }[]; release: ReleaseOutcome | null; releaseError: string | null;
}

export async function mapCommodity(queueId: string, input: MapCommodityInput): Promise<Result<MapOutcome>> {
  if (!UUID_RE.test(queueId)) return { success: false, error: "Invalid queue id." };
  if (input.mode === "alias" && !UUID_RE.test(input.commodityId ?? "")) return { success: false, error: "Choose the commodity this name belongs to." };
  if (input.mode === "new" && !input.name?.trim()) return { success: false, error: "The new commodity needs a name." };
  try {
    const { c, actor, who } = await adminWrite();
    const { data: q, error: qErr } = await c.from("commodity_review_queue").select("raw_name").eq("id", queueId).maybeSingle();
    if (qErr) return { success: false, error: qErr.message };
    if (!q) return { success: false, error: "That queue entry no longer exists." };
    const rawName = String((q as { raw_name: string }).raw_name);

    if (input.mode === "new") {
      // review gate: commodity mapping — a new catalogue row is a publication, judged strictly and fail-closed
      const gate = await validateRow(c, "commodities", { canonical_name: input.name.trim(), category_label: input.family, is_grain: input.regime === "GRAIN", is_dg: /UN \d{4}/.test(input.code ?? "") }, "review", { id: actor, name: "Manual Review commodity" }, true, { strict: true });
      if (gate.blocked) {
        const why = gate.issues.filter((i) => i.mode === "block").map((i) => `${i.rule_code} — ${i.message}`).join("; ");
        return { success: false, error: `Refused by the data-quality gate: ${why}` };
      }
    }
    const { data, error } = await c.rpc("fn_commodity_review_resolve", {
      p_id: queueId, p_mode: input.mode,
      p_commodity_id: input.mode === "alias" ? input.commodityId : null,
      p_new: input.mode === "new"
        ? { name: input.name.trim(), family: input.family, regime: input.regime, code: input.code?.trim() ?? "", hazard_group: input.hazardGroup ?? "", default_packing: input.defaultPacking, dry_css: input.dryCss === true, note: input.note?.trim() || null }
        : null,
      p_name_key: commodityNameKey(rawName), p_actor: actor,
    });
    if (error) return { success: false, error: plain(error.message) };
    const r = data as { commodity_id: string; master_name: string; commodity_created: boolean; listings_relinked: number; cargo_type_changed: number; skipped: { ref: string | null; error: string }[]; ref_version: number };

    // the rows of open batches held under this name: the mapping stands even if their release fails — it can be
    // run again by re-running the gate on the batch, and the failure is reported, never swallowed
    let release: ReleaseOutcome | null = null, releaseError: string | null = null;
    try { release = await releaseHeldRows(c, rawName, queueId); } catch (e) { releaseError = e instanceof Error ? e.message : "the held rows could not be released"; }

    await logAudit(c, { actor: who, action: "queue.commodity.map", targetKind: "queue", targetId: queueId, ok: !releaseError && r.skipped.length === 0,
      summary: `Mapped "${rawName}" → ${r.master_name} (${r.commodity_created ? "new commodity" : "alias"}) — ${r.listings_relinked} listing(s) relinked, ${r.cargo_type_changed} changed cargo type${release ? `, ${release.released} held row(s) released` : ""}${r.skipped.length ? `, ${r.skipped.length} skipped` : ""}`,
      detail: { input, result: r, release, releaseError } });
    revalidatePath("/admin/data-sync");
    return { success: true, data: { commodityId: r.commodity_id, masterName: r.master_name, created: r.commodity_created, relinked: r.listings_relinked, cargoTypeChanged: r.cargo_type_changed, skipped: r.skipped ?? [], release, releaseError } };
  } catch (e) {
    return fail(e, "Could not map the commodity.");
  }
}

export async function undoCommodityMapping(queueId: string): Promise<Result<{ restored: number; left: number; heldAgain: number; removed: boolean }>> {
  if (!UUID_RE.test(queueId)) return { success: false, error: "Invalid queue id." };
  try {
    const { c, actor, who } = await adminWrite();
    const { data, error } = await c.rpc("fn_commodity_review_undo", { p_id: queueId, p_actor: actor });
    if (error) return { success: false, error: plain(error.message) };
    const r = data as { listings_restored: number; listings_left: number; rows_held_again: number; commodity_removed: boolean };
    await logAudit(c, { actor: who, action: "queue.commodity.unmap", targetKind: "queue", targetId: queueId,
      summary: `Undid a commodity mapping — ${r.listings_restored} listing(s) restored${r.listings_left ? `, ${r.listings_left} left as they are (changed since)` : ""}${r.rows_held_again ? `, ${r.rows_held_again} row(s) of open batches held again` : ""}${r.commodity_removed ? ", the commodity it created removed" : ""}`, detail: r });
    revalidatePath("/admin/data-sync");
    return { success: true, data: { restored: r.listings_restored, left: r.listings_left, heldAgain: Number(r.rows_held_again ?? 0), removed: r.commodity_removed } };
  } catch (e) {
    return fail(e, "Could not undo the mapping.");
  }
}

"use server";

import { revalidatePath } from "next/cache";
import { getSupabaseAdminClient } from "@/lib/supabase/admin";
import { requireAdmin } from "@/lib/admin/require-admin";
import { gateAdminEdit, gateSummary } from "@/lib/dq/admin-gate";

// Admin → Commodities — the fields that are NOT a classification rule.
//
// Since 26 Nov 2026 a commodity's rule (name, aliases, regime, code, group, family, default packing, active) is
// changed only in the rules editor, as a versioned change by the owner or a super admin (rules-actions.ts), and
// a database guard refuses any other writer. What is left here is presentation and reference detail that no
// listing is classified by: where the commodity sits in the picker, its stowage factor, UN number, IMO class
// and a free note. Any seat with Commodities edit access keeps these (owner ruling 4, 25 Nov 2026).
//
// These edits cannot put anything new in front of members, so they are evaluated on the admin channel for the
// record and never refused.

async function actor() {
  const admin = await requireAdmin({ section: "commodities", edit: true });
  return { client: getSupabaseAdminClient(), who: { id: admin.rowId, name: "Admin commodities" } };
}

export interface CommodityDetails {
  sort_order?: number;
  default_sf_m3t?: number | null;
  un_number?: string | null;
  imo_class?: string | null;
  notes?: string | null;
}

const DETAIL_KEYS = ["sort_order", "default_sf_m3t", "un_number", "imo_class", "notes"] as const;

/** Sort order, stowage factor, UN number, IMO class, notes. Nothing a rule reads. */
export async function updateCommodityDetails(id: string, fields: CommodityDetails) {
  const patch: Record<string, unknown> = {};
  for (const k of DETAIL_KEYS) {
    const v = fields[k];
    if (v === undefined) continue;
    if (k === "sort_order") {
      if (typeof v !== "number" || !Number.isInteger(v)) return { success: false, error: "The sort order is a whole number." };
      patch[k] = v;
    } else if (k === "default_sf_m3t") {
      if (v !== null && (typeof v !== "number" || !Number.isFinite(v) || v <= 0)) return { success: false, error: "The stowage factor is a positive number, or empty." };
      patch[k] = v;
    } else {
      patch[k] = typeof v === "string" && v.trim() ? v.trim() : null;
    }
  }
  if (!Object.keys(patch).length) return { success: false, error: "Nothing to change." };
  const { client, who } = await actor();
  // details gate: evaluated for the record, never refused — none of these fields classifies a listing
  const judged = await gateAdminEdit(client, "commodities", id, patch, { ...who, name: "Admin commodities · details" }, { strict: false, what: "commodity" });
  if (!judged.ok) return { success: false, error: judged.error };
  const { error } = await client.from("commodities").update(patch).eq("id", id);
  if (error) return { success: false, error: error.message };
  revalidatePath("/admin/commodities");
  return { success: true, gate: gateSummary(judged.gate) };
}

/** Presentation only — where it sits in the picker. */
export async function updateCommoditySortOrder(id: string, sortOrder: number) {
  return updateCommodityDetails(id, { sort_order: sortOrder });
}

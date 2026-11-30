// Admin → Commodities — the rule form's two pure functions: the form a stored rule opens as, and the patch a
// form amounts to. No React and no server code, so scripts/classification-rules-check.ts runs them as they are.
import type { AdminCommodityRow } from "@/lib/admin/types";
import type { RulePatch } from "@/app/(admin)/admin/commodities/rules-actions";

export interface RuleForm {
  name: string; family: string; regime: string; code: string; group: string; packing: string; dryCss: boolean;
  cargoType: string; refNote: string; active: boolean; aliases: string[];
}

/** The rule fields of a catalogue row — all the form reads. */
export type RuleSource = Pick<AdminCommodityRow, "canonical_name" | "family" | "regime" | "official_code" | "hazard_group" | "default_packing" | "dry_css" | "cargo_type" | "ref_note" | "is_active" | "display_aliases">;

export const formOf = (r: RuleSource | null): RuleForm => ({
  name: r?.canonical_name ?? "", family: r?.family ?? "", regime: r?.regime && r.regime !== "UNMAPPED" ? r.regime : "",
  code: r?.official_code ?? "", group: r?.hazard_group && r.hazard_group !== "-" ? r.hazard_group : "", packing: r?.default_packing ?? "Unverified",
  dryCss: r?.dry_css ?? false, cargoType: r?.cargo_type ?? "Dry Bulk", refNote: r?.ref_note ?? "", active: r?.is_active ?? true,
  aliases: (r?.display_aliases ?? []).map((a) => a.trim()).filter(Boolean),
});

/**
 * Only what differs from the stored rule is sent: a field the reviewer did not touch cannot be changed by
 * accident, and the history names exactly the fields that moved. A new commodity (row = null) sends every field
 * the database requires. A hazard group is sent only under IMSBC, "traded as dry bulk" only under CSS and the
 * dominant cargo type only for a combined cargo — the database derives the rest.
 */
export function patchOf(row: RuleSource | null, f: RuleForm): RulePatch {
  const base = formOf(row), p: RulePatch = {};
  if (!row || f.name.trim() !== base.name) p.canonical_name = f.name.trim();
  if (!row || f.regime !== base.regime) p.regime = f.regime;
  if (!row || f.code.trim() !== base.code) p.official_code = f.code.trim();
  if (f.regime === "IMSBC" && (!row || f.group !== base.group)) p.hazard_group = f.group;
  if (!row || f.family !== base.family) p.family = f.family;
  if (!row || f.packing !== base.packing) p.default_packing = f.packing;
  if (f.regime === "CSS" && (!row || f.dryCss !== base.dryCss)) p.dry_css = f.dryCss;
  if (f.regime === "MULTI-PARCEL" && (!row || f.cargoType !== base.cargoType)) p.cargo_type = f.cargoType;
  if ((f.refNote.trim() || null) !== (base.refNote.trim() || null)) p.ref_note = f.refNote.trim() || null;
  if (JSON.stringify(f.aliases) !== JSON.stringify(base.aliases)) p.display_aliases = f.aliases;
  if (row && f.active !== base.active) p.is_active = f.active;
  return p;
}

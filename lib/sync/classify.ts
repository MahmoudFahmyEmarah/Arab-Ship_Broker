// Classification at staging — the resolver's answer, shown in Review before anything is committed.
//
// The database owns the classification (migration 20261124130000: fn_resolve_cargo_class and the trigger
// trg_cl_q_classify, which enforces it on every write of a cargo listing). Staging asks the SAME function for
// the whole batch and writes its answer onto the raw rows, for two reasons: the reviewer sees what will be
// stored (regime, code, packing, cargo type, family) instead of what the model said, and the staged payload
// then equals the row the trigger produces, so the diff and the data-quality gate judge the real values.
//
// What the model extracted is used only as EVIDENCE: the commodity wording, the packing wording and — in the one
// case the tables cannot decide, packing not stated — the cargo type it read (owner ruling, 25 Nov 2026).
// Nothing here classifies; applyResolved only copies the resolver's fields. A failed call fails the staging:
// writing the model's own cargo type and regime instead is exactly what this replaced.

import type { SupabaseClient } from "@supabase/supabase-js";
import type { RawRow } from "./types";

export interface Resolved {
  matched: boolean;
  commodity_id: string | null;
  master_name: string | null;
  packing: string | null;
  regime: string | null;
  code: string | null;
  hazard_group: string | null;
  cargo_type: string | null;
  family: string | null;
  is_grain: boolean | null;
  css_category: string | null;
  flags: string[];
  ref_version: number | null;
}

const str = (v: unknown): string | null => (typeof v === "string" && v.trim() ? v.trim() : null);

/**
 * The packing a source row states, moved to where the database reads it. The trigger derives packing from the
 * listing's packaging_type (the evidence as written); a workbook that carries the packing in a PACKING column
 * (the vault's column 56) would otherwise commit with no evidence and be re-derived from the default.
 */
export function carryPackingEvidence(raw: RawRow): void {
  if (str(raw["PACKAGING"]) || str(raw["PACKAGING_TYPE"])) return;
  const stated = str(raw["PACKING"]);
  if (stated && stated.toLowerCase() !== "unverified") raw["PACKAGING"] = stated.toLowerCase();
}

/** What the resolver is asked for one raw cargo row (after the commodity and port resolution of staging). */
export function resolverInput(raw: RawRow): { commodity_id: string | null; commodity_name: string | null; packing_evidence: string | null; cargo_type: string | null } {
  return {
    commodity_id: str(raw["COMMODITY_ID"]),
    commodity_name: str(raw["COMMODITY"]) ?? str(raw["COMMODITY_NAME"]),
    packing_evidence: str(raw["PACKAGING"]) ?? str(raw["PACKAGING_TYPE"]),
    cargo_type: str(raw["CARGO_TYPE"]) ?? str(raw["TYPE"]),
  };
}

/**
 * Write the resolver's answer onto a raw cargo row. Pure. On a commodity the catalogue knows, every derived
 * field replaces what the source said; on an unknown one nothing is classified — the row keeps its wording and
 * carries _UNMAPPED, which holds a NEW row out of the commit until the name is mapped (owner ruling, 24 Nov 2026).
 */
export function applyResolved(raw: RawRow, r: Resolved): RawRow {
  raw["PACKING"] = r.packing;
  raw["ASB_REGIME"] = r.regime;
  raw["ASB_CODE"] = r.code;
  raw["HAZARD_GROUP"] = r.hazard_group;
  raw["_RESOLVED"] = true;
  raw["_RESOLVE_FLAGS"] = (r.flags ?? []).join(",");
  if (r.matched) {
    raw["COMMODITY_ID"] = r.commodity_id;
    raw["COMMODITY"] = r.master_name;
    raw["CARGO_TYPE"] = r.cargo_type;
    raw["COMMODITY_CATEGORY"] = r.family;
    raw["CSS_CATEGORY"] = r.css_category;
    raw["_IS_GRAIN"] = r.is_grain === true;
    raw["_UNMAPPED"] = false;
  } else {
    raw["_UNMAPPED"] = true;
  }
  return raw;
}

const CHUNK = 400;

/** Resolve every raw cargo row through the database's resolver, in order. Throws when the resolver cannot be reached. */
export async function resolveCargoRows(supabase: SupabaseClient, rows: RawRow[]): Promise<{ matched: number; unmapped: number; verify: number }> {
  let matched = 0, unmapped = 0, verify = 0;
  for (let i = 0; i < rows.length; i += CHUNK) {
    const part = rows.slice(i, i + CHUNK);
    part.forEach(carryPackingEvidence);
    const { data, error } = await supabase.rpc("fn_resolve_cargo_class_batch", { p_rows: part.map(resolverInput) });
    if (error) throw new Error(`the classification resolver could not be reached (${error.message}) — nothing was staged; is migration 20261124130000 applied?`);
    const out = (data ?? []) as Resolved[];
    if (out.length !== part.length) throw new Error(`the classification resolver answered ${out.length} of ${part.length} rows — nothing was staged`);
    part.forEach((raw, k) => {
      applyResolved(raw, out[k]);
      if (out[k].matched) matched += 1; else unmapped += 1;
      if ((out[k].flags ?? []).some((f) => f === "VERIFY" || f === "VERIFY_PACKING")) verify += 1;
    });
  }
  return { matched, unmapped, verify };
}

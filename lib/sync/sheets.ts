// The sheet registry — the single source of truth mapping each CargoMap
// workbook tab onto a live table: business key, header→column map, and the
// derive/validate rules from the CargoMap reference (Step 4 field extraction).
//
// keyColumn here MUST match fn_sync_key_column() in the Phase 1 migration.

import { LOAD_TERMS } from "@/lib/schemas/cargo";
import { stripVesselNamePrefix, isPlaceholderVesselName } from "@/lib/schemas/vessel";
import { isKnownFlag, normalizeFlag } from "@/lib/geo/flag-states";
import type { Cell, ColumnSpec, Flag, SheetSpec } from "./types";
import { intStrip, locode, num, parseLaycan, str, upper } from "./normalize";

// ── closed vocabularies (mirror the DB enums) ──────────────────────────────
export const ZONES = new Set([
  "B.SEA", "E.MED", "W.MED", "C.MED", "ADRIATIC", "R.SEA", "AG", "A.SEA",
  "WCAF", "ECAF", "NCONT", "CARIB", "F.EAST", "ECI", "Unknown", "ECSA", "WCI", "GLAKES",
]);
export const CARGO_TYPES = new Set(["Dry Bulk", "Break Bulk"]);
export const CARGO_STATUSES = new Set(["IN", "PARTIAL", "OUT", "MONITOR", "CLOSED"]);
export const CARGO_PRIORITIES = new Set(["CRITICAL", "HIGH", "MED", "LOW", "MONITOR", "CLOSED"]);
export const PORT_TYPES = new Set(["Sea Port", "River Port", "Sea/River"]);
export const VESSEL_TYPES = new Set(["Bulk Carrier", "Cargo Ship", "General Cargo", "Other"]);
export const LOAD_TERM_SET = new Set<string>(LOAD_TERMS as readonly string[]);
export const REF_RE = /^(CM|P|OUT)-\d{3,}$/;
// Provisional refs minted for channel cargo that arrived without a broker ref
// (EM- = email, WA- = whatsapp; see lib/sync/email/to-rows.ts). Recognised so
// they don't trip the ref-format warning.
export const PROVISIONAL_REF_RE = /^(EM|WA)-[0-9A-F]{6,}$/;

// DQ-V01: strip the "MV"/"M/V"/"MT"/"M/T" motor-vessel prefix at ingestion so a
// synced name is stored plain (e.g. "M/V MARILOU" → "MARILOU"). No prefix → the
// name is returned unchanged. Empty result falls through to the required check.
function vesselName(v: Cell): Cell {
  const s = str(v);
  if (s == null) return s;
  const stripped = stripVesselNamePrefix(s);
  return stripped === "" ? null : stripped;
}

// cargo_type sometimes arrives lower/space-variant; normalize to the enum label.
function cargoType(v: Cell): Cell {
  const s = str(v);
  if (!s) return null;
  const t = s.toLowerCase();
  if (t.startsWith("dry")) return "Dry Bulk";
  if (t.startsWith("break")) return "Break Bulk";
  return s;
}

// group/cat → imsbc_category_enum. IMSBC rows carry a hazard-group letter
// (A liquefies / B chemical hazard / C inert); grain, break-bulk (CSS) and
// multi-parcel rows aren't IMSBC-classified, so "-"/blank → Non_DG. When a row
// lists more than one group (e.g. Coal "A and B") the most hazardous wins.
function imsbcCategory(label: Cell): string {
  const g = String(label ?? "").trim().toUpperCase();
  if (!g || /^-+$/.test(g)) return "Non_DG";
  if (/\bA\b/.test(g)) return "Cat_A";
  if (/\bB\b/.test(g)) return "Cat_B";
  if (/\bC\b/.test(g)) return "Cat_C";
  return "Non_DG";
}

// cargo priority: the workbook uses "--" for "no priority"; drop it to null.
function priority(v: Cell): Cell {
  const s = upper(v);
  return !s || s === "--" || /^-+$/.test(s) ? null : s;
}

// load terms: the enum is mixed-case ("Liner Terms", "FIOS LSD") — normalise to
// the canonical enum spelling case-insensitively rather than upper-casing.
function loadTerms(v: Cell): Cell {
  const s = str(v);
  if (!s) return null;
  const match = [...LOAD_TERM_SET].find((t) => t.toLowerCase() === s.toLowerCase());
  return match ?? s; // unknown → keep as-is (validate will flag it)
}

// flag: canonical flag-state name when the text is a known register (or one of
// its spellings); unknown text is kept so validate() can flag it for review.
function flagState(v: Cell): Cell {
  const s = str(v);
  if (!s) return null;
  return normalizeFlag(s) ?? s;
}

// port type: normalize casing/spacing variants ("seaport" → "Sea Port").
function portType(v: Cell): Cell {
  const s = str(v);
  if (!s) return null;
  const t = s.toLowerCase().replace(/\s+/g, "");
  if (t === "seaport") return "Sea Port";
  if (t === "riverport") return "River Port";
  if (t === "sea/river" || t === "seariver") return "Sea/River";
  return s;
}

// vessel type: the workbook's two-value model (Cargo Ship / Bulk Carrier);
// legacy General Cargo / MPP normalise to Cargo Ship (per 09_VESSEL_FIELD_SPEC).
function vesselType(v: Cell): Cell {
  const s = str(v);
  if (!s) return null;
  const t = s.toLowerCase();
  if (t.includes("bulk")) return "Bulk Carrier";
  if (t.includes("cargo ship") || t.includes("general") || t.includes("mpp") || t.includes("multi")) return "Cargo Ship";
  return s;
}

export const SHEET_SPECS: SheetSpec[] = [
  // ── 01_CARGO → cargo_listings (key: ref) ──────────────────────────────────
  {
    id: "cargo",
    sheetNames: ["01_CARGO", "CARGO", "cargo"],
    label: "Cargo listings",
    targetTable: "cargo_listings",
    keyColumn: "ref",
    columns: [
      { header: "REF", column: "ref", transform: str },
      { header: "BATCH", aliases: ["BATCH_ID"], column: "batch_id", transform: str },
      { header: "CARGO_TYPE", aliases: ["TYPE"], column: "cargo_type", transform: cargoType, required: true },
      { header: "COMMODITY", aliases: ["COMMODITY_NAME"], column: "commodity_name", transform: str, required: true },
      // Filled by the staging resolver (lib/sync/commodity.ts), not by sources:
      // packaging split out of the raw commodity phrase + the catalog link.
      { header: "PACKAGING", aliases: ["PACKAGING_TYPE"], column: "packaging_type", transform: str },
      { header: "COMMODITY_ID", column: "commodity_id", transform: str },
      { header: "QTY_MIN_MT", aliases: ["QTY_MIN"], column: "qty_min_mt", transform: intStrip, required: true },
      { header: "QTY_MAX_MT", aliases: ["QTY_MAX"], column: "qty_max_mt", transform: intStrip, required: true },
      { header: "STOWAGE_FACTOR", aliases: ["SF"], column: "stowage_factor", transform: num },
      // Sender of the circular (filled by the email/WhatsApp source; the
      // dashboard's poster line shows it when no member owns the listing).
      { header: "SOURCE_CONTACT", column: "source_contact", transform: str },
      { header: "SOURCE_COMPANY", column: "source_company", transform: str },
      { header: "LOAD_LOCODE", aliases: ["LOAD_PORT_LOCODE"], column: "load_port_locode", transform: locode },
      { header: "LOAD_PORT", aliases: ["LOAD_PORT_NAME"], column: "load_port_name", transform: str },
      { header: "LOAD_ZONE", column: "load_zone", transform: upper },
      { header: "LOAD_COUNTRY", column: "load_country", transform: str },
      { header: "DISCH_LOCODE", aliases: ["DISCH_PORT_LOCODE"], column: "disch_port_locode", transform: locode },
      { header: "DISCH_PORT", aliases: ["DISCH_PORT_NAME"], column: "disch_port_name", transform: str },
      { header: "DISCH_ZONE", column: "disch_zone", transform: upper },
      { header: "DISCH_COUNTRY", column: "disch_country", transform: str },
      { header: "LAYCAN_TO", column: "laycan_to", transform: (v) => parseLaycan(v).date },
      { header: "LOAD_RATE", column: "load_rate", transform: str },
      { header: "DISCH_RATE", column: "disch_rate", transform: str },
      { header: "LOAD_TERMS", column: "load_terms", transform: loadTerms },
      { header: "LAYTIME_STRUCTURE", column: "laytime_structure", transform: str },
      { header: "FREIGHT_IDEA", aliases: ["FREIGHT", "FREIGHT_USD_MT"], column: "freight_idea_usd_mt", transform: num },
      { header: "COMMISSION_PCT", aliases: ["COMMISSION"], column: "commission_pct", transform: num },
      { header: "DEMURRAGE_RATE", column: "demurrage_rate", transform: num },
      { header: "DESPATCH", aliases: ["DESPATCH_RATE"], column: "despatch_rate", transform: num },
      { header: "BROKER", column: "broker", transform: str },
      { header: "STATUS", column: "status", transform: upper },
      { header: "PRIORITY", column: "priority", transform: priority },
      { header: "COMMODITY_CATEGORY", column: "commodity_category", transform: str },
      { header: "BATCH_DATE", column: "batch_date", transform: (v) => parseLaycan(v).date },
      { header: "NOTES", column: "notes", transform: str },
      // Secondary load / discharge ports (rotation cargoes).
      { header: "LOAD_PORT_2", column: "load_port_2_name", transform: str },
      { header: "LOAD_LOCODE_2", column: "load_port_2_locode", transform: locode },
      { header: "LOAD_PORT_3", column: "load_port_3_name", transform: str },
      { header: "LOAD_LOCODE_3", column: "load_port_3_locode", transform: locode },
      { header: "LOAD_PORT_4", column: "load_port_4_name", transform: str },
      { header: "LOAD_LOCODE_4", column: "load_port_4_locode", transform: locode },
      { header: "DISCH_PORT_2", column: "disch_port_2_name", transform: str },
      { header: "DISCH_LOCODE_2", column: "disch_port_2_locode", transform: locode },
      { header: "DISCH_PORT_3", column: "disch_port_3_name", transform: str },
      { header: "DISCH_LOCODE_3", column: "disch_port_3_locode", transform: locode },
      { header: "DISCH_PORT_4", column: "disch_port_4_name", transform: str },
      { header: "DISCH_LOCODE_4", column: "disch_port_4_locode", transform: locode },
      // Duplicate control (24 Nov 2026) — filled by staging (lib/sync/dedup.ts), never by a source: the cargo's
      // identity, and for a circular's row its revision and when it was last seen.
      { header: "IDENTITY_KEY", column: "identity_key", transform: str },
      { header: "IDENTITY_NEAR", column: "identity_near", transform: str },
      // ASB_REV_NO, not REV_NO: the vault workbook has its own REV_NO column, and a workbook upload must not
      // overwrite the revision the platform counts (it was mapped by mistake for one day, 24 Nov 2026)
      { header: "ASB_REV_NO", column: "rev_no", transform: intStrip },
      { header: "BROKER_ENTITY_ID", column: "broker_entity_id", transform: str },
      // the alias key the row arrived under — kept beside the broker so a link or a merge can be undone exactly
      { header: "SENDER_KEY", column: "sender_key", transform: str },
      { header: "LAST_SEEN_AT", column: "last_seen_at", transform: str },
      { header: "REFRESHED_AT", column: "refreshed_at", transform: str },
      // Classification (24 Nov 2026) — written onto the raw row by staging from the database's resolver
      // (lib/sync/classify.ts), never taken from a source: the same values the trigger stores at commit.
      { header: "PACKING", column: "packing", transform: str },
      { header: "ASB_REGIME", column: "asb_regime", transform: upper },
      { header: "ASB_CODE", column: "asb_code", transform: str },
      { header: "HAZARD_GROUP", column: "hazard_group", transform: str },
      { header: "CSS_CATEGORY", column: "css_category", transform: str },
    ],
    // Laycan (SPOT/PPT → null + is_spot) and grain flag can't be a 1:1 column map.
    derive(payload, raw) {
      const lc = parseLaycan(raw["LAYCAN_FROM"] ?? null);
      payload["laycan_from"] = lc.date;
      payload["is_spot"] = lc.isSpot;
      if (raw["_RESOLVED"] === true) {
        // resolved by the database: the grain flag is regime = GRAIN, said either way (a bagged grain cargo
        // must be able to LOSE the flag); an unknown commodity keeps whatever the listing has
        if (raw["_UNMAPPED"] !== true) payload["is_grain_cargo"] = raw["_IS_GRAIN"] === true;
        return;
      }
      const regime = upper(raw["ASB_REGIME"] ?? null);
      if (regime === "GRAIN") payload["is_grain_cargo"] = true;
    },
    validate(payload, raw) {
      const f: Flag[] = [];
      const ref = payload["ref"];
      const refStr = ref ? String(ref) : "";
      // Duplicate control: a circular's row either continues a live record, or is a new order — and a new order
      // that looks like another from the same sender is HELD (an error flag keeps it out of the commit) until a
      // reviewer chooses Merge or Keep both in Review (owner ruling, 24 Nov 2026).
      const recirculated = raw["_RECIRCULATED"];
      const dupOf = raw["_DUP_OF"];
      if (typeof dupOf === "string" && dupOf && raw["_DUP_DECISION"] !== "keep")
        f.push({ level: "error", field: "ref", msg: raw["_DUP_KIND"] === "same"
          ? `the same cargo is already listed as ${dupOf} — same broker, ports, commodity and quantity, seen inside the window. Choose Merge or Keep both in Review (DQ-U03)`
          : `possible duplicate of ${dupOf} — same sender, commodity and load port, about the same size and dates. Choose Merge or Keep both in Review (DQ-U03)` });
      else if (typeof dupOf === "string" && dupOf)
        f.push({ level: "info", field: "ref", msg: `kept as a separate order from ${dupOf} by a reviewer` });
      if (typeof recirculated === "string" && recirculated)
        f.push({ level: "info", field: "ref", msg: `recirculated — the same cargo as ${recirculated}, seen again inside the window; the record continues (revision ${payload["rev_no"] ?? "?"})` });
      else if (refStr && PROVISIONAL_REF_RE.test(refStr))
        f.push({ level: "info", field: "ref", msg: "provisional REF minted from email content — confirm or replace before/after commit" });
      else if (refStr && !REF_RE.test(refStr))
        f.push({ level: "warn", field: "ref", msg: `REF "${ref}" isn't CM-/P-/OUT-nnn` });
      const ct = payload["cargo_type"];
      if (ct && !CARGO_TYPES.has(String(ct)))
        f.push({ level: "error", field: "cargo_type", msg: `unknown cargo type "${ct}"` });
      const st = payload["status"];
      if (st && !CARGO_STATUSES.has(String(st)))
        f.push({ level: "error", field: "status", msg: `unknown status "${st}"` });
      const pr = payload["priority"];
      if (pr && !CARGO_PRIORITIES.has(String(pr)))
        f.push({ level: "error", field: "priority", msg: `unknown priority "${pr}"` });
      const lt = payload["load_terms"];
      if (lt && !LOAD_TERM_SET.has(String(lt)))
        f.push({ level: "error", field: "load_terms", msg: `unknown load terms "${lt}"` });
      for (const zf of ["load_zone", "disch_zone"]) {
        const z = payload[zf];
        if (z && !ZONES.has(String(z)))
          f.push({ level: "error", field: zf, msg: `unknown zone "${z}"` });
      }
      const c = payload["commission_pct"];
      if (typeof c === "number" && (c < 0 || c > 10))
        f.push({ level: "error", field: "commission_pct", msg: `commission ${c} out of 0–10` });
      for (const nCol of ["qty_min_mt", "qty_max_mt", "commission_pct", "freight_idea_usd_mt", "stowage_factor"]) {
        if (typeof payload[nCol] === "string")
          f.push({ level: "error", field: nCol, msg: `"${payload[nCol]}" is not a number` });
      }
      // a laycan that is not a date (or names a day that does not exist) is stored as no laycan — say so, so the
      // reviewer corrects it rather than the listing silently losing its window
      for (const [hdr, col] of [["LAYCAN_FROM", "laycan_from"], ["LAYCAN_TO", "laycan_to"]] as const) {
        const cell = raw[hdr] ?? null;
        if (parseLaycan(cell).bad)
          f.push({ level: "warn", field: col, msg: `laycan "${String(cell).trim()}" is not a real date — stored without it; correct it in Review` });
      }
      const regime = upper(raw["ASB_REGIME"] ?? null);
      // what the resolver could not settle (lib/sync/classify.ts) — said in the reviewer's words
      const resolveFlags = String(raw["_RESOLVE_FLAGS"] ?? "").split(",").filter(Boolean);
      if (raw["_UNMAPPED"] === true || regime === "UNMAPPED")
        f.push({ level: "info", field: "asb_regime", msg: "UNMAPPED — the commodity is not in the catalogue; nothing was classified. Map it in Manual Review" });
      if (resolveFlags.includes("VERIFY_PACKING"))
        f.push({ level: "warn", field: "packing", msg: "packing not stated — kept as Break Bulk under CSS-12 because the source says break bulk; state the packing (big bags, bags, pallets…) to settle the code" });
      else if (resolveFlags.includes("PACKING_UNVERIFIED"))
        f.push({ level: "info", field: "packing", msg: "packing not stated and this commodity has no default — Unverified" });
      if (resolveFlags.includes("VERIFY"))
        f.push({ level: "warn", field: "hazard_group", msg: "the IMSBC group depends on the grade — the more hazardous one was taken; verify against the shipper's declaration" });
      if (resolveFlags.includes("MULTI_PARCEL"))
        f.push({ level: "info", field: "cargo_type", msg: "multi-parcel — each parcel is its own cargo line; the cargo type here is the one stated, not derived" });
      return f;
    },
  },

  // ── 04_PORTS → ports (key: locode) ────────────────────────────────────────
  {
    id: "ports",
    sheetNames: ["04_PORTS", "PORTS", "ports"],
    label: "Ports",
    targetTable: "ports",
    keyColumn: "locode",
    columns: [
      { header: "LOCODE", column: "locode", transform: locode, required: true },
      { header: "PORT", aliases: ["TRADE_NAME", "PORT_NAME", "NAME"], column: "trade_name", transform: str, required: true },
      { header: "COUNTRY", column: "country", transform: str, required: true },
      { header: "ZONE", column: "zone", transform: upper, required: true },
      { header: "PORT_TYPE", aliases: ["TYPE"], column: "port_type", transform: portType },
      { header: "NOTES", column: "notes", transform: str },
      { header: "LAT", aliases: ["LATITUDE"], column: "latitude", transform: num },
      { header: "LON", aliases: ["LONGITUDE", "LNG"], column: "longitude", transform: num },
    ],
    validate(payload) {
      const f: Flag[] = [];
      const z = payload["zone"];
      if (z && !ZONES.has(String(z)))
        f.push({ level: "error", field: "zone", msg: `unknown zone "${z}"` });
      const pt = payload["port_type"];
      if (pt && !PORT_TYPES.has(String(pt)))
        f.push({ level: "error", field: "port_type", msg: `unknown port type "${pt}"` });
      const lc = payload["locode"];
      if (lc && !/^[A-Z0-9]{5}$/.test(String(lc)))
        f.push({ level: "warn", field: "locode", msg: `LOCODE "${lc}" isn't 5 chars` });
      return f;
    },
  },

  // ── 02_VESSELS → vessels (key: imo_number) ───────────────────────────────
  {
    id: "vessels",
    sheetNames: ["02_VESSELS", "VESSELS", "vessels"],
    label: "Vessels",
    targetTable: "vessels",
    keyColumn: "imo_number",
    columns: [
      { header: "IMO", aliases: ["IMO_NUMBER"], column: "imo_number", transform: str, required: true },
      { header: "VESSEL_NAME", aliases: ["NAME"], column: "vessel_name", transform: vesselName, required: true },
      { header: "VESSEL_TYPE", aliases: ["TYPE"], column: "vessel_type", transform: vesselType, required: true },
      { header: "DWT", aliases: ["DWT_GRAIN"], column: "dwt_grain", transform: intStrip },
      { header: "DWCC", column: "dwcc", transform: intStrip },
      { header: "DWT_BALE", column: "dwt_bale", transform: intStrip },
      { header: "GRAIN_CBM", column: "grain_cbm", transform: num },
      { header: "FLAG", column: "flag", transform: flagState },
      { header: "BUILT", aliases: ["BUILD_YEAR", "YEAR"], column: "build_year", transform: intStrip },
    ],
    validate(payload) {
      const f: Flag[] = [];
      const imo = payload["imo_number"];
      if (imo && !/^\d{7}$/.test(String(imo)))
        f.push({ level: "warn", field: "imo_number", msg: `IMO "${imo}" isn't 7 digits` });
      // DQ-V03: the flag must be a register in the flag_states table. Unknown
      // text (a class society, a typo, a country that isn't a register) routes
      // the row to Manual Review → Needs fixing, where the dropdown fixes it.
      const fl = payload["flag"];
      if (fl && !isKnownFlag(String(fl)))
        f.push({ level: "error", field: "flag", msg: `"${fl}" is not a known flag state — pick one from the registry` });
      const vt = payload["vessel_type"];
      if (vt && !VESSEL_TYPES.has(String(vt)))
        f.push({ level: "error", field: "vessel_type", msg: `unknown vessel type "${vt}"` });
      // DQ-V02: a TBN ("To Be Nominated") placeholder is not a verifiable vessel.
      // Flag it as an error so it routes to Manual Review (categorised as a vessel
      // row), where a broker supplies the real name before it joins the registry.
      const name = payload["vessel_name"];
      if (name && isPlaceholderVesselName(String(name)))
        f.push({ level: "error", field: "vessel_name", msg: `"${name}" is a TBN/placeholder (To Be Nominated) — needs a real vessel name` });
      return f;
    },
  },

  // ── 03_COMPANIES → organizations (key: name) ─────────────────────────────
  {
    id: "companies",
    sheetNames: ["03_COMPANIES", "COMPANIES", "organizations"],
    label: "Companies",
    targetTable: "organizations",
    keyColumn: "name",
    columns: [
      { header: "NAME", aliases: ["COMPANY", "COMPANY_NAME"], column: "name", transform: str, required: true },
      { header: "IMO", aliases: ["COMPANY_IMO"], column: "imo", transform: str },
      { header: "COUNTRY", column: "country", transform: str },
      { header: "FLEET_TOTAL", column: "fleet_total", transform: intStrip },
      { header: "ADDRESS", column: "address", transform: str },
    ],
  },

  // ── 05_CLASS_MARKET_NAME → commodities (key: canonical_name) ─────────────
  // A market-name → regime resolver dictionary: columns are
  // market_name | regime | code | group/cat | note.
  //
  // NOT APPLIED since 26 Nov 2026. The platform is the source of the classification rules (owner ruling,
  // 24 Nov 2026) and a workbook must not overwrite them: committed as it was mapped below, this sheet wrote
  // the hazard letter into category_label — which holds the commodity FAMILY since the vault sync — and made
  // every CSS commodity Break Bulk, Steel Scrap included. The sheet is still read; what it says differently
  // from the platform is to be queued as proposed changes for the owner (the rules editor), never written.
  {
    id: "commodities",
    sheetNames: ["05_CLASS_MARKET_NAME", "05_CLASS", "COMMODITIES", "commodities"],
    label: "Commodities",
    targetTable: "commodities",
    keyColumn: "canonical_name",
    notApplied: "the platform is the source of the classification rules — this sheet is not written to the catalogue",
    columns: [
      { header: "MARKET_NAME", aliases: ["COMMODITY", "CANONICAL_NAME", "NAME"], column: "canonical_name", transform: str, required: true },
      { header: "GROUP/CAT", aliases: ["CATEGORY", "CATEGORY_LABEL", "GROUP_CAT"], column: "category_label", transform: str },
    ],
    // Regime → the boolean/enum fields the commodities table actually carries.
    derive(payload, raw) {
      const regime = upper(raw["regime"] ?? raw["REGIME"] ?? null);
      if (regime === "GRAIN") payload["is_grain"] = true;
      // commodities.cargo_type and imsbc_category are NOT NULL, but the 05_CLASS
      // sheet has no such columns — both are implied by regime + group letter.
      // regime: CSS = break-bulk/unitised stowage; GRAIN / IMSBC / MULTI-PARCEL
      // are all carried loose in bulk. imsbc_category comes from the group/cat
      // letter (see imsbcCategory), which is already mapped to category_label.
      payload["cargo_type"] = regime === "CSS" ? "Break Bulk" : "Dry Bulk";
      payload["imsbc_category"] = imsbcCategory(payload["category_label"]);
    },
  },
];

const norm = (s: string) => s.trim().toUpperCase();

/** Resolve a workbook tab name to its SheetSpec (case-insensitive). */
export function specForSheetName(name: string): SheetSpec | undefined {
  const n = norm(name);
  return SHEET_SPECS.find((s) => s.sheetNames.some((sn) => norm(sn) === n));
}

export function specById(id: string): SheetSpec | undefined {
  return SHEET_SPECS.find((s) => s.id === id);
}

/** Build a header → ColumnSpec index for one sheet (header + aliases, upper-cased). */
export function headerIndex(spec: SheetSpec): Map<string, ColumnSpec> {
  const m = new Map<string, ColumnSpec>();
  for (const col of spec.columns) {
    m.set(norm(col.header), col);
    for (const a of col.aliases ?? []) m.set(norm(a), col);
  }
  return m;
}

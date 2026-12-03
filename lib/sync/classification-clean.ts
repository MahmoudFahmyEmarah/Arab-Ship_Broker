// What the workbook's classification sheet (05_CLASS_MARKET_NAME) STATES about a name.
//
// The sheet is free text maintained by hand: its columns are market_name | regime | code | group/cat | note,
// and a cell can carry a doubt instead of a value ("DEFAULT→see note", "C (default)", "verify (some B)", "-").
// The one-time sync of 24 Nov 2026 (migration 20261124120000) cleaned those cells by hand into the catalogue's
// closed values. This file is that cleaning as code, so that the SAME workbook uploaded again states exactly
// what the platform holds — and queues nothing — while a cell someone really changed becomes a proposed change
// (owner ruling, 25 Nov 2026: the sheet stays, a rule change from it is reviewed first).
//
// A cell that states nothing is LEFT OUT of the statement: the platform's own value stands and is not proposed
// away. The sheet's note column is never a statement — the platform keeps its own note of why a value is what
// it is. Pure; no database. Covered by scripts/classification-rules-check.ts against the 24 Nov sheet.

export type RuleRegime = "GRAIN" | "IMSBC" | "CSS" | "MULTI-PARCEL";
export const RULE_REGIMES: readonly RuleRegime[] = ["GRAIN", "IMSBC", "CSS", "MULTI-PARCEL"];
export const HAZARD_GROUPS = ["A", "B", "C", "A and B"] as const;

export interface SheetStatement {
  name: string;
  statement: { regime?: string; official_code?: string; hazard_group?: string };
}

const text = (v: unknown): string => (v == null ? "" : String(v)).replace(/\s+/g, " ").trim();

/**
 * A cell that says "nothing here": a dash of any kind, n/a, tbc, a question mark, or a bare "verify" / "unknown" /
 * "see note". Such a cell is not a value — taken as one it would be queued as a proposal that can only be rejected
 * (or, worse, approved).
 */
export function statesNothing(v: unknown): boolean {
  const t = text(v).replace(/^\((.*)\)$/, "$1").trim();
  return t === "" || /^(?:[-–—]+|n\/?a\.?|tb[cda]|\?+|none|nil|unknown|unmapped|verify|to verify|see\b.*)$/i.test(t);
}

/** A cell of the sheet by any of its header spellings, whatever the case ("group/cat", "GROUP_CAT", "Group / Cat"). */
function cell(raw: Record<string, unknown>, ...headers: string[]): string {
  const want = new Set(headers.map((h) => h.toUpperCase().replace(/[^A-Z0-9]/g, "")));
  for (const [k, v] of Object.entries(raw)) {
    if (want.has(k.toUpperCase().replace(/[^A-Z0-9]/g, "")) && text(v) !== "") return text(v);
  }
  return "";
}

/** The regime as the sheet writes it. Null when the cell states none; anything else is returned for the database to judge. */
export function cleanRegime(v: unknown): string | null {
  if (statesNothing(v)) return null;
  return text(v).toUpperCase().replace(/\s*[-_]\s*/g, "-").replace(/^MULTI ?PARCEL$/, "MULTI-PARCEL");
}

/**
 * The code a row states, or null when it states none.
 *   "DEFAULT→GRAIN"       → GRAIN         the default is named
 *   "DEFAULT→see note"    → (nothing)     the sheet defers to prose; the platform's chosen default stands
 *   "-" / "—" / "n/a" / empty → GRAIN under GRAIN, MULTI under MULTI-PARCEL (each has only one code), else nothing
 *   "css-07"              → CSS-07
 */
export function cleanCode(regime: string | null, v: unknown): string | null {
  let t = text(v);
  const dflt = t.match(/^DEFAULT\s*(?:→|->|=>|:)?\s*(.*)$/i);
  if (dflt) t = text(dflt[1]);
  if (statesNothing(t)) return regime === "GRAIN" ? "GRAIN" : regime === "MULTI-PARCEL" ? "MULTI" : null;
  if (/^css-\d{2}$/i.test(t)) return t.toUpperCase();
  return t;
}

/**
 * The IMSBC group a row states, or null. A hazard group exists only under IMSBC, so every other regime states
 * none. The cell is read whole: "C (default)" is C; "A and B", "A/B", "A or B" are A and B; a doubt that names
 * groups ("verify (some B)", "C or B") takes the most hazardous one named, as the one-time sync did; a doubt
 * that names none ("verify", "n/a") states nothing. Only a letter standing alone counts — the "A" of "N/A" and
 * the article "a" are not a group.
 */
export function cleanGroup(regime: string | null, v: unknown): string | null {
  if (regime !== "IMSBC" || statesNothing(v)) return null;
  const t = text(v).replace(/\bn\/a\b/gi, " ");
  // the cell IS a group, whatever its case: "c", "a and b", "A & B"
  if (/^[abc]$/i.test(t)) return t.toUpperCase();
  if (/^a\s*(?:and|&|\/|\+|or|,)\s*b$/i.test(t)) return "A and B";
  // otherwise only capitals standing alone are groups, and a lower-case cell start followed by a qualifier ("c (default)")
  const named = new Set(t.match(/(?<![A-Za-z])[ABC](?![A-Za-z])/g) ?? []);
  const lead = t.match(/^([abc])\s*[(,;:-]/i);
  if (lead) named.add(lead[1].toUpperCase());
  if (named.has("A") && named.has("B")) return "A and B";
  for (const g of ["A", "B", "C"]) if (named.has(g)) return g;
  return null;
}

/** One row of the sheet as a statement about a name; null when the row names nothing or states nothing. */
export function sheetStatement(raw: Record<string, unknown>): SheetStatement | null {
  const name = cell(raw, "MARKET_NAME", "COMMODITY", "CANONICAL_NAME", "NAME");
  if (!name) return null;
  const regime = cleanRegime(cell(raw, "REGIME"));
  const code = cleanCode(regime, cell(raw, "CODE", "OFFICIAL_CODE", "OFFICIAL NAME / CODE"));
  const group = cleanGroup(regime, cell(raw, "GROUP/CAT", "GROUP_OR_CAT", "CATEGORY", "CATEGORY_LABEL", "HAZARD_GROUP", "GROUP"));
  const statement: SheetStatement["statement"] = {};
  if (regime) statement.regime = regime;
  if (code) statement.official_code = code;
  if (group) statement.hazard_group = group;
  return Object.keys(statement).length ? { name, statement } : null;
}

/** Every row of the sheet that states something. A name written twice keeps its LAST row, as a reader of the sheet would. */
export function sheetStatements(rows: Record<string, unknown>[]): { statements: SheetStatement[]; unreadable: number } {
  const byName = new Map<string, SheetStatement>();
  let unreadable = 0;
  for (const r of rows) {
    const s = sheetStatement(r);
    if (!s) { unreadable += 1; continue; }
    byName.delete(s.name.toLowerCase());
    byName.set(s.name.toLowerCase(), s);
  }
  return { statements: [...byName.values()], unreadable };
}

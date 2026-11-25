/**
 * Commodities rules editor (owner rulings, 25 Nov 2026) — no network, no database. Run:
 *   npx tsx scripts/classification-rules-check.ts
 * STAGE A:
 *  - the member picker hides combined ("+") cargoes under their new regime, and the Ledger form knows it
 *  - "-" (the contract's "no hazard group") is not shown as a group
 *  - the workbook's classification sheet is read and reported, never staged as a write
 *  - the DOWN restores the two re-created functions word for word
 */
import { readFileSync } from "node:fs";
import { SHEET_SPECS, specForSheetName } from "@/lib/sync/sheets";
import { ENUMS } from "@/lib/sync/preview";

let pass = 0, fail = 0;
const ok = (c: boolean, label: string) => { if (c) { pass++; console.log(`  ok   ${label}`); } else { fail++; console.error(` FAIL  ${label}`); } };
const read = (p: string) => readFileSync(p, "utf8").replace(/\r\n/g, "\n");
let finished = false;
process.on("beforeExit", () => { if (!finished) { console.error(" FAIL  the check ended before its summary line"); process.exitCode = 1; } });

const MIG = "supabase/migrations/20261126100000_classification_rules_editor.sql";
const DOWN = "supabase/rollback/20261126100000_classification_rules_editor_down.sql";

/** One `CREATE OR REPLACE FUNCTION public.<name>(` … `$$;` block of a migration, as written. */
function fnBlock(sql: string, name: string): string {
  const a = sql.indexOf(`CREATE OR REPLACE FUNCTION public.${name}(`);
  if (a < 0) return "";
  const b = sql.indexOf("$$;", a);
  return b < 0 ? "" : sql.slice(a, b + 3);
}

console.log("A · the member picker and the Ledger readout");
{
  const up = read(MIG), down = read(DOWN);
  const pickerWas = fnBlock(read("supabase/migrations/20260726100000_single_commodity_picker.sql"), "search_commodity_names");
  const classWas = fnBlock(read("supabase/migrations/20260724101000_classification_reference.sql"), "fn_classify_commodity");
  const pickerNow = fnBlock(up, "search_commodity_names"), classNow = fnBlock(up, "fn_classify_commodity");
  ok(pickerWas.length > 500 && classWas.length > 1500, "the two functions are found where they are defined today");
  ok(pickerNow === pickerWas.replace("mn.regime <> 'UNMAPPED'", "mn.regime::text NOT IN ('UNMAPPED', 'MULTI-PARCEL')") && pickerNow !== pickerWas,
    "the picker differs from its current definition in ONE place: it hides MULTI-PARCEL as it hides UNMAPPED");
  ok(classNow === classWas.replace("v_group := r.group_or_cat;", "v_group := nullif(btrim(r.group_or_cat), '-');") && classNow !== classWas,
    "the classifier differs in ONE place: a market name's \"-\" is no hazard group");
  ok(fnBlock(down, "search_commodity_names") === pickerWas && fnBlock(down, "fn_classify_commodity") === classWas,
    "the DOWN restores both functions word for word");
  ok(/asb\.classification_rules_down/.test(down) && /CLASSIFICATION_RULES_DOWN_REFUSED/.test(down), "the DOWN refuses unless the caller says it knows");
  ok(!/\r/.test(readFileSync(MIG, "utf8")) && !/\r/.test(readFileSync(DOWN, "utf8")), "both SQL files are LF only");

  const step = read("components/ledger/cargo/steps/CommodityStep.tsx");
  ok(/const isMulti = \(c: CommodityNameHit\) => c\.regime === "MULTI-PARCEL" \|\| c\.regime === "UNMAPPED";/.test(step), "the Ledger form treats MULTI-PARCEL (and the old UNMAPPED) as a combined cargo");
  ok(/"MULTI-PARCEL": "/.test(step.slice(step.indexOf("const REGIME_LABEL"), step.indexOf("function Classification"))), "and has a label for the regime instead of showing nothing");
  ok(/"UNMAPPED" \| "MULTI-PARCEL"/.test(read("sdk/app/ledger.ts")) && /"UNMAPPED" \| "MULTI-PARCEL"/.test(read("sdk/app/classification.ts")), "the SDK types know the regime");
  ok((ENUMS.regime as readonly string[]).includes("MULTI-PARCEL"), "the Database view's regime list knows it too");
}

console.log("A · the workbook's classification sheet is read, not written");
{
  const spec = specForSheetName("05_CLASS_MARKET_NAME");
  ok(!!spec && spec.id === "commodities" && typeof spec.notApplied === "string" && spec.notApplied.length > 20, "sheet 05 is still recognised, and marked not applied with the reason");
  ok(SHEET_SPECS.filter((s) => s.notApplied).map((s) => s.id).join() === "commodities", "it is the only sheet treated that way (cargo, vessels, ports and companies are staged as before)");
  const stage = read("lib/sync/stage.ts");
  const iSkip = stage.indexOf("if (spec.notApplied) {"), iCounts = stage.indexOf("counts[sheet] = emptyCounts();"), iInsert = stage.indexOf('.from("sync_staged_row").insert(part)');
  ok(iSkip > 0 && iSkip < iCounts && iCounts < iInsert && /notApplied\.push\(\{ sheet, label: spec\.label, rows: rows\.length, reason: spec\.notApplied \}\);\n\s*continue;/.test(stage),
    "staging leaves the sheet before anything of it is counted or inserted");
  ok(/\.\.\.\(notApplied\.length \? \{ notApplied \} : \{\}\)/.test(stage) && /json\.notApplied/.test(read("components/admin/data-sync/DataSyncClient.tsx")),
    "and the result says so, on the screen that uploaded the workbook");
}

finished = true;
console.log(`\n${pass} passed, ${fail} failed`);
if (fail) process.exit(1);

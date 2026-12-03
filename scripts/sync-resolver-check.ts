/**
 * Data Sync · classification at staging (no network, no database). Run:  npx tsx scripts/sync-resolver-check.ts
 * The resolver itself lives in the database and is proven by supabase/tests/classification/
 * resolver_contract_smoke.sql; this checks the staging side around it:
 *  - the resolver's answer replaces what the model said (cargo type, regime, grain flag, family, packing)
 *  - a bagged grain cargo LOSES the grain flag in the payload; an unknown commodity keeps what it had
 *  - a NEW row under an unknown commodity is held; an update of a live listing is not
 *  - a workbook's PACKING column reaches the database as packing evidence
 *  - the model is no longer the source of any category the tables own
 */
import { readFileSync } from "node:fs";
import { applyResolved, carryPackingEvidence, resolveCargoRows, resolverInput, type Resolved } from "@/lib/sync/classify";
import { buildStagedRow, mapRow } from "@/lib/sync/diff";
import { specById } from "@/lib/sync/sheets";
import { heldUnmapped } from "@/lib/sync/stage";
import { recordsToSheets } from "@/lib/sync/email/to-rows";
import type { CargoRecord } from "@/lib/sync/email/types";
import type { RawRow } from "@/lib/sync/types";
import type { SupabaseClient } from "@supabase/supabase-js";

let pass = 0, fail = 0;
const ok = (c: boolean, label: string, extra = "") => { if (c) { pass++; console.log(`  ok   ${label}`); } else { fail++; console.error(` FAIL  ${label}${extra ? ` — ${extra}` : ""}`); } };

const spec = specById("cargo")!;
const emailRow = (over: Partial<CargoRecord> = {}): RawRow => recordsToSheets([{
  cargo_type: "Dry Bulk", commodity: "Grain", packaging: "big bags", qty_min_mt: 3000, qty_max_mt: 3000,
  load_port: "Varna", disch_port: "Mersin", asb_regime: "GRAIN", ...over,
  __src: { from: "desk@firm-a.com", subject: "s", date: "2026-11-24T07:00:00Z", text: "…", msgId: "1" },
}], [])[0].rows[0];
const res = (over: Partial<Resolved> = {}): Resolved => ({
  matched: true, commodity_id: "c-grain", master_name: "Grain", packing: "Big Bags", regime: "CSS", code: "CSS-10",
  hazard_group: "-", cargo_type: "Break Bulk", family: "Grains & Oilseeds", is_grain: false, css_category: "CSS-10",
  flags: [], ref_version: 1, ...over,
});

async function main() {
  console.log("the resolver's answer replaces the model's");
  {
    // the model said Dry Bulk + GRAIN for grain in big bags; the tables say Break Bulk / CSS-10
    const raw = applyResolved(emailRow(), res());
    const s = buildStagedRow(spec, raw, 1, new Map());
    ok(s.payload["cargo_type"] === "Break Bulk" && s.payload["asb_regime"] === "CSS" && s.payload["asb_code"] === "CSS-10", "cargo type, regime and code are the resolver's", JSON.stringify([s.payload["cargo_type"], s.payload["asb_regime"], s.payload["asb_code"]]));
    ok(s.payload["packing"] === "Big Bags" && s.payload["packaging_type"] === "big bags", "packing is the closed form; the evidence as written is kept beside it");
    ok(s.payload["is_grain_cargo"] === false, "bagged grain LOSES the grain flag in the payload (said explicitly, not just omitted)");
    ok(s.payload["commodity_category"] === "Grains & Oilseeds" && s.payload["css_category"] === "CSS-10" && s.payload["hazard_group"] === "-", "family, CSS category and hazard group ride along");
    ok(s.payload["commodity_id"] === "c-grain" && s.payload["commodity_name"] === "Grain", "the row is linked to the catalogue commodity under its master name");
    ok(s.classification === "new" && !s.flags.some((f) => f.level === "error"), "a resolved row stages clean");
  }
  {
    const raw = applyResolved(emailRow({ packaging: "bulk" }), res({ packing: "Bulk", regime: "GRAIN", code: "GRAIN", cargo_type: "Dry Bulk", is_grain: true, css_category: null }));
    const s = buildStagedRow(spec, raw, 1, new Map());
    ok(s.payload["is_grain_cargo"] === true && s.payload["cargo_type"] === "Dry Bulk" && !("css_category" in s.payload), "bulk grain keeps the flag; no CSS category is written");
  }
  {
    // a name merged into another: the listing is staged under the surviving name
    const raw = applyResolved(emailRow({ commodity: "Corn", packaging: "bulk" }), res({ commodity_id: "c-corn-maize", master_name: "Corn (Maize)", packing: "Bulk", regime: "GRAIN", code: "GRAIN", cargo_type: "Dry Bulk", is_grain: true, css_category: null }));
    ok(mapRow(spec, raw).payload["commodity_name"] === "Corn (Maize)", "a merged name is staged under the name that survives");
  }

  console.log("what the resolver could not settle is said to the reviewer");
  {
    const raw = applyResolved(emailRow({ commodity: "Salt", packaging: null, cargo_type: "Break Bulk" }), res({ master_name: "Salt", packing: "Unverified", regime: "CSS", code: "CSS-12", css_category: "CSS-12", family: "Salt & Minerals", flags: ["VERIFY_PACKING", "PACKING_UNVERIFIED"] }));
    const s = buildStagedRow(spec, raw, 1, new Map());
    ok(s.classification === "new" && s.flags.some((f) => f.level === "warn" && f.field === "packing" && /packing not stated/.test(f.msg)), "packing unknown, stated Break Bulk: staged with a warning, not blocked");
  }
  {
    const raw = applyResolved(emailRow({ commodity: "Fertilisers Npk", packaging: "bulk" }), res({ master_name: "Fertilisers Npk", packing: "Bulk", regime: "IMSBC", code: "NPK FERTILIZER", hazard_group: "B", cargo_type: "Dry Bulk", css_category: null, flags: ["VERIFY"] }));
    ok(buildStagedRow(spec, raw, 1, new Map()).flags.some((f) => f.field === "hazard_group" && f.level === "warn"), "a split-group commodity carries the VERIFY warning");
  }

  console.log("unknown commodity");
  {
    const unknown = res({ matched: false, commodity_id: null, master_name: null, regime: null, code: null, hazard_group: null, cargo_type: null, family: null, is_grain: null, css_category: null, packing: "Big Bags", flags: ["UNMAPPED"] });
    const raw = applyResolved(emailRow({ commodity: "Unobtainium Ore", cargo_type: "Break Bulk" }), unknown);
    const s = buildStagedRow(spec, raw, 1, new Map());
    ok(s.payload["commodity_name"] === "Unobtainium Ore" && s.payload["cargo_type"] === "Break Bulk" && !("asb_regime" in s.payload) && !("is_grain_cargo" in s.payload),
      "nothing is classified: the wording and the stated cargo type are kept, no regime, no grain flag");
    ok(s.flags.some((f) => f.field === "asb_regime" && /UNMAPPED/.test(f.msg)), "the row says it is UNMAPPED (and is queued for Manual Review)");
    ok(heldUnmapped(s), "as a NEW row it is held until the name is mapped");
    const upd = buildStagedRow(spec, raw, 1, new Map([[String(s.businessKey), { ref: s.businessKey, commodity_name: "Unobtainium Ore", qty_min_mt: 1 }]]));
    ok(upd.classification === "updated" && !heldUnmapped(upd), "an update of a listing already live is NOT held (those stay live, flagged)");
    ok(!heldUnmapped({ sheet: "vessels", classification: "new", raw }), "only cargo rows are held");
  }

  console.log("evidence");
  {
    const wb: RawRow = { REF: "CM-900", COMMODITY: "Salt", CARGO_TYPE: "Break Bulk", PACKING: "Big Bags", QTY_MIN_MT: 3000, QTY_MAX_MT: 3000 };
    carryPackingEvidence(wb);
    ok(wb["PACKAGING"] === "big bags" && resolverInput(wb).packing_evidence === "big bags", "a workbook's PACKING column becomes the packing evidence the database reads");
    const unv: RawRow = { REF: "CM-901", COMMODITY: "Rice", PACKING: "Unverified" };
    carryPackingEvidence(unv);
    ok(!("PACKAGING" in unv), "the vault's 'Unverified' is not evidence of anything");
    const own: RawRow = { COMMODITY: "Salt", PACKAGING: "bags", PACKING: "Bulk" };
    carryPackingEvidence(own);
    ok(own["PACKAGING"] === "bags", "packing evidence the row already carries is not overwritten");
    ok(resolverInput(emailRow()).commodity_name === "Grain" && resolverInput(emailRow()).cargo_type === "Dry Bulk", "the model's commodity wording and cargo type go in as evidence only");
  }

  console.log("the call to the database");
  {
    const asked: unknown[] = [];
    const fake = (answer: (rows: unknown[]) => { data: unknown; error: { message: string } | null }) =>
      ({ rpc: async (_fn: string, args: { p_rows: unknown[] }) => { asked.push(args.p_rows); return answer(args.p_rows); } }) as unknown as SupabaseClient;
    const rows = [emailRow(), emailRow({ commodity: "Unobtainium Ore" })];
    const out = await resolveCargoRows(fake(() => ({ data: [res(), res({ matched: false, flags: ["UNMAPPED"], regime: null, cargo_type: null })], error: null })), rows);
    ok(out.matched === 1 && out.unmapped === 1 && rows[0]["CARGO_TYPE"] === "Break Bulk" && rows[1]["_UNMAPPED"] === true, "answers are applied to their rows in order");
    const threw = await resolveCargoRows(fake(() => ({ data: null, error: { message: "function does not exist" } })), [emailRow()]).then(() => "", (e: Error) => e.message);
    ok(/could not be reached/.test(threw) && /20261124130000/.test(threw), "an unreachable resolver fails the staging and names the migration — the model's values are never used instead");
    const short = await resolveCargoRows(fake(() => ({ data: [res()], error: null })), [emailRow(), emailRow()]).then(() => "", (e: Error) => e.message);
    ok(/answered 1 of 2/.test(short), "a short answer fails the staging too");
  }

  console.log("staging order");
  {
    const stage = readFileSync("lib/sync/stage.ts", "utf8").replace(/\r\n/g, "\n");
    const iResolve = stage.indexOf("await resolveCargoRows(supabase, rows)");
    const iIdentity = stage.indexOf("await applyCargoIdentity(supabase, spec, rows");
    const iDiff = stage.indexOf("const mappedPayloads = stageRows.map");
    ok(iResolve > 0 && iIdentity > iResolve && iDiff > iIdentity, "commodity → resolver → identity → diff: identity is built on the resolved commodity");
  }

  console.log(`\n${pass} passed, ${fail} failed`);
  if (fail) process.exit(1);
}

let finished = false;
process.on("beforeExit", () => { if (!finished) { console.error("FAIL  the check ended before its summary (an unsettled promise)"); process.exit(1); } });
main().then(() => { finished = true; }, (e) => { console.error(e); process.exit(1); });

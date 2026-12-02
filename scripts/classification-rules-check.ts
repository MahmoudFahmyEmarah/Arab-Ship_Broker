/**
 * Commodities rules editor (owner rulings, 25 Nov 2026) — no network, no database. Run:
 *   npx tsx scripts/classification-rules-check.ts
 * STAGE A:
 *  - the member picker hides combined ("+") cargoes under their new regime, and the Ledger form knows it
 *  - "-" (the contract's "no hazard group") is not shown as a group
 *  - the workbook's classification sheet is read and reported, never staged as a write
 *  - the DOWN restores the two re-created functions word for word
 * STAGE B (the database engine):
 *  - every versioned function is created service-role only and dropped by the DOWN
 *  - the resolver, the Manual Review functions and undo_sync_batch are restored word for word by the DOWN
 *  - the writer marker is raised and lowered the same number of times; the guard reads it and the API role
 *  - the registry of database writers knows the new ones
 * STAGE C (the screens and the capture of proposals):
 *  - the cleaning of the workbook's classification sheet states, for the 24 Nov 2026 sheet, exactly what the
 *    one-time sync stored — so that sheet uploaded again proposes nothing
 *  - staging queues what the sheet says and still writes none of it; the Database view proposes a rule column
 *    and writes only what the database guard leaves free
 *  - only a super admin reaches a rule function, with the public.users id; preview, typed name and the strict
 *    gate come before the write
 *  - a row of an open batch is asked of the resolver again on its evidence, not on the resolver's first answer
 */
import { readFileSync } from "node:fs";
import { SHEET_SPECS, specForSheetName } from "@/lib/sync/sheets";
import { ENUMS, previewTable } from "@/lib/sync/preview";
import { cleanCode, cleanGroup, cleanRegime, sheetStatement, sheetStatements, statesNothing } from "@/lib/sync/classification-clean";
import { describeProposals, splitRulePatch, NO_PROPOSALS } from "@/lib/sync/rule-proposals";
import { evidenceOnly, reclassifiedRow, resolverEvidence } from "@/lib/sync/review";
import { formOf, patchOf, type RuleSource } from "@/components/admin/commodities/rule-form";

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
  const skip = stage.slice(iSkip, iCounts);
  ok(iSkip > 0 && iSkip < iCounts && iCounts < iInsert && /notApplied\.push\(\{ sheet, label: spec\.label, rows: rows\.length, reason: spec\.notApplied \}\);/.test(skip) && /\n\s*continue;\n\s*\}\n\s*$/.test(skip)
    && !/sync_staged_row|\.insert\(|\.update\(|queueRuleProposals/.test(skip),
    "staging leaves the sheet before anything of it is counted or inserted");
  const iStatus = stage.indexOf('.update({ counts, status: gate ? "gated" : "gate_failed" })'), iQueue = stage.indexOf('queueRuleProposals(supabase, sheetStatements(ruleRows).statements, "workbook", { batchId, actor: startedBy })'), iReturn = stage.indexOf("return { batchId, label, counts, totals,");
  ok(iStatus > iInsert && iQueue > iStatus && iReturn > iQueue && /entry\.proposalError = /.test(stage.slice(iQueue, iReturn)) && (stage.match(/queueRuleProposals\(/g) ?? []).length === 1,
    "what the sheet says is handed to the proposal queue only once the batch has staged — and a queue that cannot be reached is reported, it does not undo the staging");
  ok(/\.\.\.\(notApplied\.length \? \{ notApplied \} : \{\}\)/.test(stage) && /json\.notApplied/.test(read("components/admin/data-sync/DataSyncClient.tsx")),
    "and the result says so, on the screen that uploaded the workbook");
}

console.log("B · the engine");
{
  const up = read(MIG), down = read(DOWN);
  /** a lower-case `create or replace function public.<name>(` … terminator block, as written */
  const block = (sql: string, name: string, end: string): string => {
    const a = sql.indexOf(`create or replace function public.${name}(`);
    if (a < 0) return "";
    const b = sql.indexOf(end, a);
    return b < 0 ? "" : sql.slice(a, b + end.length);
  };
  const VERSIONED: [string, string][] = [
    ["fn_commodity_rule_normalise", "public.commodities, jsonb, boolean, boolean"], ["fn_commodity_rule_preview", "uuid, jsonb"],
    ["fn_commodity_rule_apply", "uuid, jsonb, text, integer, uuid, text, uuid"], ["fn_commodity_reresolve", "uuid, text, integer"],
    ["fn_commodity_rule_revert", "uuid, text, uuid"], ["fn_commodity_merge", "uuid, uuid, text, uuid"], ["fn_commodity_unmerge", "uuid, text, uuid"],
    ["fn_market_names_rebuild_for", "uuid[], text[]"], ["fn_classification_proposal_queue", "jsonb, text, uuid, uuid"],
    ["fn_classification_proposal_decide", "uuid, text, jsonb, text, integer, uuid"], ["fn_resolve_cargo_class_core", "public.commodities, text, text, text"],
    ["fn_classification_assert_super_actor", "uuid"], ["fn_cl_stated_cargo_type", "text[], text, integer"], ["fn_commodity_family_ids", "uuid"],
  ];
  const esc = (s: string) => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  for (const [fn, args] of VERSIONED) {
    ok(up.includes(`create or replace function public.${fn}(`)
      && new RegExp(`revoke all on function public\\.${fn}\\(${esc(args)}\\) from public, anon, authenticated;`).test(up)
      && new RegExp(`grant execute on function public\\.${fn}\\(${esc(args)}\\) to service_role;`).test(up)
      && down.includes(`drop function if exists public.${fn}(${args});`),
      `${fn}: created service-role only, dropped by the DOWN`);
  }
  for (const tbl of ["classification_changes", "classification_proposals"])
    ok(new RegExp(`alter table public\\.${tbl} enable row level security;\\nrevoke all on table public\\.${tbl} from public, anon, authenticated;`).test(up) && down.includes(`drop table if exists public.${tbl};`),
      `${tbl}: service-role only, dropped by the DOWN`);

  const res = read("supabase/migrations/20261124130000_classification_resolver.sql");
  const rev = read("supabase/migrations/20261125100000_review_senders_commodities.sql");
  const ser = read("supabase/migrations/20260920110000_sync_commit_serialization.sql");
  ok(block(down, "fn_resolve_cargo_class", "$function$;") === block(res, "fn_resolve_cargo_class", "$function$;") && block(res, "fn_resolve_cargo_class", "$function$;").length > 3000,
    "the DOWN restores the resolver word for word");
  // T2–T5 as they were, with ONE change: "the source says Break Bulk, nothing states the packing" keeps the stated type
  // only where the commodity has no packed default of its own (the listing trigger reads the stored type as stated)
  const WAS = "  if v_packing is null and p_current_cargo_type = 'Break Bulk' and (v_regime in ('IMSBC', 'GRAIN') or c.dry_css) then\n";
  const NOW = "  if v_packing is null and p_current_cargo_type = 'Break Bulk' and (v_regime in ('IMSBC', 'GRAIN') or c.dry_css)\n"
    + "     and coalesce(c.default_packing, 'Unverified') in ('Bulk', 'Unverified') then   -- a packed default answers by itself\n";
  const t2t5 = res.slice(res.indexOf("  -- T2 · packing"), res.indexOf("end;\n$function$;", res.indexOf("  -- T2 · packing")));
  ok(/return public\.fn_resolve_cargo_class_core\(c, p_commodity_name, p_packing_evidence, p_current_cargo_type\);/.test(block(up, "fn_resolve_cargo_class", "$function$;"))
    && t2t5.split(WAS).length === 2 && block(up, "fn_resolve_cargo_class_core", "$function$;").includes(t2t5.replace(WAS, NOW)),
    "the resolver is its own lookup plus the core, and the core is T2–T5 as they were but for one condition (a packed default answers by itself)");
  ok((up.match(/if sqlstate like '40%' or sqlstate = '55P03' then raise; end if;/g) ?? []).length === (up.match(/\n\s+exception when others then\n\s+if sqlstate like/g) ?? []).length
    && (up.match(/if sqlstate like '40%' or sqlstate = '55P03' then raise; end if;/g) ?? []).length >= 5,
    "a deadlock or a lock wait inside a per-listing step fails the whole change — it is never recorded as a listing a gate refused");
  ok(/perform pg_advisory_xact_lock\(hashtext\('asb\.classification\.rules'\)\);/.test(block(up, "fn_commodity_review_resolve", "\n$$;")) && /perform pg_advisory_xact_lock\(hashtext\('asb\.classification\.rules'\)\);/.test(block(up, "fn_commodity_review_undo", "\n$$;")),
    "Manual Review's mapping takes the same lock as the editor: one rule change at a time");
  ok(/revoke all on function public\.fn_classification_writer\(integer\) from public, anon, authenticated, service_role;/.test(up), "the writer marker cannot be raised through the API");
  for (const fn of ["fn_commodity_review_resolve", "fn_commodity_review_undo"])
    ok(block(down, fn, "\n$$;") === block(rev, fn, "\n$$;") && block(rev, fn, "\n$$;").length > 2000 && block(up, fn, "\n$$;") !== block(rev, fn, "\n$$;"),
      `${fn}: re-created for the guard, restored word for word by the DOWN`);
  ok(block(down, "undo_sync_batch", "\n$function$;") === block(ser, "undo_sync_batch", "\n$function$;") && /'catalogue_skipped', v_catalogue/.test(block(up, "undo_sync_batch", "\n$function$;")),
    "undo_sync_batch skips catalogue rows and says how many; the DOWN restores it word for word");

  const raised = (up.match(/perform public\.fn_classification_writer\(1\);/g) ?? []).length, lowered = (up.match(/perform public\.fn_classification_writer\(-1\);/g) ?? []).length;
  ok(raised === 6 && lowered === 6, `the writer marker is raised and lowered the same number of times (${raised} / ${lowered})`);
  for (const fn of ["fn_market_names_rebuild_for", "fn_commodity_rule_apply", "fn_commodity_merge", "fn_commodity_unmerge", "fn_commodity_review_resolve", "fn_commodity_review_undo"]) {
    const body = block(up, fn, fn.startsWith("fn_commodity_review") || fn === "fn_market_names_rebuild_for" ? "\n$$;" : "\n$function$;");
    const iUp = body.indexOf("fn_classification_writer(1)"), iDn = body.lastIndexOf("fn_classification_writer(-1)"), iRet = body.lastIndexOf("\n  return ");
    ok(iUp > 0 && iDn > iUp && iRet > iDn && (body.match(/\n\s*return /g) ?? []).length === 1, `${fn}: raises the marker first, lowers it last, and has one way out`);
  }
  const guard = block(up, "fn_classification_guard", "$function$;");
  ok(/current_setting\('asb\.classification_writer', true\), ''\)::integer, 0\) > 0/.test(guard) && /current_setting\('role', true\), ''\), 'none'\) = 'none'/.test(guard)
    && /\(to_jsonb\(new\) - FREE\) = \(to_jsonb\(old\) - FREE\)/.test(guard) && /errcode = '42501'/.test(guard),
    "the guard lets through a versioned writer, a direct database session and an update of free columns — and nothing else");
  ok(/create trigger trg_commodities_classification_guard\s+before insert or update or delete on public\.commodities/.test(up)
    && /create trigger trg_market_names_classification_guard\s+before insert or update or delete on public\.market_names/.test(up)
    && /drop trigger if exists trg_commodities_classification_guard on public\.commodities;/.test(down) && /drop function if exists public\.fn_classification_guard\(\);/.test(down),
    "it stands on both tables, and the DOWN removes it");
  ok(!/perform set_config\('asb\.classification_writer'/.test(up.replace(block(up, "fn_classification_writer", "\n$$;"), "")), "nothing sets the marker except fn_classification_writer");

  const policy = read("lib/dq/policy.ts");
  for (const fn of ["fn_commodity_rule_apply", "fn_commodity_reresolve", "fn_market_names_rebuild_for", "fn_commodity_merge", "fn_commodity_unmerge"])
    ok(new RegExp(`\\{ fn: "${fn}", gate: "`).test(policy), `${fn}: declared in the registry of database writers`);
  ok(!/\r/.test(readFileSync("supabase/tests/classification/rules_editor_smoke.sql", "utf8")) && /ALL ASSERTIONS PASSED/.test(read("supabase/tests/classification/rules_editor_smoke.sql")), "the suite is LF and ends with the marker the harness looks for");
}

console.log("C · the classification sheet, cleaned as the one-time sync cleaned it");
{
  const sheet = JSON.parse(read("scripts/fixtures/class-market-name-20261124.json")) as [string, string, string, string][];
  // what the sync of 24 Nov stored, read from the migration that stored it
  const ref = new Map<string, { regime: string; code: string; group: string }>();
  const sync = read("supabase/migrations/20261124120000_classification_reference.sql");
  for (const m of sync.matchAll(/^\s*\('((?:[^']|'')+)', '([A-Z-]+)', '((?:[^']|'')*)', '([^']*)', '[^']*', '[^']*', (?:true|false), '[^']*', (?:null|'(?:[^']|'')*')\)[,]?\s*$/gm))
    ref.set(m[1].replace(/''/g, "'"), { regime: m[2], code: m[3].replace(/''/g, "'"), group: m[4] });
  ok(sheet.length === 148 && ref.size === 148 && sheet.every((r) => ref.has(r[0])), `the fixture is the sheet the sync read: ${sheet.length} names, each one in the migration`);

  const { statements, unreadable } = sheetStatements(sheet.map(([name, regime, code, group]) => ({ market_name: name, regime, code, "group/cat": group, note: "a note is never a statement" })));
  ok(statements.length === 148 && unreadable === 0, "every row of the sheet states something");
  const wrong = statements.filter(({ name, statement: st }) => {
    const r = ref.get(name)!;
    return st.regime !== r.regime || (st.official_code !== undefined && st.official_code !== r.code) || (st.hazard_group !== undefined && st.hazard_group !== r.group)
      || (r.regime === "IMSBC") !== (st.hazard_group !== undefined);
  });
  ok(wrong.length === 0, `every statement equals what the platform stored${wrong.length ? ` — NOT: ${wrong.slice(0, 5).map((w) => `${w.name} ${JSON.stringify(w.statement)}`).join("; ")}` : " (the queue itself answered same_as_platform for all 148 on a database, 26 Nov 2026 — not re-run here)"}`);
  const silent = statements.filter((x) => x.statement.official_code === undefined).map((x) => x.name);
  ok(silent.join() === "Fertilisers", `one cell defers to its note and states no code, so the platform's default stands (${silent.join(", ")})`);
  ok(statements.every((x) => Object.keys(x.statement).every((k) => ["regime", "official_code", "hazard_group"].includes(k))), "the note column is never part of a statement");

  ok(cleanCode("GRAIN", "DEFAULT→GRAIN") === "GRAIN" && cleanCode("GRAIN", "DEFAULT->GRAIN") === "GRAIN" && cleanCode("IMSBC", "DEFAULT→see note") === null, "a named default is the code; a default that points at prose is none");
  ok(cleanCode("MULTI-PARCEL", "-") === "MULTI" && cleanCode("GRAIN", "") === "GRAIN" && cleanCode("CSS", "-") === null && cleanCode("IMSBC", null) === null, "\"-\" is the regime's only code where it has only one, and nothing elsewhere");
  ok(cleanCode("CSS", "css-07") === "CSS-07" && cleanCode("IMSBC", "  SEED   CAKE ") === "SEED CAKE", "a code is trimmed; a CSS category is upper-cased");
  ok(cleanGroup("IMSBC", "C (default)") === "C" && cleanGroup("IMSBC", "A and B") === "A and B" && cleanGroup("IMSBC", "a and b") === "A and B" && cleanGroup("IMSBC", "B") === "B", "a group is its closed value, whatever follows it");
  ok(cleanGroup("IMSBC", "verify (some B)") === "B" && cleanGroup("IMSBC", "verify (A or B per grade)") === "A and B" && cleanGroup("IMSBC", "verify a grade") === null && cleanGroup("IMSBC", "-") === null,
    "a doubt takes the most hazardous group it names, and states nothing when it names none");
  ok(cleanGroup("CSS", "C") === null && cleanGroup("GRAIN", "-") === null && cleanGroup(null, "B") === null, "a hazard group exists only under IMSBC");
  ok(cleanRegime(" multi - parcel ") === "MULTI-PARCEL" && cleanRegime("imsbc") === "IMSBC" && cleanRegime("-") === null && cleanRegime("") === null, "a regime is upper-cased; an empty cell states none");
  ok(cleanGroup("IMSBC", "N/A") === null && cleanGroup("IMSBC", "n/a") === null && cleanGroup("IMSBC", "—") === null && cleanGroup("IMSBC", "TBC") === null && cleanGroup("IMSBC", "a grade to verify") === null,
    "\"N/A\", a dash, TBC and the article \"a\" are not a group");
  ok(cleanGroup("IMSBC", "A/B") === "A and B" && cleanGroup("IMSBC", "A & B") === "A and B" && cleanGroup("IMSBC", "A or B") === "A and B" && cleanGroup("IMSBC", "C or B") === "B" && cleanGroup("IMSBC", "c (default)") === "C" && cleanGroup("IMSBC", "b") === "B",
    "the cell is read whole: two groups named are both taken, and of a doubt the most hazardous");
  ok(cleanCode("IMSBC", "—") === null && cleanCode("CSS", "N/A") === null && cleanCode("IMSBC", "TBC") === null && cleanCode("IMSBC", "DEFAULT (see note)") === null && cleanCode("GRAIN", "–") === "GRAIN" && cleanCode("IMSBC", "DEFAULT: COAL") === "COAL",
    "a code cell that says \"nothing here\" in any of its spellings states no code");
  ok(cleanRegime("—") === null && cleanRegime("n/a") === null && cleanRegime("UNMAPPED") === null && cleanRegime("multi_parcel") === "MULTI-PARCEL" && statesNothing("(tbc)") && statesNothing(" ? ") && !statesNothing("SEED CAKE") && !statesNothing("C"),
    "nor a regime; UNMAPPED is the absence of a rule, not one");
  ok(sheetStatement({ market_name: "Zeolite", regime: "—", code: "N/A", "group/cat": "?" }) === null && JSON.stringify(sheetStatement({ market_name: "Zeolite", regime: "IMSBC", code: "TBC", "group/cat": "verify" })?.statement) === JSON.stringify({ regime: "IMSBC" }),
    "a row of placeholders states nothing; a row with a regime and placeholders states the regime only");
  ok(sheetStatement({ MARKET_NAME: "Sugar", Regime: "imsbc", CODE: "sugar", "Group / Cat": "c" })?.statement.hazard_group === "C" && sheetStatement({ market_name: "  ", regime: "CSS" }) === null && sheetStatement({ market_name: "Sugar", note: "only a note" }) === null,
    "a row is read by its headers whatever their case; a row with no name, or with nothing but a note, states nothing");
  const twice = sheetStatements([{ market_name: "Sugar", regime: "CSS", code: "CSS-12" }, { market_name: "sugar", regime: "IMSBC", code: "SUGAR", "group/cat": "C" }]).statements;
  ok(twice.length === 1 && twice[0].statement.regime === "IMSBC", "a name written twice keeps its last row");

  const sp = splitRulePatch({ code: "official_code", group_or_cat: "hazard_group" }, { code: "COAL", group_or_cat: "B", note: "x" });
  ok(JSON.stringify(sp) === JSON.stringify({ rule: { official_code: "COAL", hazard_group: "B" }, rest: { note: "x" } }) && JSON.stringify(splitRulePatch(undefined, { a: 1 })) === JSON.stringify({ rule: {}, rest: { a: 1 } }),
    "a Database-view patch splits into what is a rule (under the rule field's name) and what is not");
  ok(/^3 rule differences queued for review in Admin → Commodities → Proposed changes \(2 already waiting · 1 decided before, not asked again\)$/.test(describeProposals({ ...NO_PROPOSALS, queued: 3, already_waiting: 2, already_decided: 1, same_as_platform: 140 }))
    && describeProposals({ ...NO_PROPOSALS, same_as_platform: 148 }) === "No rule difference from the platform" && /^1 rule difference queued/.test(describeProposals({ ...NO_PROPOSALS, queued: 1 })),
    "the upload screen says what the queue did, in one sentence");
  ok(/describeProposals\(s\.proposals\)/.test(read("components/admin/data-sync/DataSyncClient.tsx")) && /s\.proposalError/.test(read("components/admin/data-sync/DataSyncClient.tsx")), "and shows it, with the failure when the queue could not be reached");
}

console.log("C · the Database view proposes a rule, and writes only what the guard leaves free");
{
  const up = read(MIG);
  const free = (up.match(/FREE constant text\[\] := array\[([^\]]+)\]/)?.[1] ?? "").split(",").map((x) => x.trim().replace(/'/g, ""));
  const com = previewTable("commodities")!, mn = previewTable("market_names")!;
  ok(free.includes("sort_order") && free.includes("default_sf_m3t") && !free.includes("is_active"), "the guard's list of free columns is read from the migration");
  ok(["regime", "official_code", "hazard_group", "family", "default_packing", "dry_css", "is_active", "display_aliases", "ref_note"].every((k) => com.proposes?.[k] === k), "commodities: the nine rule fields are proposed");
  const written = com.columns.filter((c) => c.editable !== false && !com.proposes?.[c.col]).map((c) => c.col);
  ok(written.length > 0 && written.every((c) => free.includes(c)), `commodities: every column still written from the grid is one the guard leaves free (${written.join(", ")})`);
  ok(com.columns.filter((c) => ["cargo_type", "is_grain", "is_dg", "canonical_name"].includes(c.col)).every((c) => c.editable === false) && !com.columns.some((c) => ["category_label", "imsbc_category"].includes(c.col)),
    "commodities: the columns derived from the rule are shown read-only, and the two overwritten by the old sheet mapping are gone from the grid");
  ok(mn.columns.every((c) => c.editable === false || !!mn.proposes?.[c.col]) && mn.proposes?.["code"] === "official_code" && mn.proposes?.["group_or_cat"] === "hazard_group",
    "market_names: nothing is written — a column is either proposed (under the rule field it states) or read-only");
  ok(com.deletable === false && mn.deletable === false && !(ENUMS.ruleRegime as readonly string[]).includes("UNMAPPED"), "neither table deletes from the grid, and UNMAPPED is not a regime a rule can state");

  const act = read("app/(admin)/admin/data-sync/actions.ts");
  const fn = (name: string) => { const a = act.indexOf(`export async function ${name}(`); return act.slice(a, act.indexOf("\nexport ", a + 10)); };
  ok((act.match(/ruleSplit\(t, pickEditable\(t, patch\)\)/g) ?? []).length === 2 && /ruleSplit\(t, pickEditable/.test(fn("editRecord")) && /ruleSplit\(t, pickEditable/.test(fn("bulkEditRecords")), "edit and bulk edit split every patch before anything is written");
  const ed = fn("editRecord"), ins = fn("insertRecord"), bulk = fn("bulkEditRecords");
  ok(ed.indexOf("ruleStatementError(c, t, key, rule)") > 0 && ed.indexOf("ruleStatementError(c, t, key, rule)") < ed.indexOf('rpc("edit_live_record"') && ed.indexOf('rpc("edit_live_record"') < ed.indexOf('queueRuleProposals(c, [{ name: key, statement: rule }], "database-view"'),
    "an edit: an impossible rule is refused before anything is written; the free fields are written; the rule is queued");
  ok(ins.indexOf("if (t.proposes) {") > 0 && ins.indexOf("if (t.proposes) {") < ins.indexOf('rpc("insert_live_record"') && /return \{ success: true, data: \{ auditId: null, key, proposed, unsaid \} \};/.test(ins.slice(0, ins.indexOf('rpc("insert_live_record"'))),
    "a new name of the catalogue is proposed and the insert is never reached");
  ok(bulk.indexOf("queueRuleProposals(c, keys.map(") > 0 && bulk.indexOf("queueRuleProposals(c, keys.map(") < bulk.indexOf('rpc("bulk_update_live_records"'), "a bulk edit of a rule column proposes it for each selected name");
  for (const name of ["deleteRecord", "bulkDeleteRecords"]) {
    const d = fn(name);
    ok(d.indexOf("if (t.deletable === false) return { success: false, error: NOT_DELETED_HERE };") > 0 && d.indexOf("t.deletable === false") < d.indexOf("adminWrite()"), `${name}: refused for the catalogue before the database is reached`);
  }
  ok(/CLASSIFICATION_GUARD/.test(act.slice(act.indexOf("function friendlyDbError"), act.indexOf("ruleSplit("))), "an undo that would write a rule back is refused by the guard, and the refusal is said in words");
  const grid = read("components/admin/data-sync/PreviewView.tsx");
  ok(/t\.proposes\?\.\[c\.col\] \? " ◦" : ""/.test(grid) && (grid.match(/t\.deletable !== false &&/g) ?? []).length === 2 && (grid.match(/describeProposals\(r\.data\.proposed\)/g) ?? []).length === 3,
    "the grid marks the rule columns, offers no delete on the catalogue, and says what the queue did after an edit, an add and a bulk edit");
  const rs = act.slice(act.indexOf("function ruleSplit("), act.indexOf("async function ruleStatementError("));
  ok(/unsaid\.push\(/.test(rs) && (rs.match(/unsaid\.push\(/g) ?? []).length === 3 && /if \(k === "display_aliases"\) \{ if \(v === null\) s\.rule\[k\] = \[\]; continue; \}/.test(rs) && !/k !== "ref_note"/.test(rs),
    "an emptied rule cell states nothing: it is taken out of the statement AND said (\"-\" as a group, a cleared note, an emptied field) — \"no aliases\" alone is a statement");
  ok(/unsaid\.length \? `Nothing to propose: \$\{unsaid\.join\("; "\)\}\.` : "Nothing to save\."/.test(ed) && /return \{ success: true, data: \{ auditId, proposed, unsaid \} \};/.test(ed) && (grid.match(/r\.data\.unsaid\.length/g) ?? []).length === 2,
    "and the grid says so instead of \"Nothing to save\"");
  const rse = act.slice(act.indexOf("async function ruleStatementError("), act.indexOf("const NOT_DELETED_HERE"));
  ok(/\.from\("commodities"\)\.select\("merged_into"\)\.eq\("canonical_name", name\)/.test(rse) && rse.indexOf("merged_into") < rse.indexOf('rpc("fn_commodity_by_name"') && /ruleStatementError\(c, t, key, rule\)/.test(ed) && /ruleStatementError\(c, t, key, rule\)/.test(ins),
    "the grid row of a commodity merged into another is refused: a proposal about its name would change the commodity that stayed");
  ok(/try \{ proposed = await queueRuleProposals\(/.test(ed) && /The other fields of \$\{key\} were saved, but the/.test(ed), "an edit whose free fields were written and whose rule could not be queued says exactly that");
  ok(/if \(Object\.keys\(clean\)\.length === 0\) return \{ success: true, data: \{ updated: 0, groupId: null, proposed \} \};/.test(bulk) && /return \{ success: true, data: \{ updated: d\.updated, groupId: d\.group_id, proposed \} \};/.test(bulk),
    "a bulk patch that holds a rule column and a free one proposes the first and writes the second");
  ok(/is set on the commodity once it exists/.test(ins), "a new name's non-rule fields are said to be left out of the proposal");
  ok(/const isRule = i\.table_name === "market_names"/.test(read("components/admin/data-quality/IssueDrawer.tsx")) && (read("components/admin/data-quality/IssueDrawer.tsx").match(/\|\| isRule\}/g) ?? []).length === 2,
    "Data Quality offers no fix of a rule field and points to the editor");
}

console.log("C · the editor: who may change a rule, and in what order");
{
  const ra = read("app/(admin)/admin/commodities/rules-actions.ts");
  const fn = (name: string) => { const a = ra.indexOf(`export async function ${name}(`); return ra.slice(a, ra.indexOf("\nexport ", a + 10) > 0 ? ra.indexOf("\nexport ", a + 10) : ra.length); };
  ok(/^"use server";/.test(ra) && /if \(u\.tier !== "super"\) throw new Error\(/.test(ra) && /requireAdmin\(\{ section: "commodities", edit: true \}\)/.test(ra) && /actor: u\.rowId/.test(ra) && !/supabaseUserId/.test(ra),
    "a rule writer is a super admin with Commodities edit access, and the database is given the public.users id it asserts");
  for (const name of ["applyRule", "revertRuleChange", "mergeCommodities", "decideProposal"]) {
    const b = fn(name);
    ok(/await ruleWriter\(\)/.test(b) && !/await reader\(\)/.test(b) && /needsName: \{ name, listings: /.test(b) && /await settle\(c, r, "/.test(b) && /await logAudit\(c, \{/.test(b) && /refresh\(\);/.test(b),
      `${name}: super admins only, a typed-name refusal, open batches settled, audited`);
  }
  ok(/await ruleWriter\(\)/.test(fn("reclassifyOpenBatches")) && /findStagedRowsOf\(c, /.test(fn("reclassifyOpenBatches")) && /await logAudit\(c, \{/.test(fn("reclassifyOpenBatches")), "reclassifyOpenBatches: super admins only, on the rows that carry the commodity now, audited");
  for (const name of ["previewRule", "previewRevert", "listRuleHistory", "listProposals", "countPendingProposals", "countCommodityListings"])
    ok(/await reader\(\)/.test(fn(name)) && !/ruleWriter/.test(fn(name)), `${name}: read by any seat with Commodities access`);
  // a revert is confirmed on what it will touch TODAY, not on what the change did when it was made
  const rr = ra.slice(ra.indexOf("async function readRevert("), ra.indexOf("export async function previewRevert("));
  ok(/readPreview\(c, row\.commodity_id, row\.before \?\? \{\}\)/.test(rr) && /p\.raw\.listings\?\.differs/.test(rr) && /Number\(p\.raw\.newly_matching \?\? 0\)/.test(rr) && /if \(row\.kind === "merge"\) return/.test(rr),
    "a revert is previewed against today's listings: every listing not at what the restored rule says, plus the ones it would link");
  const rv = fn("revertRuleChange");
  const rorder = ["readRevert(c, changeId)", "row.affected > TYPED_ABOVE", "gateRule(c, row.raw.row", 'rpc("fn_commodity_rule_revert"'].map((x) => rv.indexOf(x));
  ok(rorder.every((x) => x > 0) && rorder.every((x, i) => i === 0 || x > rorder[i - 1]) && !/listings_changed/.test(rv),
    "a revert: previewed, the name typed above the threshold on that count, the restored rule judged by the strict gate, then written");
  const hist = read("components/admin/commodities/HistoryTab.tsx");
  ok(/const r = await previewRevert\(h\.id\);/.test(hist) && /<PreviewPanel p=\{ahead\.preview\} revert \/>/.test(hist) && /\{ahead && !ahead\.preview\?\.gate\?\.blocked && \(/.test(hist),
    "the History tab shows that preview before the Revert button, and offers no button until it has it");
  // the proposal that is approved is the one that was previewed
  const pt = ra.slice(ra.indexOf("async function proposalTarget("), ra.indexOf("export async function countPendingProposals("));
  ok(/return \(data as string \| null\) \?\? proposedAgainst \?\? null;/.test(pt) && /if \(error\) return \{ error:/.test(pt)
    && /proposalTarget\(c, prop\.name, prop\.commodity_id\)/.test(fn("decideProposal")) && /proposalTarget\(c, r\.name, r\.commodity_id\)/.test(fn("listProposals"))
    && /v_cid\s+:= coalesce\(public\.fn_commodity_by_name\(pr\.name\), pr\.commodity_id\);/.test(read(MIG)),
    "a proposal's target is chosen as the database chooses it (the name today, else the commodity it was proposed against) — in the list, in the preview and in the approval; a failed lookup is an error, not \"a new name\"");
  const st = ra.slice(ra.indexOf("async function settle("), ra.indexOf("const wentWell ="));
  ok((st.match(/\btry \{/g) ?? []).length === 2 && /staged\.failed = refs\.length;/.test(st) && /staged\.error \?\?= /.test(st) && /o\.staged\.failed === 0/.test(ra.slice(ra.indexOf("const wentWell ="), ra.indexOf("const outcome =")))
    && (ra.match(/ok: wentWell\(o\)/g) ?? []).length === 3 && /ok: !o \|\| wentWell\(o\)/.test(ra),
    "after a change, a failure over the rows of open batches does not hide the release of held rows (nor the reverse), and the audit row says the change did not go clean");
  ok(/if \(r\.kind === "merge"\) return null;/.test(fn("listRuleHistory")), "a merge is offered its undo whatever was edited since (the database decides)");
  const ap = fn("applyRule");
  const order = ["readPreview(c, input.id, clean)", "affected > TYPED_ABOVE", "gateRule(c, p.raw.row", 'rpc("fn_commodity_rule_apply"'].map((x) => ap.indexOf(x));
  ok(order.every((x) => x > 0) && order.every((x, i) => i === 0 || x > order[i - 1]), "a change is previewed, confirmed by name above the threshold and judged by the strict gate before it is written");
  ok(/const TYPED_ABOVE = 25;/.test(ra) && /p_expected_rev: input\.expectedRev/.test(ap) && /if \(gate\.blocked\) return \{ success: false/.test(ap), "the threshold is 25 listings; a stale edit and a rule data quality refuses are not written");
  const dp = fn("decideProposal");
  ok(dp.indexOf("gateRule(c, p.raw.row") > 0 && dp.indexOf("gateRule(c, p.raw.row") < dp.indexOf('rpc("fn_classification_proposal_decide"') && /input\.decision === "approve"/.test(dp), "an approval passes the same preview and gate; a rejection needs neither");
  ok(!/\.from\("(commodities|market_names|cargo_listings)"\)\s*\.(insert|update|upsert|delete)\(/.test(ra), "the editor writes the catalogue through the versioned functions only");
  ok(/reclassifyStagedRows\(c, refs, actor\)/.test(ra) && /releaseHeldRows\(c, name, r\.change_id\)/.test(ra) && /staged\.error = /.test(ra), "after a change the rows of open batches are re-classified, held rows of an added name released under the change — and a failure there is reported");

  const de = read("app/(admin)/admin/commodities/actions.ts");
  const free = (read(MIG).match(/FREE constant text\[\] := array\[([^\]]+)\]/)?.[1] ?? "").split(",").map((x) => x.trim().replace(/'/g, ""));
  const keys = (de.match(/const DETAIL_KEYS = \[([^\]]+)\]/)?.[1] ?? "").split(",").map((x) => x.trim().replace(/"/g, ""));
  ok(keys.length === 5 && keys.every((k) => free.includes(k)) && !/is_active|canonical_name|display_aliases|\.insert\(/.test(de) && /id: admin\.rowId/.test(de),
    `the old actions keep five fields, all free of the guard (${keys.join(", ")}), and no longer create, rename or activate`);
  ok(!/\bCommodityRow\b|CreateCommodityForm/.test(read("app/(admin)/admin/commodities/page.tsx")) && /canEditRules=\{admin\.tier === "super"\}/.test(read("app/(admin)/admin/commodities/page.tsx")), "the page shows the editor, and tells it who may change a rule");
  for (const f of ["CommoditiesConsole.tsx", "RuleDrawer.tsx", "HistoryTab.tsx", "ProposalsView.tsx", "shared.tsx", "rule-form.ts"])
    ok(!/#[0-9a-fA-F]{3,8}\b/.test(read(`components/admin/commodities/${f}`).replace(/&#?\w+;/g, "")), `components/admin/commodities/${f}: colours come from the design tokens, no raw hex`);
  const drawer = read("components/admin/commodities/RuleDrawer.tsx");
  ok(/disabled=\{!editable\}/.test(drawer) && /const editable = canEditRules && !merged;/.test(drawer) && /previewRule\(row\?\.id \?\? null, patch\)/.test(drawer) && /expectedRev: row\?\.rule_rev \?\? null/.test(drawer)
    && /const current = preview && preview\.key === key \? preview\.data : null;/.test(drawer),
    "the drawer is read-only for other seats, saves only what was previewed, and sends the revision it read");
  ok(/code: "MULTI" \}/.test(read("components/admin/data-sync/CommodityMapModal.tsx")) && /code: "MULTI" \}/.test(read("components/admin/commodities/shared.tsx")), "a combined cargo is offered the catalogue's code (MULTI) in both forms");
}

console.log("C · the form sends only what changed");
{
  const sugar: RuleSource = { canonical_name: "Sugar", family: "Sugar", regime: "CSS", official_code: "CSS-12", hazard_group: "-", default_packing: "Unverified", dry_css: false, cargo_type: "Break Bulk", ref_note: null, is_active: true, display_aliases: ["Raw Sugar", " "] };
  const f = formOf(sugar);
  ok(JSON.stringify(patchOf(sugar, f)) === "{}" && f.group === "" && f.aliases.join() === "Raw Sugar", "a form nobody touched is no change (and \"-\" is not shown as a group)");
  ok(JSON.stringify(patchOf(sugar, { ...f, packing: "Bagged" })) === JSON.stringify({ default_packing: "Bagged" }), "one field changed is one field sent");
  ok(JSON.stringify(patchOf(sugar, { ...f, regime: "IMSBC", code: "SUGAR", group: "C" })) === JSON.stringify({ regime: "IMSBC", official_code: "SUGAR", hazard_group: "C" }), "a regime change carries its code and, under IMSBC, its group");
  ok(JSON.stringify(patchOf(sugar, { ...f, dryCss: true })) === JSON.stringify({ dry_css: true }) && patchOf(sugar, { ...f, regime: "GRAIN", code: "GRAIN", dryCss: true }).dry_css === undefined,
    "\"traded as dry bulk\" is sent only under CSS");
  ok(JSON.stringify(patchOf(sugar, { ...f, aliases: [...f.aliases, "Sugar ICUMSA 45"] })) === JSON.stringify({ display_aliases: ["Raw Sugar", "Sugar ICUMSA 45"] }), "the aliases are sent as the whole list");
  ok(JSON.stringify(patchOf(sugar, { ...f, active: false })) === JSON.stringify({ is_active: false }) && JSON.stringify(patchOf(sugar, { ...f, refNote: " ruling " })) === JSON.stringify({ ref_note: "ruling" }), "retiring and the reference note are their own fields");
  const fresh = patchOf(null, { ...formOf(null), name: " Lupins ", family: "Grains & Oilseeds", regime: "GRAIN", code: "GRAIN", packing: "Bulk" });
  ok(fresh.canonical_name === "Lupins" && fresh.regime === "GRAIN" && fresh.official_code === "GRAIN" && fresh.family === "Grains & Oilseeds" && fresh.default_packing === "Bulk" && fresh.is_active === undefined && fresh.hazard_group === undefined,
    "a new commodity sends every field the database requires, and none it derives");
}

console.log("C · a row of an open batch is asked again on its evidence");
{
  const resolved = { REF: "ZZ-1", COMMODITY: "Sugar", COMMODITY_ID: "c1", TYPE: "BB", CARGO_TYPE: "Break Bulk", PACKING: "Bagged", PACKAGING: "in bags", CSS_CATEGORY: "CSS-12", _RESOLVED: true, _RESOLVE_FLAGS: "", _UNMAPPED: false };
  const e1 = evidenceOnly(resolved);
  ok(e1["CARGO_TYPE"] === undefined && e1["TYPE"] === undefined && e1["PACKING"] === undefined && e1["PACKAGING"] === "in bags" && resolved.CARGO_TYPE === "Break Bulk", "the resolver's own cargo type and packing are not fed back to it; the packing the source wrote is; the row is not mutated");
  const e2 = evidenceOnly({ ...resolved, _RESOLVE_FLAGS: "VERIFY,VERIFY_PACKING" });
  ok(e2["CARGO_TYPE"] === "Break Bulk" && e2["PACKING"] === undefined, "a cargo type the resolver had KEPT from the source (packing not stated) is still evidence");
  ok(evidenceOnly({ COMMODITY: "Sugar", CARGO_TYPE: "Dry Bulk", PACKING: "Bulk" })["CARGO_TYPE"] === "Dry Bulk" && evidenceOnly({ COMMODITY: "Sugar", PACKING: "Bulk" })["PACKING"] === "Bulk", "a row the resolver never answered is left as its source wrote it");

  // the PAYLOAD is what the reviewer sees and edits: the question is asked on it
  const before = { ref: "ZZ-1", commodity_id: "c1", commodity_name: "Sugar", cargo_type: "Break Bulk", packaging_type: "in bags", css_category: "CSS-12", quantity_min: 5000, identity_key: "v1|a|b|C:c1|d:x|5000|5000" };
  const q1 = resolverEvidence(before, resolved);
  ok(q1["COMMODITY_ID"] === "c1" && q1["PACKAGING"] === "in bags" && q1["CARGO_TYPE"] === undefined && q1["PACKING"] === undefined, "an untouched row is asked with its commodity and its packing wording, and no cargo type of the resolver's own");
  const q2 = resolverEvidence({ ...before, cargo_type: "Dry Bulk" }, resolved);
  ok(q2["CARGO_TYPE"] === "Dry Bulk", "a cargo type the reviewer set by hand (the payload no longer says what the resolver answered) is evidence");
  const q3 = resolverEvidence({ ...before, cargo_type: "Dry Bulk" }, { ...resolved, _RESOLVE_FLAGS: "MULTI_PARCEL" });
  ok(q3["CARGO_TYPE"] === "Dry Bulk", "and it wins over the raw record where the resolver had kept the stated type — a later rule change does not undo the correction");
  const q4 = resolverEvidence({ ...before, packaging_type: null, commodity_id: "c2" }, resolved);
  ok(q4["PACKAGING"] === undefined && q4["COMMODITY_ID"] === "c2", "a packing wording the reviewer removed and a commodity the reviewer changed are taken from the payload");
  const q5 = resolverEvidence(before, null);
  ok(q5["COMMODITY_ID"] === "c1" && q5["COMMODITY"] === "Sugar" && q5["PACKAGING"] === "in bags" && q5["CARGO_TYPE"] === "Break Bulk", "a row with no raw record at all is still asked, on its payload (its cargo type counts as stated)");

  // the answer: sugar moved to IMSBC, carried in bulk
  const asked = { ...q1, CARGO_TYPE: "Dry Bulk", ASB_REGIME: "IMSBC", ASB_CODE: "SUGAR", HAZARD_GROUP: "C", PACKING: "Bagged", CSS_CATEGORY: null, _RESOLVED: true, _RESOLVE_FLAGS: "", _UNMAPPED: false };
  const next = reclassifiedRow(before, resolved, asked);
  ok(!!next && next.payload["cargo_type"] === "Dry Bulk" && next.payload["quantity_min"] === 5000 && next.payload["identity_key"] === before.identity_key && next.payload["commodity_id"] === "c1",
    "the row takes the resolver's new answer and keeps everything else — its identity included (the commodity is the same)");
  ok(!!next && !("css_category" in next.payload), "a column the new answer leaves empty is removed, not kept from the old rule (no CSS category on an IMSBC cargo)");
  ok(!!next && next.raw["TYPE"] === "BB" && next.raw["CARGO_TYPE"] === "Dry Bulk" && next.raw["ASB_REGIME"] === "IMSBC" && next.raw["REF"] === "ZZ-1", "the stored raw record takes the resolver's keys and keeps what the source wrote");
  ok(reclassifiedRow(next!.payload, next!.raw, asked) === null && reclassifiedRow(before, resolved, { ...asked, _UNMAPPED: true }) === null, "a row already at the new answer is not rewritten; a row the resolver does not know is left alone");

  const lib = read("lib/sync/review.ts");
  const rc = lib.slice(lib.indexOf("export async function reclassifyStagedRows("));
  ok(/const asked = rows\.map\(\(r\) => resolverEvidence\(r\.payload \?\? \{\}, r\.raw\)\);/.test(rc) && /\.eq\("id", row\.id\)\.eq\("committed", false\)\.select\("id"\)/.test(rc) && /if \(\(done \?\? \[\]\)\.length\) out\.changed \+= 1;/.test(rc) && /out\.notRechecked \+= g\.failed;/.test(rc),
    "re-classification asks on the evidence, never touches a committed row, counts a row only when it was written, and counts what the gate could not re-check");
  const iHold = rc.indexOf(".update({ gate_payload_hash: null })"), iAsk = rc.indexOf("await resolveCargoRows(supabase, asked)"), iLoop = rc.indexOf("for (let i = 0; i < rows.length; i += 1)");
  ok(iHold > 0 && iHold < iAsk && iAsk < iLoop && /commit refuses a row whose payload changed since/.test(read("supabase/migrations/20260918130000_sync_phase3_gate_mandatory.sql"))
    && /s\.gate_payload_hash is distinct from md5\(s\.payload::text\)/.test(read("supabase/migrations/20260918130000_sync_phase3_gate_mandatory.sql")),
    "the gate's mark is taken off every row BEFORE anything else: a row this pass does not reach cannot be committed on the old rule");
  ok(/\} catch \(e\) \{\n\s*out\.failed \+= 1;\n\s*out\.firstError \?\?= /.test(rc) && /if \(!sameJson\(fresh\.payload, row\.payload\) \|\| !sameJson\(fresh\.raw, row\.raw\)\) \{/.test(rc) && /if \(!fresh \|\| fresh\.committed\) continue;/.test(rc),
    "one row that fails does not stop the others; a row a reviewer changed meanwhile is asked again on what it says now, not overwritten from a stale read");
  const judge = lib.slice(lib.indexOf("async function judgeStagedRow("), lib.indexOf("export interface ReleaseOutcome"));
  ok((lib.match(/await judgeStagedRow\(supabase, spec, /g) ?? []).length === 2 && /rpc\("fn_sync_previous_payloads", \{ p_table: spec\.targetTable, p_source: sourceKind, p_keys: \[ref\] \}\)/.test(judge)
    && /classify\(payload, \(existing \?\? undefined\) as Record<string, Cell> \| undefined, previous\)/.test(judge) && /kept the database value for/.test(judge)
    && /classify\(payload, existingByKey\.get\(businessKey\), previousByKey\?\.get\(businessKey\) \?\? null\)/.test(read("lib/sync/diff.ts")),
    "a released row and a re-classified row are judged as staging judges: against the live listing AND the same source's last committed sync, so a cell the workbook did not change does not overwrite a later edit");
  ok(/const parked = \(before \?\? \[\]\)\.filter\(\(f\) => f\.msg\.startsWith\("merged into"\)\);\n\s*if \(parked\.length\) return \{ flags: \[\.\.\.flags, \.\.\.parked\], classification: "unchanged", diff \};/.test(judge),
    "a row parked as a duplicate of another stays parked through a re-validation (it is never committed)");
  const con = read("components/admin/commodities/CommoditiesConsole.tsx");
  ok(/const r = await reclassifyOpenBatches\(again\);/.test(con) && /setAgain\(stagedIncomplete\(o\) \? o\.commodityId : null\)/.test(con) && /Try again/.test(con), "a pass that did not finish is said on the screen, with the button that runs it again");
}

// ── DQ-D05 follows the vault (20261202100000, owner ruling 1 Dec 2026) ──
{
  const d05 = read("supabase/migrations/20261202100000_dq_grain_rule_follows_vault.sql");
  const d05Down = read("supabase/rollback/20261202100000_dq_grain_rule_follows_vault_down.sql");
  const oldList = "not exists (select 1 from public.grain_list g where g.is_active and lower(r.canonical_name) ~ ('\\m' || lower(g.market_name) || '\\M'))";
  ok(read("supabase/migrations/20260908130000_data_quality.sql").includes(oldList) && d05.includes(oldList),
    "DQ-D05: the grain-list test the migration replaces is the seeded wording, character for character");
  ok(/NEW_RULE constant text := \$a\$\(r\.regime is not null and r\.regime::text <> 'GRAIN'\)\$a\$;/.test(d05) && !/grain_list g where/.test(d05.slice(d05.indexOf("NEW_RULE"))),
    "DQ-D05: a commodity's grain flag is judged by its own rule (GRAIN), not by the name list");
  ok(/if v_hits <> 1 then\s*\n\s*raise warning 'DQ-D05: the commodity check no longer carries/.test(d05), "DQ-D05: a rule someone edited since it was seeded is left alone, with a warning");
  ok(/sync_label = LABEL\) then\s*\n\s*if v_hits = 0 then\s*\n\s*raise notice 'DQ-D05: already follows/.test(d05), "DQ-D05: running the migration twice changes nothing");
  ok(/delete from public\.classification_sync_audit where sync_label = LABEL;\s*\n\s*raise notice 'DQ-D05: the record of an earlier application was stale/.test(d05)
    && d05.indexOf("was stale") < d05.indexOf("if v_hits <> 1 then"),
    "DQ-D05: a record left by rollbacks run in the wrong order does not make the migration skip a rule that reads the name list again");
  ok(/insert into public\.classification_sync_audit/.test(d05) && /'name', ru\.name, 'description', ru\.description, 'definition', ru\.definition/.test(d05) && /insert into public\.dq_rule_versions/.test(d05),
    "DQ-D05: the rule from before is kept for the DOWN, and the change is a new version of the rule");
  ok(/sync_label = 'dq-rules-20261202'/.test(d05Down) && /name\s+= a\.before->>'name'/.test(d05Down) && /checks\s+= a\.before->'checks'/.test(d05Down) && /changed_by_name = 'Migration 20261202100000'/.test(d05Down)
    && /description = a\.before->>'description'/.test(d05Down) && /definition\s+= a\.before->>'definition'/.test(d05Down) && /version\s+= \(a\.before->>'version'\)::integer/.test(d05Down)
    && !/updated_at\s+=/.test(d05Down) && /updated_at is NOT restored/.test(d05Down),
    "DQ-D05: the DOWN puts the rule's checks, name, description, definition and version back, removes the version it wrote, and does not claim the timestamp its trigger stamps");
  const h = read("scripts/classification-harness.sh");
  ok(/20261202100000_dq_grain_rule_follows_vault\.sql/.test(h) && /dq_grain_rule_smoke\.sql/.test(h) && h.indexOf("20261202100000_dq_grain_rule_follows_vault_down.sql") > 0
    && h.indexOf("20261202100000_dq_grain_rule_follows_vault_down.sql") < h.indexOf("20261130100000_sync_schedule_auto_commit_down.sql")
    && /DQ GRAIN RULE SMOKE: ALL ASSERTIONS PASSED/.test(read("supabase/tests/classification/dq_grain_rule_smoke.sql")),
    "DQ-D05: the harness runs the migration, its suite (with its marker) and its DOWN — newest first");
}

finished = true;
console.log(`\n${pass} passed, ${fail} failed`);
if (fail) process.exit(1);

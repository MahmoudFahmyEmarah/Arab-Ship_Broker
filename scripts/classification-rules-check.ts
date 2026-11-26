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

finished = true;
console.log(`\n${pass} passed, ${fail} failed`);
if (fail) process.exit(1);

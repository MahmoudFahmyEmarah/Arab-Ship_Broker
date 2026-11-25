/**
 * Data Sync · Manual Review — senders, the broker list and commodity mapping (no network, no database). Run:
 *   npx tsx scripts/sync-review-check.ts
 *  - one part of a stored identity is swapped by the same rule in TypeScript and in SQL (fn_identity_swap)
 *  - a sender key is put in words; a broker's own name has one alias key
 *  - a held row takes the resolver's answer and the commodity-keyed identity, and keeps a reviewer's edits
 *  - which staged rows a mapping releases, and that each keeps what it was so an undo can hold it again
 *  - the rows of open batches follow a re-key and are judged by the gate again
 *  - the screens call the audited actions, and the actions call the database functions of 20261125100000
 * Every name below is invented — broker names are personal data and none is committed.
 */
import { readFileSync } from "node:fs";
import { applyResolved, type Resolved } from "@/lib/sync/classify";
import { cargoIdentity, nearKey, parseIdentityKey, swapIdentityPart } from "@/lib/sync/identity";
import { RELEASE_COLUMNS, brokerNameAlias, commodityNameKey, describeSenderKey, isHeldUnder, releasedRow } from "@/lib/sync/review";
import type { RawRow } from "@/lib/sync/types";

let pass = 0, fail = 0;
const ok = (c: boolean, label: string) => { if (c) { pass++; console.log(`  ok   ${label}`); } else { fail++; console.error(` FAIL  ${label}`); } };
const read = (p: string) => readFileSync(p, "utf8").replace(/\r\n/g, "\n");
let finished = false;
process.on("beforeExit", () => { if (!finished) { console.error(" FAIL  the check ended before its summary line"); process.exitCode = 1; } });

console.log("1 · one part of a stored identity");
{
  const id = cargoIdentity({ loadLocode: "BGVAR", dischLocode: null, dischName: null, commodityName: "ZZ Hard Wheat 12pct", sender: "d:zzstranger.test", qtyMin: 3000, qtyMax: 3000 })!;
  const near = nearKey(id)!;
  ok(id.commodity === `N:${commodityNameKey("ZZ Hard Wheat 12pct")}` && id.commodity === "N:zz hard wheat 12pct", "an unknown name sits in the identity as N:<its commodity key>");
  const linked = swapIdentityPart(id.key, 5, "d:zzstranger.test", "b:0000-broker");
  ok(parseIdentityKey(linked)?.sender === "b:0000-broker" && parseIdentityKey(linked)?.commodity === id.commodity && parseIdentityKey(linked)?.qtyMin === 3000, "linking a sender changes the sender part and nothing else");
  ok(swapIdentityPart(near, 3, "d:zzstranger.test", "b:0000-broker") === `${id.load}|${id.commodity}|b:0000-broker`, "the near key takes the same swap at its own position");
  ok(swapIdentityPart(id.key, 5, "d:someone.else", "b:x") === id.key, "another sender's listing is left alone");
  const mapped = swapIdentityPart(id.key, 4, id.commodity, "C:11111111-2222-3333-4444-555555555555");
  ok(parseIdentityKey(mapped)?.commodity === "C:11111111-2222-3333-4444-555555555555" && parseIdentityKey(mapped)?.sender === "d:zzstranger.test", "mapping a name changes the commodity part and nothing else");
  ok(mapped === cargoIdentity({ loadLocode: "BGVAR", commodityId: "11111111-2222-3333-4444-555555555555", commodityName: "Wheat", sender: "d:zzstranger.test", qtyMin: 3000, qtyMax: 3000 })!.key,
    "and the swapped key IS the key the next message of that cargo gets once the name resolves");
  ok(swapIdentityPart("v1|L:A||C:x|d:s|10|", 5, "d:s", "b:1") === "v1|L:A||C:x|b:1|10|", "empty parts (no discharge side, no maximum) survive the swap");
  ok(swapIdentityPart(null, 5, "a", "b") === null && swapIdentityPart("v1|a", 2, null, "b") === "v1|a" && swapIdentityPart("v1|a", 2, "a", "") === "v1|a", "nothing to swap → unchanged");
  const sql = read("supabase/migrations/20261125100000_review_senders_commodities.sql");
  ok(/fn_identity_swap\(x\.identity_key, 5, p_from, p_to\)/.test(sql) && /fn_identity_swap\(x\.identity_near, 3, p_from, p_to\)/.test(sql), "SQL swaps the sender at the same positions (5 in the key, 3 in the near key)");
  ok(/fn_identity_swap\(x\.identity_key, 4, split_part\(x\.identity_key, '\|', 4\), 'C:' \|\| c\.id::text\)/.test(sql) && /fn_identity_swap\(x\.identity_near, 2, split_part\(x\.identity_near, '\|', 2\), 'C:' \|\| c\.id::text\)/.test(sql),
    "and the commodity at 4 and 2, as C:<id> — from the listing's OWN name part, whatever key the caller computed");
  ok(/identity_key\s+= public\.fn_identity_swap\(x\.identity_key, 4, 'C:' \|\| v_cid::text, nullif\(split_part\(b\.identity_key, '\|', 4\), ''\)\)/.test(sql) && !/identity_key = b\.identity_key/.test(sql),
    "an undo puts back the commodity part only — never the whole key, which would wipe a link made since");
}

console.log("2 · keys in words");
{
  ok(describeSenderKey("d:zzfirm.test").kind === "Mail domain" && describeSenderKey("d:zzfirm.test").value === "zzfirm.test" && /every address/.test(describeSenderKey("d:zzfirm.test").scope), "a domain covers every address at it");
  ok(describeSenderKey("e:desk@zzfree.test").kind === "Email address" && /this address only/.test(describeSenderKey("e:desk@zzfree.test").scope), "an address covers itself only");
  ok(describeSenderKey("p:201000000009").value === "+201000000009" && describeSenderKey("p:201000000009").kind === "Phone number", "a number is shown as a number");
  ok(describeSenderKey("n:zznorthwind").kind === "Name as written", "a name is a spelling");
  ok(brokerNameAlias("ZZ Northwind Shipping") === "n:zznorthwindshipping" && brokerNameAlias("   ") === null && brokerNameAlias("anonymous") === null, "a broker's own name has one alias key; nobody has none");
  ok(!/from ".*(stage|dedup|classify|supabase)/.test(read("lib/sync/sender-key.ts")) && !/^import /m.test(read("lib/sync/sender-key.ts")), "the wording module imports nothing (the browser bundle stays free of staging code)");
}

console.log("3 · a held row is released");
{
  const resolved: Resolved = { matched: true, commodity_id: "AAAAAAAA-2222-3333-4444-555555555555", master_name: "Wheat", packing: "Bulk", regime: "GRAIN", code: "GRAIN", hazard_group: "-", cargo_type: "Dry Bulk", family: "Grains & Oilseeds", is_grain: true, css_category: null, flags: [], ref_version: 7 };
  const raw: RawRow = { REF: "EM-ZZ1", COMMODITY: "ZZ Hard Wheat 12pct", PACKAGING: "in bulk", CARGO_TYPE: "Break Bulk", _UNMAPPED: true, _RESOLVED: true, _SENDER_KEY: "d:zzstranger.test" };
  const payload: RawRow = {
    ref: "EM-ZZ1", commodity_name: "ZZ Hard Wheat 12pct", cargo_type: "Break Bulk", packaging_type: "in bulk", qty_min_mt: 3000, qty_max_mt: 3000,
    identity_key: "v1|L:BGVAR||N:zz hard wheat 12pct|d:zzstranger.test|3000|3000", identity_near: "L:BGVAR|N:zz hard wheat 12pct|d:zzstranger.test",
    notes: "edited by the reviewer",
  };
  ok(isHeldUnder({ payload, raw }, "zz hard wheat 12PCT") && isHeldUnder({ payload: { ...payload, commodity_name: "ZZ Hard Wheat 12pct in bags" }, raw }, "ZZ Hard Wheat 12pct"), "held under the name, whatever its case or its packing words");
  ok(!isHeldUnder({ payload, raw: { ...raw, _UNMAPPED: false } }, "ZZ Hard Wheat 12pct") && !isHeldUnder({ payload: { ...payload, commodity_name: "ZZ Soft Wheat" }, raw }, "ZZ Hard Wheat 12pct") && !isHeldUnder({ payload, raw: null }, "ZZ Hard Wheat 12pct"),
    "a mapped row, another name, or a row with no raw record is not");

  ok(releasedRow(payload, { ...raw }, commodityNameKey("ZZ Hard Wheat 12pct")) === null, "while the resolver does not know the name, nothing is released");
  const after = applyResolved({ ...raw }, resolved);
  const out = releasedRow(payload, after, commodityNameKey("ZZ Hard Wheat 12pct"))!;
  ok(out !== null && out.payload["commodity_id"] === resolved.commodity_id && out.payload["commodity_name"] === "Wheat" && out.payload["cargo_type"] === "Dry Bulk"
    && out.payload["asb_regime"] === "GRAIN" && out.payload["packing"] === "Bulk" && out.payload["is_grain_cargo"] === true, "the row takes the resolver's answer");
  ok(out.payload["identity_key"] === "v1|L:BGVAR||C:aaaaaaaa-2222-3333-4444-555555555555|d:zzstranger.test|3000|3000"
    && out.payload["identity_near"] === "L:BGVAR|C:aaaaaaaa-2222-3333-4444-555555555555|d:zzstranger.test" && out.raw["IDENTITY_KEY"] === out.payload["identity_key"],
    "its identity names the commodity (lower-case id, as staging writes it), on the payload and on the raw record");
  ok(out.payload["notes"] === "edited by the reviewer" && out.payload["ref"] === "EM-ZZ1" && out.payload["qty_min_mt"] === 3000, "what the reviewer edited, and every field the mapping does not derive, is kept");
  const noKey = releasedRow(payload, applyResolved({ ...raw }, resolved), "")!;
  ok(noKey.payload["identity_key"] === out.payload["identity_key"] && noKey.payload["identity_near"] === out.payload["identity_near"], "the row's own name part is swapped even when no key is passed (as the database does for the live listings)");
  const linked = releasedRow({ ...payload, identity_key: "v1|L:BGVAR||N:zz hard wheat 12pct|b:0000|3000|3000", identity_near: "L:BGVAR|N:zz hard wheat 12pct|b:0000" }, applyResolved({ ...raw }, resolved), "another key")!;
  ok(linked.payload["identity_key"] === "v1|L:BGVAR||C:aaaaaaaa-2222-3333-4444-555555555555|b:0000|3000|3000", "and a sender already linked stays linked");
  ok(payload["commodity_name"] === "ZZ Hard Wheat 12pct" && raw["_UNMAPPED"] === true, "the inputs are not mutated");
  ok(RELEASE_COLUMNS.includes("commodity_id") && !(RELEASE_COLUMNS as readonly string[]).includes("ref") && !(RELEASE_COLUMNS as readonly string[]).includes("qty_min_mt"), "only classification columns are ever overwritten");
}

console.log("4 · the screens, the actions and the database agree");
{
  const actions = read("app/(admin)/admin/data-sync/review-actions.ts");
  const sql = read("supabase/migrations/20261125100000_review_senders_commodities.sql");
  const down = read("supabase/rollback/20261125100000_review_senders_commodities_down.sql");
  const fns = ["fn_broker_link_sender", "fn_broker_unlink_sender", "fn_broker_rename", "fn_broker_merge", "fn_broker_unmerge", "fn_broker_list", "fn_cargo_identity_twins", "fn_commodity_review_usage", "fn_commodity_review_resolve", "fn_commodity_review_undo"];
  for (const f of fns) {
    ok(actions.includes(`.rpc("${f}"`) && new RegExp(`create or replace function public\\.${f}\\(`).test(sql) && new RegExp(`drop function if exists public\\.${f}\\(`).test(down)
      && new RegExp(`revoke all on function public\\.${f}\\([^)]*\\) from public, anon, authenticated`).test(sql) && new RegExp(`grant execute on function public\\.${f}\\([^)]*\\) to service_role`).test(sql),
      `${f}: called by an action, created service-role only, dropped by the DOWN`);
  }
  const mutations = ["linkSender", "unlinkSender", "setSenderStatus", "renameBroker", "mergeBrokers", "unmergeBroker", "mapCommodity", "undoCommodityMapping"];
  for (const m of mutations) {
    const start = actions.indexOf(`export async function ${m}(`);
    const next = actions.indexOf("\nexport ", start + 10);
    const body = start < 0 ? "" : actions.slice(start, next < 0 ? undefined : next);
    ok(/await adminWrite\(\)/.test(body) && /await logAudit\(/.test(body) && /revalidatePath\("\/admin\/data-sync"\)/.test(body), `${m}: an administrator with edit rights, audited, and the page refreshed`);
  }
  ok(/review gate: commodity mapping/.test(actions) && /validateRow\(c, "commodities"[\s\S]{0,400}strict: true/.test(actions), "a new commodity passes the strict review gate before it is written");
  ok(actions.indexOf("fn_commodity_review_resolve") < actions.indexOf("releaseHeldRows(c, rawName, queueId)") && /releaseError/.test(actions), "held rows are released after the mapping, and a failed release is reported, not swallowed");
  const lib = read("lib/sync/review.ts");
  ok(/raw\["_RELEASED_BY"\] = queueId;/.test(lib) && /\["_HELD_BEFORE"\] = \{ payload: row\.payload, raw: row\.raw,/.test(lib)
    && /s\.raw->>'_RELEASED_BY' = p_id::text/.test(sql) && /payload = s\.raw->'_HELD_BEFORE'->'payload'/.test(sql),
    "a released row keeps what it was and which mapping released it; the undo holds it again from that");
  ok(/create or replace function public\.fn_broker_rekey_staged\(/.test(sql) && /drop function if exists public\.fn_broker_rekey_staged\(/.test(down)
    && (sql.match(/public\.fn_broker_rekey_staged\('?/g) ?? []).length >= 6 && /b\.status in \('draft', 'gated', 'gate_failed', 'partial', 'failed'\)/.test(sql),
    "link, unlink, merge and unmerge re-key the uncommitted rows of open batches too (a commit would otherwise write the old sender back)");
  for (const m of ["linkSender", "unlinkSender", "mergeBrokers", "unmergeBroker"]) {
    const start = actions.indexOf(`export async function ${m}(`);
    const body = actions.slice(start, actions.indexOf("\nexport ", start + 10));
    ok(/await settleStaged\(c, r\.staged,/.test(body) && /ok: staged\.notRechecked === 0/.test(body), `${m}: the re-keyed staged rows go through the gate again, and a row it could not re-check is recorded`);
  }
  ok(/rpc\("fn_dq_gate_batch", \{ p_batch_id: r\.batch_id, p_channel: r\.source === "upload" \? "sync" : "pipeline", p_actor: actor, p_row_id: r\.id \}\)/.test(lib), "each on its own channel, one row at a time");
  ok(!/broker_name\}|\$\{r\.broker_name\}|\$\{.*brokerName\}/.test(actions.split("\n").filter((l) => l.includes("summary:")).join("\n")), "no audit summary carries a broker's name");

  const view = read("components/admin/data-sync/ManualReviewView.tsx");
  ok(/<SenderQueue onChange=\{refreshBadge\} \/>/.test(view) && /value: "senders", label: "Senders", count: senderCount/.test(view), "Manual Review has a Senders queue with its count");
  ok(/<CommodityMapModal /.test(view) && !/resolveCommodityReview|function CommodityModal/.test(view) && /undoCommodityMapping\(r\.id\)/.test(view), "the commodity queue maps through the new form and can undo a mapping");
  const modal = read("components/admin/data-sync/CommodityMapModal.tsx");
  ok(/getCommodityMappingContext\(row\.id\)/.test(modal) && /u\.live/.test(modal) && /u\.held/.test(modal) && /disabled=\{saving \|\| incomplete \|\| !ctx\}/.test(modal), "the form shows who uses the name, and cannot be saved before that count is on screen");
  ok(/regime === "IMSBC" && !hazardGroup/.test(modal) && /\[defaultPacking, setDefaultPacking\] = useState\("Unverified"\)/.test(modal), "an IMSBC commodity needs its group; default packing starts at Unverified, never a guess");
  const senders = read("components/admin/data-sync/SenderReview.tsx");
  const shared = read("components/admin/data-sync/review-shared.tsx");
  ok(/ref\.current\.selectedIndex = -1/.test(shared) && /if \(value && !visible\) onChange\(""\)/.test(shared)
    && !/<select[^>]*size=\{8\}/.test(senders) && !/<select[^>]*size=\{8\}/.test(modal) && (senders.match(/<PickList /g) ?? []).length === 2 && /<PickList label="Commodity"/.test(modal),
    "every pick list shows nothing chosen until a row is clicked (the first row is clickable), and drops a choice the search hid");
  ok(/stagedNote\(r\.staged\)/.test(senders) && /run the gate again on that batch before committing it/.test(senders), "the screen says when rows waiting in Review moved, and what to do if one could not be re-checked");
  ok(/Same cargo twice/.test(senders) && !/mergeListings|deleteRecord|bulkDeleteRecords/.test(senders), "listings that share an identity are listed, and the screen has no way to merge or delete one");
  for (const f of ["components/admin/data-sync/SenderReview.tsx", "components/admin/data-sync/CommodityMapModal.tsx", "components/admin/data-sync/review-shared.tsx"])
    ok(!/#[0-9a-fA-F]{3,8}\b/.test(read(f).replace(/&#?\w+;/g, "")), `${f}: colours come from the design tokens, no raw hex`);
  const stage = read("lib/sync/dedup.ts");
  ok(/raw\["SENDER_KEY"\] = via;/.test(stage) && /raw\["SENDER_KEY"\] = str\(raw\["_SENDER_KEY"\]\)/.test(stage) && /header: "SENDER_KEY", column: "sender_key"/.test(read("lib/sync/sheets.ts")),
    "staging stores the alias key a row arrived under, linked or not — what makes an unlink and an unmerge exact");
}

finished = true;
console.log(`\n${pass} passed, ${fail} failed`);
if (fail) process.exit(1);

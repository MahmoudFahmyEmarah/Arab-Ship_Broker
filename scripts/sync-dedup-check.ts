/**
 * Data Sync · duplicate control at staging (no network, no database). Run:  npx tsx scripts/sync-dedup-check.ts
 * Through planCargoIdentity with the real cargo sheet spec:
 *  - a circular's row whose cargo is live and was seen inside the window CONTINUES that record
 *  - outside the window, or with no twin, it is a new order with a reference minted from its identity
 *  - the same order twice in a batch is one row; two shipments with different laycans stay two
 *  - a new order that looks like another from the same sender is HELD, never merged
 *  - a workbook row keeps the broker's reference and only gains its identity key
 */
import { planCargoIdentity, recirculatedNote, dedupSummary, type LiveTwin } from "@/lib/sync/dedup";
import { identityFromPayload, nearKey } from "@/lib/sync/identity";
import { buildStagedRow, mapRow } from "@/lib/sync/diff";
import { specById } from "@/lib/sync/sheets";
import { recordsToSheets } from "@/lib/sync/email/to-rows";
import type { CargoRecord } from "@/lib/sync/email/types";
import type { RawRow } from "@/lib/sync/types";

let pass = 0, fail = 0;
const ok = (c: boolean, label: string, extra = "") => { if (c) { pass++; console.log(`  ok   ${label}`); } else { fail++; console.error(` FAIL  ${label}${extra ? ` — ${extra}` : ""}`); } };

const spec = specById("cargo")!;
const NOW = "2026-11-24T10:00:00.000Z";
const opts = { nowIso: NOW, windowDays: 21, qtyPct: 10, laycanDays: 3, holdNear: true };
const FROM = "Sam Smith <chartering@northwind.test>";

/** A circular's cargo exactly as the email path hands it to staging (to-rows.ts), with ports/commodity resolved. */
function emailRow(over: Partial<CargoRecord> = {}, resolved: Record<string, unknown> = {}, from = FROM, date = "2026-11-24T07:00:00.000Z"): RawRow {
  const rec: CargoRecord = {
    cargo_type: "Dry Bulk", commodity: "Wheat", packaging: "bulk", qty_min_mt: 2700, qty_max_mt: 3300,
    load_port: "Manfredonia", load_zone: "ADRIATIC", disch_port: "1 sp Greece", disch_zone: "E.MED",
    laycan_from: "2026-12-10", laycan_to: "2026-12-15", asb_regime: "GRAIN", notes: "firm",
    __src: { from, subject: "wheat", date, text: "…", msgId: "501" }, ...over,
  };
  const raw = recordsToSheets([rec], [])[0].rows[0];
  return { ...raw, LOAD_LOCODE: "ITMFR", COMMODITY_ID: "c-wheat", ...resolved } as RawRow;
}
const keyOf = (raw: RawRow) => identityFromPayload(mapRow(spec, raw).payload, raw)!;
const twin = (raw: RawRow, over: Partial<LiveTwin> = {}): LiveTwin => {
  const id = keyOf(raw);
  return { ref: "EM-LIVE0001", identity_key: id.key, identity_near: nearKey(id), last_seen: "2026-11-20T09:00:00.000Z", laycan_from: "2026-12-10", rev_no: 1, notes: "firm", ...over };
};

console.log("recirculation");
{
  const row = emailRow({ disch_port: "Greece", disch_zone: null, laycan_to: null, broker: "Northwind" });
  const before = String(row["REF"]);
  const { rows, outcome } = planCargoIdentity([row], spec, [twin(emailRow())], opts);
  ok(rows.length === 1 && rows[0]["REF"] === "EM-LIVE0001", "the cargo worded differently continues the live record", `${before} → ${rows[0]["REF"]}`);
  ok(rows[0]["ASB_REV_NO"] === 2 && rows[0]["LAST_SEEN_AT"] === NOW && rows[0]["REFRESHED_AT"] === NOW, "revision + 1, last seen and freshness moved");
  ok(rows[0]["NOTES"] === "firm · Recirculated 24 Nov 2026", "the note says it was recirculated", String(rows[0]["NOTES"]));
  ok(outcome.recirculated === 1 && outcome.minted === 0 && outcome.held === 0, "counted as recirculated, not as new");
  const staged = buildStagedRow(spec, rows[0], 1, new Map([["EM-LIVE0001", { ref: "EM-LIVE0001", rev_no: 1 }]]));
  ok(staged.businessKey === "EM-LIVE0001" && staged.classification === "updated", "it is staged as an UPDATE of the live listing");
  ok(staged.payload["identity_key"] === keyOf(emailRow()).key && staged.payload["rev_no"] === 2, "the payload carries the identity key and the new revision");
  ok(staged.flags.some((f) => f.level === "info" && /recirculated/.test(f.msg)), "an info flag explains it in Review");
}
{
  const { rows, outcome } = planCargoIdentity([emailRow()], spec, [twin(emailRow(), { last_seen: "2026-10-20T09:00:00.000Z" })], opts);
  ok(rows[0]["REF"] !== "EM-LIVE0001" && /^EM-[0-9A-F]{8}$/.test(String(rows[0]["REF"])), "a twin last seen 35 days ago → a new order with its own reference");
  ok(rows[0]["ASB_REV_NO"] === 1 && outcome.minted === 1 && outcome.recirculated === 0, "revision 1, counted as new");
}
{
  const a = planCargoIdentity([emailRow()], spec, [], opts).rows[0]["REF"];
  const b = planCargoIdentity([emailRow({ disch_port: "Greece", disch_zone: null, laycan_to: null, broker: "x" })], spec, [], opts).rows[0]["REF"];
  ok(a === b, "with nothing live, two wordings of one cargo still mint the SAME reference", `${a} vs ${b}`);
  const other = planCargoIdentity([emailRow({}, {}, "desk@other-broker.com")], spec, [], opts).rows[0]["REF"];
  ok(other !== a, "the same cargo from another broker is its own listing");
}
{
  const t = recirculatedNote("firm · Recirculated 3 Nov 2026", NOW);
  ok(t === "firm · Recirculated 24 Nov 2026", "a second recirculation replaces the marker, it does not pile up", t);
  ok(recirculatedNote(null, NOW) === "Recirculated 24 Nov 2026", "a record without notes gets just the marker");
}

console.log("inside one batch");
{
  const { rows, outcome } = planCargoIdentity([emailRow(), emailRow({ disch_port: "Greece", laycan_to: null })], spec, [], opts);
  ok(rows.length === 1 && outcome.collapsed === 1, "the same order twice in a batch is one row");
}
{
  const { rows, outcome } = planCargoIdentity([emailRow(), emailRow({ laycan_from: "2027-01-05", laycan_to: "2027-01-10" })], spec, [], opts);
  ok(rows.length === 2 && rows[0]["REF"] !== rows[1]["REF"] && outcome.collapsed === 0, "two shipments with different laycans stay two, with two references");
}
{
  // one live record, two shipments in the message: only one may continue it
  const { rows, outcome } = planCargoIdentity([emailRow(), emailRow({ laycan_from: "2027-01-05" })], spec, [twin(emailRow())], opts);
  ok(rows[0]["REF"] === "EM-LIVE0001" && rows[1]["REF"] !== "EM-LIVE0001", "one live record is continued by one row only");
  ok(outcome.recirculated === 1 && outcome.minted === 1, "…the other is a new order");
}

console.log("near-duplicates are held");
{
  const live = twin(emailRow({ disch_port: "Egypt Med" }), { ref: "EM-EGYPT001" });
  const { rows, outcome } = planCargoIdentity([emailRow({ disch_port: "Algeria" })], spec, [live], opts);
  ok(rows.length === 1 && rows[0]["_DUP_OF"] === "EM-EGYPT001" && rows[0]["_DUP_WHERE"] === "live", "one cargo split by discharge option is held against the live listing");
  ok(outcome.held === 1 && rows[0]["REF"] !== "EM-EGYPT001", "it is NOT merged: it keeps its own reference");
  const staged = buildStagedRow(spec, rows[0], 1, new Map());
  ok(staged.classification === "invalid" && staged.flags.some((f) => f.level === "error" && /possible duplicate of EM-EGYPT001/.test(f.msg)), "it is staged invalid, so a commit cannot write it");
  const decided = { ...rows[0], _DUP_DECISION: "keep" } as RawRow;
  const kept = buildStagedRow(spec, decided, 1, new Map());
  ok(kept.classification === "new" && kept.flags.every((f) => f.level !== "error"), "after the reviewer's Keep both it stages as a new listing");
}
{
  const { rows, outcome } = planCargoIdentity([emailRow({ disch_port: "Algeria" }), emailRow({ disch_port: "Egypt Med" })], spec, [], opts);
  ok(rows.length === 2 && !rows[0]["_DUP_OF"] && rows[1]["_DUP_OF"] === rows[0]["REF"] && rows[1]["_DUP_WHERE"] === "batch", "two options of one cargo in the same batch: the second is held against the first");
  ok(outcome.held === 1, "counted as held");
}
{
  const live = twin(emailRow({ disch_port: "Egypt Med" }), { ref: "EM-EGYPT001" });
  ok(planCargoIdentity([emailRow({ disch_port: "Algeria" })], spec, [live], { ...opts, holdNear: false }).outcome.held === 0, "with the hold switched off nothing is held");
  ok(planCargoIdentity([emailRow({ disch_port: "Algeria" }, {}, "desk@other-broker.com")], spec, [live], opts).outcome.held === 0, "another broker's similar cargo is not held");
  ok(planCargoIdentity([emailRow({ disch_port: "Algeria", qty_min_mt: 20000, qty_max_mt: 25000 })], spec, [live], opts).outcome.held === 0, "a very different quantity is not held");
  ok(planCargoIdentity([emailRow({ disch_port: "Algeria" })], spec, [{ ...live, last_seen: "2026-09-01T00:00:00.000Z" }], opts).outcome.held === 0, "a twin outside the window is not held against");
}

console.log("rows that are left alone");
{
  // the workbook: the broker's own reference, no source message
  const wb: RawRow = { REF: "CM-123", CARGO_TYPE: "Dry Bulk", COMMODITY: "Wheat", COMMODITY_ID: "c-wheat", QTY_MIN_MT: 2700, QTY_MAX_MT: 3300, LOAD_LOCODE: "ITMFR", LOAD_PORT: "Manfredonia", DISCH_PORT: "Greece", BROKER: "Northwind" };
  const { rows, outcome } = planCargoIdentity([wb], spec, [twin(emailRow())], opts);
  ok(rows[0]["REF"] === "CM-123" && !rows[0]["ASB_REV_NO"] && !rows[0]["LAST_SEEN_AT"], "a workbook row keeps its broker reference and is not recirculated");
  ok(typeof rows[0]["IDENTITY_KEY"] === "string" && outcome.keyed === 1, "…and gains its identity key");
}
{
  const bare = emailRow({ commodity: null, load_port: null, disch_port: null }, { LOAD_LOCODE: null, COMMODITY_ID: null });
  const before = bare["REF"];
  const { rows, outcome } = planCargoIdentity([bare], spec, [], opts);
  ok(rows.length === 1 && rows[0]["REF"] === before && !rows[0]["IDENTITY_KEY"] && outcome.keyed === 0, "a row that says too little to have an identity is staged untouched");
}
ok(/1 new order\(s\) · 2 recirculated/.test(dedupSummary({ keyed: 3, minted: 1, recirculated: 2, collapsed: 0, held: 0 })), "the summary line reads in plain words");

console.log(`\n${pass} passed, ${fail} failed`);
if (fail) process.exit(1);

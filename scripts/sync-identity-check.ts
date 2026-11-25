/**
 * Data Sync · cargo identity checks (no network, no database). Run:  npx tsx scripts/sync-identity-check.ts
 *  - the same cargo worded two ways has ONE identity (the pairs are the duplicates found live on 24 Nov 2026)
 *  - a different sender, quantity, commodity or port is a different identity
 *  - recirculation inside the window continues the stored record; outside it is a new order
 *  - near-duplicates (split by discharge option, re-quoted quantity) are recognised and never auto-merged
 */
import {
  cargoIdentity, dayGap, identityFromPayload, identityFromRecord, isNearDuplicate, mintRef, pickRecirculated,
  senderKey, sideKey, sideOptions, withinWindow, DEDUP_DEFAULTS,
} from "@/lib/sync/identity";

let pass = 0, fail = 0;
const ok = (c: boolean, label: string) => { if (c) { pass++; console.log(`  ok   ${label}`); } else { fail++; console.error(` FAIL  ${label}`); } };

// a tiny register: what the staging resolver would know
const PORTS: Record<string, string> = { mersin: "TRMER", iskenderun: "TRISK", varna: "BGVAR", manfredonia: "ITMFR", braila: "ROBRA", alexandria: "EGALY" };
const resolve = (t: string) => PORTS[t.trim().toLowerCase()] ?? null;

console.log("sides");
ok(sideKey("bgvar", "Varna") === "L:BGVAR", "a LOCODE wins and is upper-cased");
ok(sideKey(null, "Greece") === sideKey(null, "1 sp Greece"), '"Greece" equals "1 sp Greece"');
ok(sideKey(null, "Egypt Med") === sideKey(null, "1sp 2sb Egyptmed"), '"Egypt Med" equals "1sp 2sb Egyptmed"');
ok(sideKey(null, "Mersin or Iskenderun", resolve) === sideKey(null, "Iskenderun / Mersin", resolve), "an option list is the same in any order and with any separator");
ok(sideKey(null, "Mersin or Iskenderun", resolve) === "A:TRISK+TRMER", "options resolve to their LOCODEs");
ok(sideKey(null, "Mersin", resolve) === "L:TRMER", "one named place that resolves is that port");
ok(sideKey(null, "Mersin", resolve) !== sideKey(null, "Mersin or Iskenderun", resolve), "a port is not the same as an option list containing it");
ok(sideKey(null, "Braila (6.5 m FW)", resolve) === "L:ROBRA", "a bracketed draft note is not part of the place");
ok(sideKey(null, "Berbera (Somalia) or Djibouti") === "A:berbera+djibouti", "bracketed country inside an option list is dropped");
ok(sideKey(null, "") === "" && sideKey(null, null) === "" && sideKey(null, "1 sp") === "", "nothing named → no side");
ok(sideOptions("1-2 safe ports Marmara").join("|") === "Marmara", "port counts are stripped, the place stays");

console.log("sender");
ok(senderKey('"Sam Smith" <chartering@northwind.test>') === "d:northwind.test", "company domain is the sender");
ok(senderKey('"SAM SMITH" <ops@northwind.test>') === senderKey("chartering@northwind.test"), "two desks of one firm are one sender");
ok(senderKey("Some Broker <somebroker@gmail.com>") === "e:somebroker@gmail.com", "a free-mail address is kept in full");
ok(senderKey("+20 100 123 4567", "Mr Francis") === "p:201001234567", "a WhatsApp number is the sender");
ok(senderKey(null, null, "Arab ShipBroker LLC") === "n:arabshipbrokerllc", "the workbook's broker name is the last resort");
ok(senderKey(null, null, null) === "", "no sender → empty");

console.log("identity");
const src = (from: string) => ({ _SRC_FROM: from });
// live pair EM-9930710F / EM-3B97F05B: one wheat cargo, discharge worded two ways
const wheatA = identityFromPayload({ commodity_id: "c-wheat", commodity_name: "Wheat", load_port_locode: "ITMFR", load_port_name: "Manfredonia", disch_port_name: "1 sp Greece", qty_min_mt: 2700, qty_max_mt: 3300 }, src("Northwind <chartering@northwind.test>"), resolve);
const wheatB = identityFromPayload({ commodity_id: "c-wheat", commodity_name: "Wheat", load_port_locode: "ITMFR", load_port_name: "Manfredonia", disch_port_name: "Greece", qty_min_mt: 2700, qty_max_mt: 3300 }, src("Sam Smith <chartering@northwind.test>"), resolve);
ok(!!wheatA && !!wheatB && wheatA.key === wheatB.key, "Manfredonia → Greece / 1 sp Greece is one cargo");
ok(wheatA?.key === "v1|L:ITMFR|A:greece|C:c-wheat|d:northwind.test|2700|3300", "the key reads load | discharge | commodity | sender | qty");
// laycan and the model's broker wording are not in the key
const p1 = identityFromPayload({ commodity_id: "c-wheat", load_port_name: "Reni or Orlovka", disch_port_name: "Spain Med", qty_min_mt: 5000, qty_max_mt: 10000, laycan_from: "2026-09-01", laycan_to: null, broker: "Jo Bloggs / ACME" }, src("chartering@acme.test"));
const p2 = identityFromPayload({ commodity_id: "c-wheat", load_port_name: "Reni or Orlovka", disch_port_name: "Spain Med", qty_min_mt: 5000, qty_max_mt: 10000, laycan_from: "2026-09-01", laycan_to: "2026-09-10", broker: "chartering@acme.test" }, src("chartering@acme.test"));
ok(p1?.key === p2?.key, "a laycan end present on one read and absent on the next does not change identity");
const base = { commodity_id: "c-wheat", load_port_locode: "BGVAR", disch_port_locode: "TRMER", qty_min_mt: 5000, qty_max_mt: 5000 };
const k = (over: Record<string, unknown>, from = "a@firm-a.com") => identityFromPayload({ ...base, ...over }, src(from))?.key;
ok(k({}) !== k({}, "b@firm-b.com"), "the same cargo from another broker is another listing (owner ruling)");
ok(k({}) !== k({ qty_max_mt: 5500 }), "a changed quantity is another identity");
ok(k({}) !== k({ commodity_id: "c-corn" }), "a different commodity is another identity");
ok(k({}) !== k({ disch_port_locode: "TRISK" }), "a different discharge port is another identity");
ok(k({ qty_min_mt: "5,000", qty_max_mt: "5,000" }) === k({}), "quantities typed with separators are the same quantities");
ok(identityFromPayload({ load_port_locode: "BGVAR", qty_max_mt: 5000 }) === null, "no commodity → no identity");
ok(identityFromPayload({ commodity_name: "Wheat", qty_max_mt: 5000 }) === null, "neither side named → no identity");
ok(cargoIdentity({ commodityName: "wheat in bulk", loadName: "Varna" })?.commodity === cargoIdentity({ commodityName: "Wheat", loadName: "Varna" })?.commodity, "an unlinked name is compared without its packing words");
// before staging: a record straight from the extraction
const r1 = identityFromRecord({ commodity: "Pig Iron", qty_min_mt: 13000, qty_max_mt: 13000, load_port: "Jizan", disch_port: "Diliskelesi", broker: "ALEX DOE", __src: { from: "chartering@northwind.test" } });
const r2 = identityFromRecord({ commodity: "pig iron", qty_min_mt: 13000, qty_max_mt: 13000, load_port: "Jizan", disch_port: "Diliskelesi", broker: "chartering@northwind.test", __src: { from: "chartering@northwind.test" } });
ok(!!r1 && r1.key === r2?.key, "one cargo extracted twice from overlapping parts is one record (live pair EM-47CA035C / EM-8E1CCE11)");

console.log("references");
ok(/^EM-[0-9A-F]{8}$/.test(mintRef("EM", "v1|x", "2026-11-15")), "a minted reference keeps the EM-xxxxxxxx shape");
ok(mintRef("EM", "v1|x", "2026-11-15") === mintRef("EM", "v1|x", "2026-11-15"), "minting is deterministic");
ok(mintRef("EM", "v1|x", "2026-11-15") !== mintRef("EM", "v1|x", "2026-12-20"), "the same cargo offered again later gets a new reference");
ok(mintRef("EM", "v1|x", "2026-11-15", "2026-09-10") !== mintRef("EM", "v1|x", "2026-11-15", "2026-09-20"), "two shipments sharing a key in one message are told apart by laycan start");

console.log("recirculation");
const now = "2026-11-24T10:00:00.000Z";
ok(withinWindow("2026-11-04T10:00:00.000Z", now, 21), "20 days ago is inside the 21-day window");
ok(!withinWindow("2026-11-02T09:00:00.000Z", now, 21), "22 days ago is outside it");
ok(!withinWindow(null, now, 21) && !withinWindow("not a date", now, 21), "an unknown last-seen time is never inside the window");
ok(pickRecirculated([{ ref: "EM-OLD", lastSeen: "2026-10-01T00:00:00Z", laycanFrom: null }], null, now, 21) === null, "a twin last seen 54 days ago → a new order");
ok(pickRecirculated([{ ref: "EM-A", lastSeen: "2026-11-20T00:00:00Z", laycanFrom: null }], "2026-12-01", now, 21)?.ref === "EM-A", "a twin seen 4 days ago is the same order circulating again");
ok(pickRecirculated([
  { ref: "EM-SEP10", lastSeen: "2026-11-20T00:00:00Z", laycanFrom: "2026-09-10" },
  { ref: "EM-SEP20", lastSeen: "2026-11-22T00:00:00Z", laycanFrom: "2026-09-20" },
], "2026-09-11", now, 21)?.ref === "EM-SEP10", "of two stored shipments the one with the nearest laycan is continued");
ok(dayGap("2026-09-10", "2026-09-13") === 3 && dayGap("SPOT", "2026-09-13") === null, "day gaps ignore SPOT/PPT");

console.log("near-duplicates");
const side = (over: Record<string, unknown>, laycanFrom: string | null = "2026-09-20", from = "a@acme.test") =>
  ({ identity: identityFromPayload({ commodity_id: "c-wheat", load_port_locode: "ROBRA", disch_port_name: "Algeria", qty_min_mt: 5670, qty_max_mt: 6930, ...over }, src(from))!, laycanFrom });
// live pair EM-7D9C2632 / EM-DE3C12BC: one Braila wheat cargo split by discharge option
ok(isNearDuplicate(side({}), side({ disch_port_name: "Egypt Med" })), "one cargo split by discharge option is a possible duplicate");
ok(!isNearDuplicate(side({}), side({})), "an exact identity match is not a near-duplicate (it is the same record)");
ok(isNearDuplicate(side({}), side({ qty_max_mt: 7000, qty_min_mt: 6000 })), "a re-quoted quantity inside 10 % is a possible duplicate");
ok(!isNearDuplicate(side({}), side({ qty_max_mt: 12000, qty_min_mt: 10000 })), "a quantity 40 % apart is a different cargo");
ok(!isNearDuplicate(side({}), side({ disch_port_name: "Egypt Med" }, "2026-10-15")), "a laycan 25 days apart is a different cargo");
ok(isNearDuplicate(side({}), side({ disch_port_name: "Egypt Med" }, null)), "a missing laycan does not clear the pair");
ok(!isNearDuplicate(side({}), side({ disch_port_name: "Egypt Med" }, "2026-09-20", "x@other-broker.com")), "another broker's similar cargo is not a duplicate");
ok(!isNearDuplicate(side({}), side({ disch_port_name: "Egypt Med", load_port_locode: "ROGAL" })), "a different load port is a different cargo");
ok(DEDUP_DEFAULTS.windowDays === 21 && DEDUP_DEFAULTS.qtyPct === 10 && DEDUP_DEFAULTS.laycanDays === 3, "defaults are the contract's 21 days, 10 %, 3 days");

console.log(`\n${pass} passed, ${fail} failed`);
if (fail) process.exit(1);

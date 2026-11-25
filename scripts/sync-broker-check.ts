/**
 * Data Sync · one broker across sources, the repeat-upload check (no network, no database). Run:
 *   npx tsx scripts/sync-broker-check.ts
 *  - a mail domain, a phone number and a workbook cell resolve to ONE broker, and the cargo's identity agrees
 *  - an unknown sender is not held: provisional key, queued
 *  - the load plan: vault brokers, spellings learned by reference, platform-only brokers kept as new entries,
 *    no alias ever taken from the broker that has it
 *  - a workbook row that would double a cargo the mail sync listed is held; an update of its own listing is not
 *  - the same file again is recognised; a failed or undone batch does not count
 * Every name below is invented — broker names are personal data and none is committed.
 */
import { readFileSync } from "node:fs";
import {
  brokerHead, brokerNameParts, brokerTextKeys, planBrokerLoad, provisionalSender, resolveBroker, senderCandidates, type BrokerIndex,
} from "@/lib/sync/broker";
import { planCargoIdentity, settleSender, type LiveTwin } from "@/lib/sync/dedup";
import { identityFromPayload, nearKey } from "@/lib/sync/identity";
import { buildStagedRow, mapRow } from "@/lib/sync/diff";
import { specById } from "@/lib/sync/sheets";
import { recordsToSheets } from "@/lib/sync/email/to-rows";
import { repeatUploadMessage, standsForItsFile } from "@/lib/sync/upload-repeat";
import type { RawRow } from "@/lib/sync/types";

let pass = 0, fail = 0;
const ok = (c: boolean, label: string, extra = "") => { if (c) { pass++; console.log(`  ok   ${label}`); } else { fail++; console.error(` FAIL  ${label}${extra ? ` — ${extra}` : ""}`); } };

const spec = specById("cargo")!;
const NOW = "2026-11-25T10:00:00.000Z";
const opts = { nowIso: NOW, windowDays: 21, qtyPct: 10, laycanDays: 3, holdNear: true };

console.log("reading a workbook BROKER cell");
ok(brokerHead("Northwind (Sam) 2.5% here — DNR") === "Northwind", "the name is what stands before the bracket and the rate");
ok(brokerHead("Capt. Ada LOVELACE (3.75%)") === "Capt. Ada LOVELACE", "a person as broker keeps the whole name");
ok(brokerTextKeys("Northwind (Sam) 2.5% past us").join() === "n:northwind", "one name key");
ok(brokerTextKeys("Acme Chartering/Jo Bloggs (2.5%) ← 1ST HAND chartering@acme.test").join() === "d:acme.test,e:chartering@acme.test,n:acmecharteringjobloggs", "an address in the cell comes first");
ok(brokerNameParts("Jo Bloggs / ACME").join() === "n:jobloggs,n:acme" && brokerNameParts("Northwind").length === 0, "a two-part name offers each part; a plain name offers none");
ok(brokerTextKeys("Anonymous").length === 0 && brokerTextKeys("").length === 0 && brokerTextKeys(null).length === 0, "nobody is not a broker");

console.log("one broker, three sources");
const index: BrokerIndex = { byAlias: new Map([["d:northwind.test", "B1"], ["p:201001234567", "B1"], ["n:northwind", "B1"], ["n:samsmith", "B1"], ["n:acme", "B2"]]) };
const viaMail = resolveBroker(index, senderCandidates({ from: '"Sam Smith" <ops@northwind.test>', company: "Northwind Chartering S.A" }));
const viaWa = resolveBroker(index, senderCandidates({ from: "+20 100 123 4567", name: "Sam" }));
const viaBook = resolveBroker(index, senderCandidates({ brokerText: "Northwind (Sam) 2.5% here" }));
const viaPerson = resolveBroker(index, senderCandidates({ brokerText: "Sam Smith" }));
ok(viaMail.brokerId === "B1" && viaMail.via === "d:northwind.test", "email: by the mail domain");
ok(viaWa.brokerId === "B1" && viaWa.via === "p:201001234567", "WhatsApp: by the number");
ok(viaBook.brokerId === "B1" && viaBook.via === "n:northwind", "workbook: by the name in the cell");
ok(viaPerson.brokerId === "B1", "a contact's name the list knows resolves too");
ok(resolveBroker(index, senderCandidates({ brokerText: "Jo Bloggs / ACME" })).brokerId === "B2", "a part of a two-part name that is a known broker resolves");
ok(resolveBroker(index, senderCandidates({ from: "desk@unknown.test" })).brokerId === null, "an unknown sender resolves to nobody — nothing is guessed");
ok(resolveBroker(null, ["n:northwind"]).brokerId === null, "no list, no broker");

{
  const base = { commodity_id: "c-wheat", load_port_locode: "BGVAR", disch_port_locode: "TRMER", qty_min_mt: 5000, qty_max_mt: 5000 };
  const mail: RawRow = { _SRC_FROM: "ops@northwind.test" }, wa: RawRow = { _SRC_FROM: "+201001234567", _SRC_NAME: "Sam" }, book: RawRow = {};
  settleSender(mail, { ...base, source_company: "Northwind Chartering S.A", broker: "whatever the model wrote" }, index);
  settleSender(wa, { ...base }, index);
  settleSender(book, { ...base, broker: "Northwind (Sam) 2.5% here" }, index);
  const k = [mail, wa, book].map((raw, i) => identityFromPayload([{ ...base }, { ...base }, { ...base, broker: "Northwind (Sam) 2.5% here" }][i], raw)!.key);
  ok(k[0] === k[1] && k[1] === k[2] && k[0].includes("|b:B1|"), "the same cargo has ONE identity whether it came by email, WhatsApp or the workbook", k.join("  /  "));
  ok(mail["BROKER_ENTITY_ID"] === "B1" && book["BROKER_ENTITY_ID"] === "B1", "the listing records which broker it was built on");
  const stranger: RawRow = { _SRC_FROM: "desk@unknown.test" };
  settleSender(stranger, { ...base, broker: "Northwind" }, index);
  ok(stranger["_SENDER_KEY"] === "d:unknown.test" && !stranger["BROKER_ENTITY_ID"], "an unlinked sender gets a provisional key; the model's broker text is NOT used to link it");
  ok(provisionalSender({ brokerText: "Globex (Al) 1.25%" }) === "n:globex" && provisionalSender({}) === "", "a workbook's unknown broker waits under its name; a row naming nobody waits under nothing");
}

console.log("the load plan");
{
  const vault = [
    { ref: "CM-001", broker: "Northwind", contact: "Sam Smith" }, { ref: "CM-002", broker: "Northwind", contact: "Sam Smith" },
    { ref: "CM-003", broker: "Acme Shipping", contact: "Jo" }, { ref: "CM-004", broker: "Anonymous", contact: "" },
    { ref: "CM-005", broker: "Capt. Ada Lovelace", contact: "" },
  ];
  const platform = [
    { ref: "CM-001", broker: "Northwind (Sam) 2.5% here" },                       // learned by reference
    { ref: "CM-003", broker: "ACME / Jo Bloggs (1.25%) ops@acme.test" },          // by reference, with an address
    { ref: "ADM-1", broker: "Northwind (Sam) 3.75% TTL" },                        // same head → already known
    { ref: "ADM-2", broker: "Acme Shipping & Agency Services" },                  // a longer name that starts with a known one
    { ref: "ADM-3", broker: "Capt. Ada LOVELACE (2.5%)" },                        // case only
    { ref: "ADM-4", broker: "Globex (Al) 1.25%" }, { ref: "ADM-5", broker: "Globex (Al) 2.5% here" },   // not in the vault
    { ref: "EM-1", broker: "whatever", sourceCompany: "Northwind Chartering S.A", from: "Sam <ops@northwind.test>" },
    { ref: "EM-2", broker: null, sourceCompany: "initech.test", from: "desk@initech.test" },
    { ref: "CM-004", broker: "Anonymous" },
  ];
  const plan = planBrokerLoad("test", vault, platform);
  const of = (key: string) => plan.aliases.find((a) => a.alias_key === key)?.broker;
  ok(plan.report.vaultEntities === 3 && !plan.entities.some((e) => /anonymous/i.test(e.name)), "the vault's brokers are entries; Anonymous is not a broker");
  ok(of("n:northwind") === "Northwind" && of("n:acmeshipping") === "Acme Shipping", "each is known by its own name");
  ok(of("d:acme.test") === "Acme Shipping" && of("n:acmejobloggs") === "Acme Shipping", "the platform's spelling and address are learned by reference");
  ok(of("n:samsmith") === "Northwind" && of("n:jo") === undefined, "a full contact name of one broker is an alias; a first name alone is not");
  ok(of("n:acmeshippingagencyservices") === "Acme Shipping", "a longer spelling that starts with a known name is consolidated onto it");
  ok(of("n:captadalovelace") === "Capt. Ada Lovelace", "a difference of case is the same broker");
  ok(plan.entities.some((e) => e.name === "Globex" && e.source === "platform") && of("n:globex") === "Globex" && plan.report.platformEntities >= 1,
    "a broker the vault does not know is KEPT as a new entry, its spellings consolidated (owner ruling)");
  ok(of("d:northwind.test") === "Northwind", "a mail domain named like a broker is that broker's");
  ok(plan.report.unlinkedDomains.includes("initech.test") || plan.entities.some((e) => /initech/i.test(e.name)), "a domain nothing explains is listed (or kept under its own entry), never attached to a guess");
  ok(new Set(plan.aliases.map((a) => a.alias_key)).size === plan.aliases.length, "one key, one broker — no alias is planned twice");
  const again = planBrokerLoad("test", [...vault, { ref: "CM-009", broker: "Northwind Two", contact: "Sam Smith" }], platform);
  ok(again.aliases.find((a) => a.alias_key === "n:samsmith") === undefined, "a contact two brokers share is nobody's alias");
}

console.log("the workbook must not double a cargo the mail sync listed");
{
  const emailRow = recordsToSheets([{ cargo_type: "Dry Bulk", commodity: "Wheat", qty_min_mt: 5000, qty_max_mt: 5000, load_port: "Varna", disch_port: "Mersin", __src: { from: "ops@northwind.test", subject: "s", date: NOW, text: "…", msgId: "1" } }], [])[0].rows[0];
  const mail: RawRow = { ...emailRow, LOAD_LOCODE: "BGVAR", DISCH_LOCODE: "TRMER", COMMODITY_ID: "c-wheat" };
  settleSender(mail, mapRow(spec, mail).payload, index);
  const id = identityFromPayload(mapRow(spec, mail).payload, mail)!;
  const live: LiveTwin = { ref: "EM-LIVE0001", identity_key: id.key, identity_near: nearKey(id), last_seen: "2026-11-22T09:00:00.000Z", laycan_from: null, rev_no: 1, notes: null };
  const book = (): RawRow => { const r: RawRow = { REF: "CM-900", CARGO_TYPE: "Dry Bulk", COMMODITY: "Wheat", COMMODITY_ID: "c-wheat", QTY_MIN_MT: 5000, QTY_MAX_MT: 5000, LOAD_LOCODE: "BGVAR", DISCH_LOCODE: "TRMER", BROKER: "Northwind (Sam) 2.5% here" }; settleSender(r, mapRow(spec, r).payload, index); return r; };

  const held = planCargoIdentity([book()], spec, [live], { ...opts, liveRefs: new Set() });
  ok(held.rows[0]["_DUP_OF"] === "EM-LIVE0001" && held.rows[0]["_DUP_KIND"] === "same" && held.outcome.held === 1 && held.rows[0]["REF"] === "CM-900", "a NEW workbook row for a cargo already listed by mail is held; its reference is untouched");
  const s = buildStagedRow(spec, held.rows[0], 1, new Map());
  ok(s.classification === "invalid" && s.flags.some((f) => f.level === "error" && /already listed as EM-LIVE0001/.test(f.msg)), "it is staged invalid and says which listing it doubles");
  ok(buildStagedRow(spec, { ...held.rows[0], _DUP_DECISION: "keep" } as RawRow, 1, new Map()).classification === "new", "Keep both releases it");

  const own = planCargoIdentity([book()], spec, [live], { ...opts, liveRefs: new Set(["CM-900"]) });
  ok(!own.rows[0]["_DUP_OF"] && own.outcome.held === 0, "a workbook row whose own reference is already live just updates its listing");
  const old = planCargoIdentity([book()], spec, [{ ...live, last_seen: "2026-09-01T00:00:00.000Z" }], { ...opts, liveRefs: new Set() });
  ok(!old.rows[0]["_DUP_OF"], "a twin last seen outside the window is a different order");
  const other: RawRow = { ...book(), BROKER: "Acme" }; settleSender(other, mapRow(spec, other).payload, index);
  ok(!planCargoIdentity([other], spec, [live], { ...opts, liveRefs: new Set() }).rows[0]["_DUP_OF"], "the same cargo from another broker is its own listing");

  // and the other way round: mail arrives after the workbook listed it → it continues the workbook's listing
  const viaBookFirst = planCargoIdentity([{ ...mail }], spec, [{ ...live, ref: "CM-900" }], opts);
  ok(viaBookFirst.rows[0]["REF"] === "CM-900" && viaBookFirst.outcome.recirculated === 1 && viaBookFirst.rows[0]["ASB_REV_NO"] === 2, "a circular for a cargo the workbook already listed continues that listing under the broker's reference");
  const wb: RawRow = { REF: "CM-901", REV_NO: 7, COMMODITY: "Wheat", CARGO_TYPE: "Dry Bulk", QTY_MIN_MT: 1, QTY_MAX_MT: 1 };
  ok(!("rev_no" in mapRow(spec, wb).payload), "the workbook's own REV_NO column does not overwrite the platform's revision");
}

console.log("the same file again");
{
  ok(["draft", "gated", "gate_failed", "committing", "committed", "partial"].every(standsForItsFile) && !standsForItsFile("failed") && !standsForItsFile("undone") && !standsForItsFile(null),
    "a batch in Review or committed stands for its file; a failed or undone one does not");
  const p = { batchId: "b", label: "UP-2026-11-24", fileName: "vault.xlsx", createdAt: "2026-11-24T15:34:29Z", committedAt: "2026-11-24T16:00:00Z" };
  ok(/already synced/.test(repeatUploadMessage({ ...p, status: "committed" })) && /2026-11-24 16:00 UTC/.test(repeatUploadMessage({ ...p, status: "committed" })), "committed: says it was synced, and when");
  ok(/waiting in Review/.test(repeatUploadMessage({ ...p, status: "gated", committedAt: null })), "still in Review: points at that batch");
  ok(/partly committed/.test(repeatUploadMessage({ ...p, status: "partial" })), "partly committed: says to finish it");
  const route = readFileSync("app/api/upload/cargomap/route.ts", "utf8").replace(/\r\n/g, "\n");
  const iCheck = route.indexOf("await findPriorUpload(supabase, fileSha256)"), iParse = route.indexOf("new XlsxSource(buffer)"), iQueue = route.indexOf("await enqueueUploadJob(");
  ok(iCheck > 0 && iCheck < iParse && iCheck < iQueue && /form\.get\("force"\) === "1"/.test(route) && /status: 409/.test(route), "the route checks BEFORE parsing or queueing, answers 409, and honours force=1");
  ok(/fileSha256,\n\s*\}\);/.test(route) && /fileSha256: job\.checksum_sha256/.test(readFileSync("lib/sync/upload-jobs.ts", "utf8")), "the checksum is recorded on the batch on both the inline and the queued path");
}

console.log(`\n${pass} passed, ${fail} failed`);
if (fail) process.exit(1);

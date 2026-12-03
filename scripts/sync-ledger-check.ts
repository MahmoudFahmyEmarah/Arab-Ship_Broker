/**
 * Data Sync · message ledger checks (no network, no database). Run:  npx tsx scripts/sync-ledger-check.ts
 *  - a message is identified by its RFC Message-ID, else by what it says — never by the IMAP UID
 *  - processed mail is skipped, mail whose batch failed or was undone is staged again from the stored extraction,
 *    and only new mail (or an explicit re-extract) reaches the model
 *  - through runEmailSync: a second read of the same page makes NO model call and stages nothing
 */
import { baseMsgId, ledgerDecision, ledgerRows, messageKey, planPage, type LedgerEntry } from "@/lib/sync/email/ledger";
import { cargoKey, runEmailSync, type RunDeps } from "@/lib/sync/email/run";
import type { CargoRecord, EmailMsg, SyncEvent } from "@/lib/sync/email/types";
import type { SupabaseClient } from "@supabase/supabase-js";

let pass = 0, fail = 0;
const ok = (c: boolean, label: string, extra = "") => { if (c) { pass++; console.log(`  ok   ${label}`); } else { fail++; console.error(` FAIL  ${label}${extra ? ` — ${extra}` : ""}`); } };

const mail = (id: string, over: Partial<EmailMsg> = {}): EmailMsg => ({ id, from: "Desk <chartering@firm-a.com>", subject: `circular ${id}`, date: "2026-11-20T08:00:00.000Z", text: `5000 mt wheat Varna/Mersin ${id}`, ...over });
const entry = (over: Partial<LedgerEntry> = {}): LedgerEntry => ({ message_key: "k", extraction: { cargo: [{ commodity: "Wheat" }], vessels: [] }, cargo_count: 1, vessel_count: 0, last_batch_id: "b1", batch_status: "committed", ...over });

async function main() {
  console.log("message key");
  ok(messageKey(mail("101", { messageId: "<ABC@mail.firm-a.com>" })) === "mid:abc@mail.firm-a.com", "the RFC Message-ID is the key (brackets and case dropped)");
  ok(messageKey(mail("101", { messageId: "<x@y>" })) === messageKey(mail("999", { messageId: "<x@y>" })), "the same message under another IMAP UID is the same message");
  ok(messageKey(mail("101")).startsWith("sha:") && messageKey(mail("101")) === messageKey({ ...mail("555"), subject: "circular 101", text: "5000 mt wheat Varna/Mersin 101" }), "without a Message-ID the content decides, not the UID");
  ok(messageKey(mail("101")) !== messageKey(mail("102")), "different content is a different message");
  ok(baseMsgId("1234#p2") === "1234" && baseMsgId("1234") === "1234", "a long-digest part belongs to its message");

  console.log("decision");
  ok(ledgerDecision(null) === "classify", "a message the ledger has never seen is read by the model");
  for (const st of ["draft", "gated", "gate_failed", "committing", "committed", "partial"]) ok(ledgerDecision(entry({ batch_status: st })) === "skip", `rows in a ${st} batch → skipped`);
  for (const st of ["failed", "undone"]) ok(ledgerDecision(entry({ batch_status: st })) === "restage", `a ${st} batch → staged again from the stored extraction`);
  ok(ledgerDecision(entry({ last_batch_id: null, batch_status: null })) === "restage", "classified but never staged (staging failed) → staged from the ledger, no second read");
  ok(ledgerDecision(entry({ batch_status: null })) === "restage", "its batch was deleted → staged again from the ledger");
  ok(ledgerDecision(entry({ cargo_count: 0, vessel_count: 0, last_batch_id: null, batch_status: null })) === "skip", "a message that held nothing is not read again");
  ok(ledgerDecision(entry(), { reextract: true }) === "classify", "re-extract reads even committed mail again");
  ok(ledgerDecision(entry(), { skipProcessed: false }) === "classify", "with the skip switch off every message is read");

  console.log("page plan");
  {
    const emails = [mail("1"), mail("2"), mail("3"), mail("4")];
    const ledger = new Map<string, LedgerEntry>([
      [messageKey(emails[0]), entry({ batch_status: "committed" })],
      [messageKey(emails[1]), entry({ batch_status: "failed", extraction: { cargo: [{ commodity: "Corn", qty_max_mt: 3000 }], vessels: [{ vessel_name: "KAPITAN" }] } })],
      [messageKey(emails[2]), entry({ cargo_count: 0, vessel_count: 0, extraction: { cargo: [], vessels: [] }, last_batch_id: null, batch_status: null })],
    ]);
    const plan = planPage(emails, ledger);
    ok(plan.toClassify.length === 1 && plan.toClassify[0].id === "4", "only the unseen message goes to the model");
    ok(plan.skipped === 2 && plan.restaged === 1, "two skipped (committed, empty), one restaged (failed batch)");
    ok(plan.restagedCargo.length === 1 && plan.restagedCargo[0].commodity === "Corn" && plan.restagedCargo[0].__src?.msgId === "2", "the restaged cargo carries its source message again");
    ok(plan.restagedVessels.length === 1 && plan.restagedVessels[0].__src?.from === emails[1].from, "the restaged vessel too");
    ok(planPage(emails, ledger, { reextract: true }).toClassify.length === 4, "re-extract sends the whole page to the model");
  }

  console.log("what is stored");
  {
    const emails = [mail("7"), mail("8")];
    const keyById = new Map(emails.map((e) => [e.id, messageKey(e)]));
    const cargo: CargoRecord[] = [
      { commodity: "Wheat", __src: { from: "x", subject: "s", date: null, text: "long source text", msgId: "7#p2" } },
      { commodity: "Corn", __src: { from: "x", subject: "s", date: null, text: "t", msgId: "7" } },
    ];
    const rows = ledgerRows(emails, cargo, [], keyById, "circ@test") as { message_key: string; extraction: { cargo: Record<string, unknown>[]; vessels: unknown[] }; extractor_version: string; mailbox: string }[];
    ok(rows.length === 2, "one ledger row per message read, including the one that held nothing");
    ok(rows[0].extraction.cargo.length === 2 && rows[1].extraction.cargo.length === 0, "records from every part of a long digest go to their message");
    ok(rows[0].extraction.cargo.every((c) => !("__src" in c)), "the source text is not stored twice (it is re-attached on restage)");
    ok(!!rows[0].extractor_version && rows[0].mailbox === "circ@test", "the extractor version and mailbox are recorded");
  }

  console.log("in-run key");
  {
    const src = { from: "chartering@firm-a.com", subject: "s", date: null, text: "t" };
    const a: CargoRecord = { commodity: "Wheat", qty_min_mt: 2700, qty_max_mt: 3300, load_port: "Manfredonia", load_zone: "ADRIATIC", disch_port: "1 sp Greece", disch_zone: "E.MED", laycan_from: "2026-09-21", laycan_to: "2026-09-25", __src: src };
    const b: CargoRecord = { ...a, disch_port: "Greece", disch_zone: null, laycan_to: null };
    ok(cargoKey(a) === cargoKey(b), "the overlap of two parts collapses even when the zone and laycan end are worded differently");
    ok(cargoKey(a) !== cargoKey({ ...a, laycan_from: "2026-10-05" }), "two shipments in one message (different laycan start) stay two");
    ok(cargoKey({ commodity: null, load_port: null, notes: "x" }) === cargoKey({ commodity: null, load_port: null, notes: "y" }), "a record with no identity still has a literal key");
  }

  console.log("through runEmailSync");
  {
    // an in-memory ledger behind the run's four ledger collaborators
    const store = new Map<string, LedgerEntry>();
    const batchStatus = new Map<string, string>();
    const cfg = { imap_host: "imap.test", imap_port: 993, username: "circ@test", folder: "INBOX", search_query: "", is_enabled: true };
    const supabase = {
      from: () => ({ select: () => ({ maybeSingle: async () => ({ data: cfg, error: null }) }) }),
      rpc: async (fn: string) => (fn === "get_email_password" ? { data: "pw", error: null } : { data: null, error: null }),
    } as unknown as SupabaseClient;
    const page = [mail("11", { messageId: "<m11@x>" }), mail("12", { messageId: "<m12@x>" }), mail("13", { messageId: "<m13@x>" })];
    let modelReads = 0, stagedCargo = 0, batches = 0;
    const deps = (): Partial<RunDeps> => ({
      claimSyncRun: async (_sb, _s, label) => ({ claimed: true, leaseToken: "tok", leaseOwner: label, leaseUntil: new Date(Date.now() + 60_000) }),
      getEmailCheckpoint: async () => ({ lastSyncAt: new Date("2026-11-19T00:00:00Z"), uidValidity: null, lastUid: null, leaseOwner: null, leaseUntil: null }),
      setEmailCheckpoint: async () => {},
      releaseSyncRun: async () => {},
      fetchCirculars: async () => ({ messages: page, newestAt: new Date("2026-11-20T09:00:00Z"), hasMore: false, mode: "date" as const, uidValidity: 1, lastUid: 13, waiting: page.length }),
      classifyAll: async (_sb, emails) => {
        modelReads += emails.length;
        // message 13 holds nothing
        const cargo = emails.filter((e) => e.id !== "13").map((e) => ({ commodity: "Wheat", load_port: "Varna", qty_max_mt: 5000, __src: { from: e.from, subject: e.subject, date: e.date, text: e.text, msgId: e.id } }));
        return { cargo, vessels: [], failed: 0, firstError: null, deadlineOnly: false };
      },
      stageAndFinish: async (_sb, cargo) => { stagedCargo += cargo.length; batches += 1; const id = `batch-${batches}`; batchStatus.set(id, "gated"); return { batchId: id, totals: { new: cargo.length, updated: 0, unchanged: 0, invalid: 0, errors: 0 }, gate: null } as never; },
      skipProcessedSetting: async () => true,
      loadLedger: async (_sb, keys) => new Map(keys.filter((k) => store.has(k)).map((k) => { const e = store.get(k)!; return [k, { ...e, batch_status: e.last_batch_id ? batchStatus.get(e.last_batch_id) ?? null : null }]; })),
      recordExtractions: async (_sb, rows) => { for (const r of rows as { message_key: string; extraction: { cargo: CargoRecord[]; vessels: [] } }[]) store.set(r.message_key, { message_key: r.message_key, extraction: r.extraction, cargo_count: r.extraction.cargo.length, vessel_count: 0, last_batch_id: store.get(r.message_key)?.last_batch_id ?? null, batch_status: null }); },
      markLedgerBatch: async (_sb, keys, batchId) => { for (const k of keys) { const e = store.get(k); if (e) e.last_batch_id = batchId; } },
    });
    const run = async (extra: { reextract?: boolean } = {}) => { const events: SyncEvent[] = []; await runEmailSync({ supabase, emit: (e) => { events.push(e); }, owner: "admin:x", since: new Date("2026-11-19T00:00:00Z"), ...extra, deps: deps() }); return events; };

    await run();
    ok(modelReads === 3 && stagedCargo === 2 && batches === 1, "first read: 3 messages to the model, 2 cargo staged in one batch", `${modelReads}/${stagedCargo}/${batches}`);
    ok(store.size === 3, "all three messages are in the ledger, including the empty one");

    const second = await run();
    ok(modelReads === 3, "second read of the same mail: NO model call", String(modelReads));
    ok(stagedCargo === 2 && batches === 1, "…and nothing staged again");
    ok(second.some((e) => e.type === "empty" && /already processed/.test(e.message)), "…the run says the mail was already processed");

    batchStatus.set("batch-1", "failed");
    await run();
    ok(modelReads === 3, "after the batch failed: still no model call");
    ok(stagedCargo === 4 && batches === 2, "…the two cargo are staged again from the ledger", `${stagedCargo}/${batches}`);

    await run({ reextract: true });
    ok(modelReads === 6, "re-extract reads all three with the model again", String(modelReads));
  }

  console.log(`\n${pass} passed, ${fail} failed`);
  if (fail) process.exit(1);
}

let finished = false;
process.on("beforeExit", () => { if (!finished) { console.error("FAIL  the check ended before its summary (an unsettled promise)"); process.exit(1); } });
main().then(() => { finished = true; }, (e) => { console.error(e); process.exit(1); });

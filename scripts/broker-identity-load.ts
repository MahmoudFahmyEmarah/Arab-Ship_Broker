/**
 * Data Sync · load the controlled broker list and give stored listings their identity keys.
 *
 *   node --import tsx scripts/broker-identity-load.ts --vault <CargoMap.xlsx> [--apply] [--allow-host <host>]
 *                                                     [--skip-brokers] [--skip-identity] [--out <dir>]
 *
 * DRY RUN BY DEFAULT: it reads, plans and writes two files for a person to read, and changes nothing.
 *   <out>/broker-plan.json        the brokers and aliases it would load (contains broker names — keep it out of git)
 *   <out>/duplicate-report.csv    stored listings that share one identity (the same cargo listed more than once)
 * With --apply it then calls fn_broker_load and fn_sync_backfill_identity (migration 20261124140000).
 *
 * WHICH DATABASE: only the one named by SYNC_LOAD_SUPABASE_URL + SYNC_LOAD_SERVICE_ROLE_KEY. It deliberately
 * does NOT read .env.local (the main checkout's .env.local is production). A host that is not loopback is
 * refused unless it is named again with --allow-host, so the target is always typed by the operator.
 *
 * Why a script and not a migration: broker names are personal data. The list is taken from the vault workbook
 * at run time and never committed (owner ruling, 25 Nov 2026).
 */
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { createClient, type SupabaseClient } from "@supabase/supabase-js";
import { XlsxSource } from "@/lib/sync/xlsx-source";
import { fetchBrokerIndex, planBrokerLoad, type BrokerIndex, type PlatformBrokerRow, type VaultBrokerRow } from "@/lib/sync/broker";
import { settleSender } from "@/lib/sync/dedup";
import { identityFromPayload, nearKey } from "@/lib/sync/identity";
import { fetchPortIndex, resolvePortLocode } from "@/lib/sync/ports";
import type { RawRow } from "@/lib/sync/types";

const arg = (name: string): string | null => { const i = process.argv.indexOf(name); return i > 0 && process.argv[i + 1] && !process.argv[i + 1].startsWith("--") ? process.argv[i + 1] : null; };
const has = (name: string) => process.argv.includes(name);
const die = (msg: string): never => { console.error(`STOP  ${msg}`); process.exit(2); };
const str = (v: unknown): string | null => (typeof v === "string" && v.trim() ? v.trim() : null);

const LISTING_COLS = "id, ref, broker, source_company, commodity_id, commodity_name, load_port_locode, load_port_name, disch_port_locode, disch_port_name, qty_min_mt, qty_max_mt, laycan_from, status, identity_key, broker_entity_id";
type Listing = Record<string, string | number | null> & { id: string; ref: string | null };

async function pageAll<T>(q: (from: number, to: number) => PromiseLike<{ data: unknown; error: { message: string } | null }>): Promise<T[]> {
  const out: T[] = [];
  for (let from = 0; ; from += 1000) {
    const { data, error } = await q(from, from + 999);
    if (error) die(`read failed: ${error.message}`);
    const rows = (data ?? []) as T[];
    out.push(...rows);
    if (rows.length < 1000) return out;
  }
}

async function main() {
  const url = process.env.SYNC_LOAD_SUPABASE_URL ?? "", key = process.env.SYNC_LOAD_SERVICE_ROLE_KEY ?? "";
  if (!url || !key) die("set SYNC_LOAD_SUPABASE_URL and SYNC_LOAD_SERVICE_ROLE_KEY for the database to load (this script never reads .env.local)");
  const host = new URL(url).hostname;
  const loopback = /^(localhost|127\.0\.0\.1|\[?::1\]?|host\.docker\.internal)$/i.test(host);
  if (!loopback && arg("--allow-host") !== host) die(`${host} is not a local database. To run against it, name it: --allow-host ${host}`);
  const apply = has("--apply");
  const outDir = arg("--out") ?? "tmp/broker-load";
  mkdirSync(outDir, { recursive: true });
  console.log(`target ${host} · ${apply ? "APPLY" : "dry run (nothing is written to the database)"}`);
  const sb: SupabaseClient = createClient(url, key, { auth: { persistSession: false } });

  const listings = await pageAll<Listing>((a, b) => sb.from("cargo_listings").select(LISTING_COLS).order("id").range(a, b));
  // the sender's address of a circular is on its staged row, not on the listing
  const staged = await pageAll<{ business_key: string | null; raw: RawRow | null }>((a, b) =>
    sb.from("sync_staged_row").select("business_key, raw").eq("sheet", "cargo").in("source", ["email", "whatsapp"]).order("created_at").range(a, b));
  const headerOf = new Map<string, { from: string | null; name: string | null }>();
  for (const s of staged) if (s.business_key) headerOf.set(s.business_key, { from: str(s.raw?._SRC_FROM), name: str(s.raw?._SRC_NAME) });
  console.log(`read ${listings.length} listings, ${headerOf.size} circular headers`);

  // ── 1 · the broker list ────────────────────────────────────────────────────
  let planIndex: BrokerIndex | null = null;
  if (!has("--skip-brokers")) {
    const vaultPath = arg("--vault") ?? die("--vault <CargoMap.xlsx> is required (or --skip-brokers)");
    const sheets = await new XlsxSource(readFileSync(vaultPath as string)).parse();
    const cargo = sheets.find((s) => s.sheet === "cargo")?.rows ?? die("the workbook has no cargo sheet");
    const vault: VaultBrokerRow[] = (cargo as RawRow[]).flatMap((r) => {
      const ref = str(r["REF"]), broker = str(r["BROKER"]);
      return ref && broker ? [{ ref, broker, contact: str(r["BROKER_CONTACT"]) }] : [];
    });
    const platform: PlatformBrokerRow[] = listings.map((l) => ({
      ref: l.ref, broker: str(l.broker), sourceCompany: str(l.source_company), from: l.ref ? headerOf.get(l.ref)?.from ?? null : null,
    }));
    const label = new Date().toISOString().slice(0, 10);
    const plan = planBrokerLoad(label, vault, platform);
    writeFileSync(join(outDir, "broker-plan.json"), JSON.stringify(plan, null, 2));
    const r = plan.report;
    console.log(`brokers: ${r.vaultEntities} from the vault + ${r.platformEntities} kept from the platform · ${r.aliases} aliases (${r.byReference} learned by reference, ${r.byRule} consolidated by rule)`);
    if (r.conflicts.length) console.log(`  ${r.conflicts.length} alias(es) NOT given because another broker has them — see broker-plan.json → report.conflicts`);
    if (r.unlinkedDomains.length) console.log(`  mail domains no broker explains (they will wait in the sender queue): ${r.unlinkedDomains.join(", ")}`);
    if (apply) {
      const { data, error } = await sb.rpc("fn_broker_load", { p_plan: { label: plan.label, entities: plan.entities, aliases: plan.aliases } });
      if (error) die(`fn_broker_load: ${error.message}`);
      console.log(`  loaded: ${JSON.stringify(data)}`);
    } else {
      // a dry run keys the listings on the PLANNED brokers, so the duplicate report below is what the load would give
      planIndex = { byAlias: new Map(plan.aliases.map((a) => [a.alias_key, `planned:${a.broker}`])) };
    }
  }

  // ── 2 · identity keys for the stored listings ──────────────────────────────
  if (!has("--skip-identity")) {
    const brokers = planIndex ?? await fetchBrokerIndex(sb);
    const ports = await fetchPortIndex(sb);
    const resolve = ports ? (t: string) => resolvePortLocode(t, ports) : undefined;
    const rows: { id: string; identity_key: string; identity_near: string; broker_entity_id: string; sender_key: string }[] = [];
    const groups = new Map<string, Listing[]>();
    let withBroker = 0;
    for (const l of listings) {
      const head = l.ref ? headerOf.get(l.ref) : undefined;
      const raw: RawRow = { _SRC_FROM: head?.from ?? null, _SRC_NAME: head?.name ?? null };
      const payload = l as unknown as RawRow;
      settleSender(raw, payload, brokers);
      const id = identityFromPayload(payload, raw, resolve);
      const brokerId = str(raw["BROKER_ENTITY_ID"]);
      if (brokerId) withBroker += 1;
      rows.push({ id: l.id, identity_key: id?.key ?? "", identity_near: id ? nearKey(id) ?? "" : "", broker_entity_id: brokerId && !brokerId.startsWith("planned:") ? brokerId : "", sender_key: str(raw["SENDER_KEY"]) ?? "" });
      if (id) (groups.get(id.key) ?? groups.set(id.key, []).get(id.key)!).push(l);
    }
    const keyed = rows.filter((r) => r.identity_key).length;
    const dup = [...groups.entries()].filter(([, g]) => g.length > 1).sort((a, b) => b[1].length - a[1].length);
    console.log(`identity: ${keyed} of ${listings.length} listings have one · ${withBroker} resolve to a controlled broker · ${dup.length} identities are held by more than one listing (${dup.reduce((a, [, g]) => a + g.length, 0)} listings)`);
    const csv = ["identity_key,listings,refs,commodity,load,discharge,qty_min,qty_max,statuses,adm_mirrors_vault"];
    const q = (v: unknown) => `"${String(v ?? "").replace(/"/g, '""')}"`;
    for (const [identityKey, g] of dup) {
      const refs = g.map((l) => l.ref ?? "").join(" ");
      const mirrors = g.some((l) => /^ADM-/.test(l.ref ?? "")) && g.some((l) => /^(CM|P|OUT)-/.test(l.ref ?? ""));
      const first = g[0];
      csv.push([q(identityKey), g.length, q(refs), q(first.commodity_name), q(first.load_port_name ?? first.load_port_locode), q(first.disch_port_name ?? first.disch_port_locode), first.qty_min_mt ?? "", first.qty_max_mt ?? "", q([...new Set(g.map((l) => l.status))].join(" ")), mirrors ? "yes" : "no"].join(","));
    }
    writeFileSync(join(outDir, "duplicate-report.csv"), csv.join("\n") + "\n");
    console.log(`  wrote ${join(outDir, "duplicate-report.csv")} — nothing is merged by this script; the report is for a ruling`);
    if (apply) {
      let written = 0;
      for (let i = 0; i < rows.length; i += 500) {
        const { data, error } = await sb.rpc("fn_sync_backfill_identity", { p_rows: rows.slice(i, i + 500) });
        if (error) die(`fn_sync_backfill_identity: ${error.message}`);
        written += Number(data ?? 0);
      }
      console.log(`  stored identity keys on ${written} listing(s)`);
    }
  }
  console.log(apply ? "DONE (applied)" : "DONE (dry run — rerun with --apply to write)");
}

let finished = false;
process.on("beforeExit", () => { if (!finished) { console.error("STOP  ended before its last line (an unsettled promise)"); process.exit(1); } });
main().then(() => { finished = true; }, (e) => { console.error(e); process.exit(1); });

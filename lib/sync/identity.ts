// Cargo identity — ONE definition of "the same cargo" for the whole pipeline.
//
// Until 24 Nov 2026 three copies of a nine-field hash (run.ts cargoKey, to-rows.ts provisionalRef,
// dupes.ts cargoIdentity) decided identity from the fields AS THE MODEL WORDED THEM, before ports and
// commodities were resolved. The same email read twice came back as "Greece" and "1 sp Greece", or with a
// laycan end on one read and none on the next, and minted a second reference: 56 of 115 re-read emails did.
//
// The key here follows the Classification Contract (T8):
//     load side | discharge side | commodity | sender | qty_min | qty_max
// built from RESOLVED facts — the LOCODE, the catalogue commodity, the sender taken from the message header —
// and never from the model's wording of a zone, a broker or a laycan. Pure functions: no database, no clock.

import { createHash } from "node:crypto";
import { commodityKey, splitPackaging } from "./commodity";
import { portKey } from "./ports";
import { parseSender } from "./sender";

export const IDENTITY_VERSION = "v1";

/** Defaults; the live values come from sync settings (owner, 24 Nov 2026). */
export const DEDUP_DEFAULTS = { windowDays: 21, qtyPct: 10, laycanDays: 3 } as const;
export interface DedupSettings { windowDays: number; qtyPct: number; laycanDays: number }

const alnum = (s: string) => s.toLowerCase().replace(/[^a-z0-9]+/g, "");

// "1 sp", "1sb", "1-2 sp", "2 safe berths", "1sp/1sb" — how many ports or berths, never which place.
const PORT_COUNT = /\b\d+\s*(?:[-–/]\s*\d+\s*)?(?:spb|sbp|sp|sb|sa|safe\s+(?:ports?|berths?|anchorages?))\b\.?/gi;

/** A free-text side split into its named places: "Mersin or Iskenderun" → ["Mersin", "Iskenderun"]. */
export function sideOptions(text: string): string[] {
  return text
    .replace(/\([^)]*\)/g, " ")       // bracketed draft notes: "Braila (6.5 m FW)"
    .replace(PORT_COUNT, " ")
    .split(/\s+(?:or|and)\s+|[/;,+]/i)
    .map((t) => t.trim())
    .filter(Boolean);
}

/**
 * One side of the voyage as a key. A resolved port is `L:<LOCODE>`. Anything else — an area, a country, a
 * list of options — is `A:<names>` with every name reduced to its LOCODE when `resolve` knows it, else to its
 * letters and digits, sorted, so "Mersin or Iskenderun" equals "Iskenderun or Mersin" and "1 sp Greece"
 * equals "Greece". Empty when the side names nothing.
 */
export function sideKey(
  locode: string | null | undefined,
  name: string | null | undefined,
  resolve?: (token: string) => string | null,
): string {
  const code = (locode ?? "").replace(/\s+/g, "").toUpperCase();
  if (code) return `L:${code}`;
  const parts = new Set<string>();
  for (const opt of sideOptions(String(name ?? ""))) {
    const hit = resolve ? resolve(opt) : null;
    const k = hit ? hit.replace(/\s+/g, "").toUpperCase() : alnum(portKey(opt));
    if (k) parts.add(k);
  }
  if (parts.size === 0) return "";
  const list = [...parts].sort();
  // one named place that resolves is that port, however it was written
  if (list.length === 1 && /^[A-Z]{5}$/.test(list[0])) return `L:${list[0]}`;
  return `A:${list.join("+")}`;
}

const FREEMAIL = /^(gmail|googlemail|hotmail|outlook|yahoo|ymail|icloud|me|live|msn|aol|proton|protonmail|mail|yandex|gmx|zoho)\./i;

/**
 * Who is circulating the cargo — the broker entity of the contract's key. Taken from the message header, in
 * order: the sender's company domain; a free-mail address in full; a phone number (WhatsApp); and only then a
 * name (the workbook's BROKER column). The model's `broker` field is never used: for one sender it returned the
 * person's name, the same name in capitals, and the firm's name on three reads.
 */
export function senderKey(from: string | null | undefined, pushName?: string | null, fallbackName?: string | null): string {
  const info = parseSender(from, pushName);
  if (info.domain && !FREEMAIL.test(info.domain)) return `d:${info.domain.toLowerCase()}`;
  if (info.email) return `e:${info.email}`;
  const digits = String(from ?? "").replace(/\D/g, "");
  if (digits.length >= 7) return `p:${digits}`;
  const name = alnum(String(fallbackName ?? "") || String(pushName ?? "") || String(from ?? ""));
  return name ? `n:${name}` : "";
}

export interface IdentityInput {
  loadLocode?: string | null;
  loadName?: string | null;
  dischLocode?: string | null;
  dischName?: string | null;
  commodityId?: string | null;
  commodityName?: string | null;
  sender?: string | null;          // a senderKey()
  qtyMin?: number | null;
  qtyMax?: number | null;
  resolve?: (token: string) => string | null;
}

export interface CargoIdentity {
  key: string;
  load: string;
  disch: string;
  commodity: string;
  sender: string;
  qtyMin: number | null;
  qtyMax: number | null;
}

const int = (v: unknown): number | null => {
  if (typeof v === "number") return Number.isFinite(v) ? Math.round(v) : null;
  if (typeof v !== "string") return null;
  const n = Number(v.replace(/[^\d.]/g, ""));
  return v.trim() && Number.isFinite(n) ? Math.round(n) : null;
};

/**
 * The identity of a cargo, or null when the row does not say enough to have one (no commodity, or neither
 * side named). A row without an identity is never merged with anything.
 */
export function cargoIdentity(i: IdentityInput): CargoIdentity | null {
  const commodity = i.commodityId
    ? `C:${String(i.commodityId).toLowerCase()}`
    : (() => { const k = commodityKey(splitPackaging(String(i.commodityName ?? "")).name); return k ? `N:${k}` : ""; })();
  const load = sideKey(i.loadLocode, i.loadName, i.resolve);
  const disch = sideKey(i.dischLocode, i.dischName, i.resolve);
  if (!commodity || (!load && !disch)) return null;
  const qtyMin = int(i.qtyMin), qtyMax = int(i.qtyMax);
  const sender = i.sender ?? "";
  return {
    key: [IDENTITY_VERSION, load, disch, commodity, sender, qtyMin ?? "", qtyMax ?? ""].join("|"),
    load, disch, commodity, sender, qtyMin, qtyMax,
  };
}

/** load | commodity | sender — the lookup key for possible duplicates; null when the load side or the sender is
 *  unknown (a near-duplicate needs both). Stored on the listing as identity_near. */
export function nearKey(id: CargoIdentity): string | null {
  return id.load && id.sender ? [id.load, id.commodity, id.sender].join("|") : null;
}

/** A stored identity_key back into its parts (the key is the only thing a live listing keeps). */
export function parseIdentityKey(key: string | null | undefined): CargoIdentity | null {
  const p = String(key ?? "").split("|");
  if (p.length !== 7 || p[0] !== IDENTITY_VERSION) return null;
  const n = (s: string) => (s === "" ? null : Number(s));
  return { key: String(key), load: p[1], disch: p[2], commodity: p[3], sender: p[4], qtyMin: n(p[5]), qtyMax: n(p[6]) };
}

/**
 * A stored key with one part replaced when it equals `from` (parts are counted from 1, as in SQL's split_part).
 * The same rule as public.fn_identity_swap (migration 20261125100000): the commodity part of identity_key is 4
 * and its sender part 5; in identity_near they are 2 and 3. Anything else comes back unchanged.
 */
export function swapIdentityPart(key: string | null | undefined, pos: number, from: string | null | undefined, to: string | null | undefined): string | null {
  if (key == null) return null;
  if (!from || !to) return key;
  const p = key.split("|");
  if (p[pos - 1] !== from) return key;
  p[pos - 1] = to;
  return p.join("|");
}

type Row = Record<string, unknown>;
const str = (v: unknown): string | null => (typeof v === "string" && v.trim() ? v.trim() : null);

/** Identity of a mapped cargo payload (canonical column names), with the source keys of its raw row. */
export function identityFromPayload(payload: Row, raw: Row = {}, resolve?: (token: string) => string | null): CargoIdentity | null {
  return cargoIdentity({
    loadLocode: str(payload.load_port_locode), loadName: str(payload.load_port_name),
    dischLocode: str(payload.disch_port_locode), dischName: str(payload.disch_port_name),
    commodityId: str(payload.commodity_id), commodityName: str(payload.commodity_name),
    // staging settles the sender first (lib/sync/dedup.ts): the controlled broker's id when an alias knows the
    // sender, else the provisional key it is queued under. Without that, the header (or the broker cell) decides.
    sender: str(raw._SENDER_KEY) ?? senderKey(str(raw._SRC_FROM), str(raw._SRC_NAME), str(payload.source_company) ?? str(payload.broker)),
    qtyMin: int(payload.qty_min_mt), qtyMax: int(payload.qty_max_mt),
    resolve,
  });
}

/** Identity of an extracted record before staging (no LOCODE or catalogue link yet). */
export function identityFromRecord(r: {
  commodity?: string | null; qty_min_mt?: number | null; qty_max_mt?: number | null;
  load_port?: string | null; disch_port?: string | null; broker?: string | null;
  __src?: { from?: string | null; name?: string | null };
}): CargoIdentity | null {
  return cargoIdentity({
    loadName: r.load_port, dischName: r.disch_port, commodityName: r.commodity,
    sender: senderKey(r.__src?.from, r.__src?.name, null),
    qtyMin: r.qty_min_mt ?? null, qtyMax: r.qty_max_mt ?? null,
  });
}

const day = (v: unknown): number | null => {
  const m = /^(\d{4})-(\d{2})-(\d{2})/.exec(typeof v === "string" ? v : "");
  return m ? Date.UTC(+m[1], +m[2] - 1, +m[3]) / 86_400_000 : null;
};

/** Days between two ISO days, or null when either is not a day (SPOT, PPT, empty). */
export function dayGap(a: unknown, b: unknown): number | null {
  const x = day(a), y = day(b);
  return x == null || y == null ? null : Math.abs(x - y);
}

/**
 * The reference of a cargo first seen on `epochDay`. Deterministic, and independent of wording: the same
 * identity first seen on the same day with the same laycan start always gets the same reference. The laycan
 * start only tells apart two orders that share a key inside one message (two shipments, two windows).
 */
export function mintRef(prefix: string, identityKey: string, epochDay: string, laycanFrom: string | null = null): string {
  const h = createHash("sha1").update(`${identityKey}|${epochDay}|${laycanFrom ?? ""}`).digest("hex").slice(0, 8).toUpperCase();
  return `${prefix}-${h}`;
}

/** Was the stored record seen recently enough that this is the same order circulating again? */
export function withinWindow(lastSeenIso: string | null | undefined, nowIso: string, windowDays: number): boolean {
  const a = Date.parse(String(lastSeenIso ?? "")), b = Date.parse(nowIso);
  if (Number.isNaN(a) || Number.isNaN(b)) return false;
  return b - a <= windowDays * 86_400_000;
}

export interface Candidate { ref: string; lastSeen: string | null; laycanFrom: string | null }

/**
 * Of the stored records that share an identity and were seen inside the window, the one this row continues:
 * the same laycan start if there is one, else the nearest, else the most recently seen. Null = a new order.
 */
export function pickRecirculated(cands: Candidate[], laycanFrom: string | null, nowIso: string, windowDays: number): Candidate | null {
  const live = cands.filter((c) => withinWindow(c.lastSeen, nowIso, windowDays));
  if (live.length === 0) return null;
  const scored = live.map((c) => ({ c, gap: dayGap(c.laycanFrom, laycanFrom) }));
  scored.sort((a, b) =>
    (a.gap ?? Number.MAX_SAFE_INTEGER) - (b.gap ?? Number.MAX_SAFE_INTEGER)
    || Date.parse(String(b.c.lastSeen ?? "")) - Date.parse(String(a.c.lastSeen ?? ""))
    || (a.c.ref < b.c.ref ? -1 : 1));
  return scored[0].c;
}

export interface NearSide { identity: CargoIdentity; laycanFrom: string | null }

/**
 * A possible duplicate: not the same identity, but the same sender offering the same commodity from the same
 * load side, in about the same size and window — typically one cargo that was split by discharge option, or
 * re-quoted with a changed quantity. These are HELD for a reviewer's Merge / Keep both, never merged alone.
 * A missing quantity or laycan on either side does not clear the pair (unknown is not different).
 */
export function isNearDuplicate(a: NearSide, b: NearSide, s: DedupSettings = DEDUP_DEFAULTS): boolean {
  const x = a.identity, y = b.identity;
  if (x.key === y.key) return false;
  if (!x.sender || x.sender !== y.sender) return false;
  if (x.commodity !== y.commodity) return false;
  if (!x.load || x.load !== y.load) return false;
  if (x.qtyMax != null && y.qtyMax != null
      && Math.abs(x.qtyMax - y.qtyMax) > (s.qtyPct / 100) * Math.max(x.qtyMax, y.qtyMax)) return false;
  const gap = dayGap(a.laycanFrom, b.laycanFrom);
  if (gap != null && gap > s.laycanDays) return false;
  return true;
}

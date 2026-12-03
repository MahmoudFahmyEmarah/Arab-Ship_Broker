// Email + LLM source — shared types. The classifier boundary is an interface so
// the LangGraph graph can be driven by the real LangChain model in production
// and by a canned mock in tests (no network).

export interface EmailMsg {
  id: string;
  from: string;
  subject: string;
  date: string | null;
  /** the server's INTERNALDATE (ISO) — the checkpoint clock; the header date can be anything */
  receivedAt?: string | null;
  /** the RFC Message-ID header — the message's identity in the ledger (the IMAP UID in `id` is not stable) */
  messageId?: string | null;
  text: string;
}

// A compact snapshot of the source message (email or WhatsApp), carried on each
// extracted record so the Review "Source" drawer can show the original beside
// the parse — and, for WhatsApp, the contact card + teaser linkage.
export interface EmailSource {
  from: string;
  subject: string;
  date: string | null;
  text: string;
  channel?: "email" | "whatsapp";
  name?: string | null;   // contact display name (whatsapp)
  msgId?: string | null;  // whatsapp_message.id (teaser linkage)
}

export interface CargoRecord {
  ref?: string | null;
  cargo_type?: "Dry Bulk" | "Break Bulk" | null;
  commodity?: string | null;
  packaging?: string | null;      // split out of the description: "bags", "bulk", …
  qty_min_mt?: number | null;
  qty_max_mt?: number | null;
  load_port?: string | null;
  load_zone?: string | null;
  disch_port?: string | null;
  disch_zone?: string | null;
  laycan_from?: string | null;
  laycan_to?: string | null;
  freight_idea?: number | null;
  commission_pct?: number | null;
  load_rate?: string | null;
  disch_rate?: string | null;
  laytime_structure?: string | null;
  load_terms?: string | null;
  broker?: string | null;
  notes?: string | null;
  asb_regime?: string | null; // GRAIN | IMSBC | CSS | MULTI-PARCEL | UNMAPPED
  __src?: EmailSource;        // source email (attached in the graph, not from the LLM)

}

export interface VesselRecord {
  imo?: string | null;
  vessel_name?: string | null;
  vessel_type?: string | null;
  dwt?: number | null;
  grt?: number | null;            // gross tonnage — key for port cost calc
  nrt?: number | null;            // net tonnage
  flag?: string | null;
  built?: number | null;
  // open-position intelligence (drives location-aware matching)
  open_date?: string | null;      // availability date, ISO yyyy-mm-dd
  open_port?: string | null;      // where she's open, e.g. "Mostaganem"
  open_country?: string | null;   // e.g. "Algeria"
  open_zone?: string | null;      // zone code, e.g. "W.MED"
  direction?: string | null;      // free text, e.g. "Black Sea or Turkey"
  dest_zones?: string[] | null;   // zone codes for the direction, e.g. ["B.SEA","E.MED"]
  __src?: EmailSource;
}

export type EmailCategory = "cargo" | "vessel" | "mixed" | "irrelevant";

export interface ClassifyResult {
  category: EmailCategory;
  reason: string;
  cargo: CargoRecord[];
  vessels: VesselRecord[];
}

// The LLM boundary — ONE call classifies a BATCH of emails together (relevance +
// cargo + vessel extraction), returning one result per input email in order.
// Batching many emails per call is far fewer round-trips than one call each.
export interface Classifier {
  classifyBatch(emails: EmailMsg[], signal?: AbortSignal): Promise<ClassifyResult[]>;
}

// The five stages every channel run passes through. The UI's run panel keys
// on these, so a run reads the same whether it came from the inbox, a pasted
// sample or the WhatsApp sweep.
export type SyncStepKey = "connect" | "fetch" | "classify" | "stage" | "gate";
export type SyncStepState = "waiting" | "running" | "done" | "skipped" | "failed";

// Progress events streamed to the browser over SSE.
export type SyncEvent =
  | { type: "log"; msg: string }
  | { type: "step"; key: SyncStepKey; state: SyncStepState; detail?: string }
  | { type: "usage"; tokens: number; cost: number; calls: number }
  | { type: "done"; batchId: string; totals: { new: number; updated: number; unchanged: number; invalid: number; errors: number; gateBlocked?: number; queued?: number } }
  | { type: "empty"; message: string }
  /** a backfill (start point chosen on the card) ended before its mail was read through — mail still waiting, an
   *  error, or a refused lease: the card keeps `since` (ISO) as its start point. Not terminal; comes before the
   *  terminal event. Natural runs never send it (their checkpoint carries them). */
  | { type: "resume"; since: string }
  /** the run did not start — another run holds the source's lease (phase 1) */
  | { type: "skipped"; message: string }
  | { type: "error"; error: string };

/** How a run's job_runs row should be settled for a terminal event, or null
 *  when the event is not terminal. `empty` is a SUCCESSFUL pass that found
 *  nothing — logging it as a failure (the pre-10 Sep behaviour) made every
 *  quiet night show up on the failed-jobs tile. */
export function settleFor(e: SyncEvent): { ok: boolean; rows: number | null; error?: string; meta?: Record<string, unknown> } | null {
  if (e.type === "done") return { ok: true, rows: e.totals.new + e.totals.updated, meta: { batch_id: e.batchId, ...e.totals } };
  if (e.type === "empty") return { ok: true, rows: 0, meta: { empty: true, message: e.message } };
  if (e.type === "skipped") return { ok: true, rows: 0, meta: { skipped: true, message: e.message } };
  if (e.type === "error") return { ok: false, rows: null, error: e.error };
  return null;
}

// The same workbook, uploaded again.
//
// A workbook's rows are keyed on their reference, so uploading one twice never duplicated a listing — but the
// whole file was parsed and every row staged again as "unchanged", each time. A batch now records the SHA-256
// of the file it was staged from (sync_batch.file_sha256, migration 20261124140000); an upload whose bytes
// match a batch that is still open or was committed stops before anything is parsed, and says which batch.
// The administrator can ask to stage it anyway (owner ruling, 25 Nov 2026: stop, with an override).
//
// A batch that failed or was undone does not count: its rows never reached, or no longer are in, the database.

import type { SupabaseClient } from "@supabase/supabase-js";

export interface PriorUpload {
  batchId: string;
  status: string;
  label: string | null;
  fileName: string | null;
  createdAt: string;
  committedAt: string | null;
}

/** Statuses in which a batch still stands for its file: under review, being committed, or committed. */
export const STANDING_STATUSES = ["draft", "gated", "gate_failed", "committing", "committed", "partial"] as const;

export function standsForItsFile(status: string | null | undefined): boolean {
  return (STANDING_STATUSES as readonly string[]).includes(String(status ?? ""));
}

/** The most recent standing batch staged from exactly these bytes, or null. Fails OPEN: a check that cannot run
 *  never blocks an upload — the worst case is the old behaviour, a batch of unchanged rows. */
export async function findPriorUpload(supabase: SupabaseClient, sha256: string): Promise<PriorUpload | null> {
  if (!/^[0-9a-f]{64}$/i.test(sha256)) return null;
  try {
    const { data, error } = await supabase
      .from("sync_batch")
      .select("id, status, label, file_name, created_at, committed_at")
      .eq("source", "upload").eq("file_sha256", sha256.toLowerCase())
      .in("status", [...STANDING_STATUSES])
      .order("created_at", { ascending: false })
      .limit(1);
    if (error || !data?.length) return null;
    const b = data[0] as { id: string; status: string; label: string | null; file_name: string | null; created_at: string; committed_at: string | null };
    return { batchId: b.id, status: b.status, label: b.label, fileName: b.file_name, createdAt: b.created_at, committedAt: b.committed_at };
  } catch {
    return null;
  }
}

const day = (iso: string | null) => (iso ? `${iso.slice(0, 10)} ${iso.slice(11, 16)} UTC` : "an earlier date");

/** What the administrator is told. Says what happened to the earlier copy, so the next step is obvious. */
export function repeatUploadMessage(p: PriorUpload): string {
  const which = `${p.label ?? "an earlier batch"}${p.fileName ? ` (${p.fileName})` : ""}`;
  if (p.status === "committed") return `This exact file was already synced: ${which}, committed ${day(p.committedAt ?? p.createdAt)}. Nothing was staged — there is nothing new in it.`;
  if (p.status === "partial") return `This exact file was already staged as ${which} on ${day(p.createdAt)} and is partly committed. Nothing was staged again — finish that batch in Review.`;
  return `This exact file is already staged as ${which} (${day(p.createdAt)}) and is waiting in Review. Nothing was staged again — open that batch.`;
}

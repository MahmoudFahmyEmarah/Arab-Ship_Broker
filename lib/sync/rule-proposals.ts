// Proposed changes of a classification rule — capture (owner ruling, 25 Nov 2026).
//
// Two places may still SAY what a rule should be without being allowed to write it: the workbook's
// classification sheet and the Database view. What they say is handed to the database
// (fn_classification_proposal_queue, migration 20261126100000), which queues only what differs from the
// platform and never the same statement twice. The owner or a super admin decides each one in
// Admin → Commodities → Proposed changes. Nothing in this file writes a rule.

import type { SupabaseClient } from "@supabase/supabase-js";

export type ProposalSource = "workbook" | "database-view";
export interface ProposalRow { name: string; statement: Record<string, unknown> }
export interface ProposalCounts { queued: number; already_waiting: number; already_decided: number; same_as_platform: number; superseded: number; invalid: number }

export const NO_PROPOSALS: ProposalCounts = { queued: 0, already_waiting: 0, already_decided: 0, same_as_platform: 0, superseded: 0, invalid: 0 };

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const CHUNK = 300;

/**
 * Split a Database-view patch into what is a rule (queued for review, under the rule field's own name) and
 * what is not (written as before). `proposes` maps a grid column to the rule field it states.
 */
export function splitRulePatch(proposes: Record<string, string> | undefined, patch: Record<string, unknown>): { rule: Record<string, unknown>; rest: Record<string, unknown> } {
  const rule: Record<string, unknown> = {}, rest: Record<string, unknown> = {};
  for (const [k, v] of Object.entries(patch)) {
    if (proposes && proposes[k]) rule[proposes[k]] = v;
    else rest[k] = v;
  }
  return { rule, rest };
}

const n = (count: number, one: string, many = `${one}s`) => `${count} ${count === 1 ? one : many}`;

/** What the queue did with a set of statements, in one sentence for the screen that sent them. */
export function describeProposals(c: ProposalCounts): string {
  const tail = [
    c.already_waiting ? `${c.already_waiting} already waiting` : "",
    c.already_decided ? `${c.already_decided} decided before, not asked again` : "",
    c.invalid ? `${c.invalid} could not be read` : "",
  ].filter(Boolean).join(" · ");
  const head = c.queued
    ? `${n(c.queued, "rule difference")} queued for review in Admin → Commodities → Proposed changes`
    : c.already_waiting ? "No new rule difference" : "No rule difference from the platform";
  return tail ? `${head} (${tail})` : head;
}

/** Hand statements to the queue. Throws when the database refuses the call — the caller decides whether that is fatal. */
export async function queueRuleProposals(
  supabase: SupabaseClient, rows: ProposalRow[], source: ProposalSource, opts: { batchId?: string | null; actor?: string | null } = {},
): Promise<ProposalCounts> {
  const total: ProposalCounts = { ...NO_PROPOSALS };
  const actor = opts.actor && UUID_RE.test(opts.actor) ? opts.actor : null;
  for (let i = 0; i < rows.length; i += CHUNK) {
    const { data, error } = await supabase.rpc("fn_classification_proposal_queue", {
      p_rows: rows.slice(i, i + CHUNK), p_source: source, p_batch_id: opts.batchId ?? null, p_actor: actor,
    });
    if (error) throw new Error(`the proposed rule changes could not be queued (${error.message})`);
    const c = (data ?? {}) as Partial<ProposalCounts>;
    for (const k of Object.keys(total) as (keyof ProposalCounts)[]) total[k] += Number(c[k] ?? 0);
  }
  return total;
}

-- ═══════════════════════════════════════════════════════════════════════════
-- Data Sync — the scheduled inbox sync runs at midnight in Riyadh and publishes
-- its clean cargo rows by itself (owner rulings, 30 Nov 2026)
--
-- Until now the scheduled sync only STAGED: nothing reached the live tables —
-- and so nothing reached the landing page's counts — until a person opened
-- Review and committed the batch. And the scheduler woke at 01:00 UTC whatever
-- hour the editor showed.
--
--   1 · email_ingest_config.schedule_auto_commit (on unless switched off in
--       Data Sync → Connections → Schedule), and sync_batch.publish_pending_since
--       (a batch the publisher could not finish: the next wake tries it again).
--   2 · fn_sync_commit_clean(batch) — commits, through commit_sync_batch, exactly
--       the CARGO rows that are clean: new or updated, and judged ok by the
--       data-quality gate as they stand, under today's rules. Left exactly as
--       they are, for Review:
--         · a row held for a decision (a possible duplicate, a new listing under
--           a commodity the catalogue does not know, an unknown port code) — these
--           are 'invalid' with the reason on the row — and a row the gate blocked;
--         · a row edited since the gate, or not judged, or judged under older rules;
--         · a row whose LIVE listing an administrator rejected or flagged: a
--           commit approves what it writes, and nothing unattended may overrule
--           a person;
--         · every row that is not a cargo listing — a vessel circulated by email
--           updates the vessel registry, which stays a reviewer's step (IMO and
--           Equasis are checked by hand).
--       If the live table refuses one row (a trigger, a constraint), that row is
--       marked with the reason and the others are still published: one bad row
--       does not hold a night's cargoes back.
--   3 · the stored slot moves to the hour the scheduler wakes at: 21:00 UTC,
--       00:00 in Riyadh all year (vercel.json: 0 21 * * *).
--
-- Idempotent. Service-role only. DOWN: supabase/rollback/20261130100000_sync_schedule_auto_commit_down.sql
-- ═══════════════════════════════════════════════════════════════════════════
set local lock_timeout = '5s';

-- ── 1 · the switch, and the "try again" mark ────────────────────────────────
alter table public.email_ingest_config
  add column if not exists schedule_auto_commit boolean not null default true;
comment on column public.email_ingest_config.schedule_auto_commit is
  'After a SCHEDULED inbox sync, commit the batch''s clean cargo rows (fn_sync_commit_clean) so the site updates without a reviewer; held, blocked and unjudged rows wait in Review. Owner ruling, 30 Nov 2026. A sync started by hand in the console never auto-commits.';

alter table public.sync_batch
  add column if not exists publish_pending_since timestamptz;
comment on column public.sync_batch.publish_pending_since is
  'Set by the scheduled inbox sync when it could not finish publishing this batch (a lock wait, an error, out of time); every later wake tries it again and clears the mark once the database has answered. Null = nothing owed.';
create index if not exists idx_sync_batch_publish_pending on public.sync_batch (publish_pending_since) where publish_pending_since is not null;

-- ── 2 · commit the clean cargo rows of one batch ────────────────────────────
-- Returns { state, committed, clean, inserted, updated, skipped, held, not_judged, rejected_live, other_sheets,
--           refused: [{ key, error }], status }.
--   state          published · nothing_clean · refused (every clean row was refused by the live table) ·
--                  not_gated (the gate did not run on the batch: nothing may be published) · closed (committed / undone)
--   clean          rows handed to commit_sync_batch
--   held           rows left for a decision (classification 'invalid': a hold, a gate block, a validation error)
--   not_judged     new / updated cargo rows the gate has not judged ok as they stand
--   rejected_live  new / updated cargo rows whose live listing an administrator rejected or flagged
--   other_sheets   new / updated rows of other tables (vessels …), left to a reviewer
--   refused        clean rows the live table refused; each is marked on the row with the reason
create or replace function public.fn_sync_commit_clean(p_batch_id uuid)
 returns jsonb language plpgsql volatile security definer set search_path to '' set lock_timeout to '5s'
as $function$
declare
  b           public.sync_batch%rowtype;
  v_ids       uuid[];
  v_held      integer;
  v_unjudged  integer;
  v_rejected  integer;
  v_other     integer;
  v_ins       integer := 0;
  v_upd       integer := 0;
  v_skip      integer := 0;
  v_refused   jsonb := '[]'::jsonb;
  r           jsonb;
  s           record;
  v_status    text;
  v_counts    jsonb;
begin
  select * into b from public.sync_batch where id = p_batch_id for update;
  if not found then raise exception 'sync batch % not found', p_batch_id using errcode = 'P0002'; end if;
  if b.status in ('committed', 'undone') then
    return jsonb_build_object('state', 'closed', 'committed', false, 'clean', 0, 'inserted', 0, 'updated', 0, 'skipped', 0, 'held', 0,
                              'not_judged', 0, 'rejected_live', 0, 'other_sheets', 0, 'refused', '[]'::jsonb, 'status', b.status);
  end if;
  -- only a batch the gate ran on: 'gated', 'partial', and 'failed' (an earlier commit raised — each row still
  -- carries the gate's verdict, which is what decides below)
  if b.status not in ('gated', 'partial', 'failed') then
    return jsonb_build_object('state', 'not_gated', 'committed', false, 'clean', 0, 'inserted', 0, 'updated', 0, 'skipped', 0, 'held', 0,
                              'not_judged', 0, 'rejected_live', 0, 'other_sheets', 0, 'refused', '[]'::jsonb, 'status', b.status);
  end if;

  with rows as (
    select st.id, st.target_table, st.classification, st.row_index, st.created_at,
           exists (select 1 from public.fn_sync_gate_stale(p_batch_id) g where g.row_id = st.id) as stale,
           (st.target_table = 'cargo_listings'
              and exists (select 1 from public.cargo_listings l
                           where l.ref = st.business_key and l.review_status::text in ('REJECTED', 'FLAGGED'))) as rejected
      from public.sync_staged_row st
     where st.batch_id = p_batch_id and not st.committed
  )
  select coalesce(array_agg(x.id order by x.row_index nulls last, x.created_at)
                    filter (where x.target_table = 'cargo_listings' and x.classification in ('new', 'updated') and not x.stale and not x.rejected), '{}'),
         count(*) filter (where x.classification = 'invalid'),
         count(*) filter (where x.target_table = 'cargo_listings' and x.classification in ('new', 'updated') and x.stale and not x.rejected),
         count(*) filter (where x.target_table = 'cargo_listings' and x.classification in ('new', 'updated') and x.rejected),
         count(*) filter (where x.target_table <> 'cargo_listings' and x.classification in ('new', 'updated'))
    into v_ids, v_held, v_unjudged, v_rejected, v_other
    from rows x;

  if cardinality(v_ids) = 0 then
    return jsonb_build_object('state', 'nothing_clean', 'committed', false, 'clean', 0, 'inserted', 0, 'updated', 0, 'skipped', 0, 'held', v_held,
                              'not_judged', v_unjudged, 'rejected_live', v_rejected, 'other_sheets', v_other, 'refused', '[]'::jsonb, 'status', b.status);
  end if;

  -- the one commit path: its locks, its before-images, its port and gate checks, its audit rows
  begin
    r := public.commit_sync_batch(p_batch_id, null, v_ids);
    v_ins := (r->>'inserted')::integer; v_upd := (r->>'updated')::integer; v_skip := (r->>'skipped')::integer;
  exception when others then
    -- a deadlock or a lock wait is not a refusal: the whole call fails and the next wake tries again
    if sqlstate like '40%' or sqlstate = '55P03' then raise; end if;
    -- the live table refused a row and the commit, being all-or-nothing, wrote none. One row at a time, so the
    -- row that is refused is the only one left behind.
    for s in
      select st.id, st.business_key, st.classification from public.sync_staged_row st
       where st.id = any (v_ids) order by st.row_index nulls last, st.created_at
    loop
      begin
        r := public.commit_sync_batch(p_batch_id, null, array[s.id]);
        v_ins := v_ins + (r->>'inserted')::integer; v_upd := v_upd + (r->>'updated')::integer; v_skip := v_skip + (r->>'skipped')::integer;
      exception when others then
        if sqlstate like '40%' or sqlstate = '55P03' then raise; end if;
        v_refused := v_refused || jsonb_build_object('key', s.business_key, 'error', left(sqlerrm, 300));
        -- said on the row, where the reviewer looks: it is not offered to the publisher again until it is edited
        update public.sync_staged_row
           set classification = 'invalid',
               flags = coalesce(flags, '[]'::jsonb) || jsonb_build_array(jsonb_build_object(
                         'level', 'error', 'rule', 'PUBLISH', 'prev', s.classification,
                         'msg', 'the scheduled sync could not publish this row — the live table refused it: ' || left(sqlerrm, 300)))
         where id = s.id;
      end;
    end loop;
  end;

  -- rows were moved to 'invalid' after the last commit counted them: the batch's own figures follow
  if jsonb_array_length(v_refused) > 0 then
    select public.fn_sync_batch_recount(p_batch_id) into v_counts;
    update public.sync_batch set counts = v_counts where id = p_batch_id;
  end if;
  select status into v_status from public.sync_batch where id = p_batch_id;

  return jsonb_build_object(
    'state', case when v_ins + v_upd + v_skip > 0 then 'published' else 'refused' end,
    'committed', v_ins + v_upd > 0, 'clean', cardinality(v_ids),
    'inserted', v_ins, 'updated', v_upd, 'skipped', v_skip,
    'held', v_held, 'not_judged', v_unjudged, 'rejected_live', v_rejected, 'other_sheets', v_other,
    'refused', v_refused, 'status', v_status);
end;
$function$;
comment on function public.fn_sync_commit_clean(uuid) is 'The scheduled inbox sync''s publisher: commits, through commit_sync_batch, only the cargo rows of a batch that are new or updated AND judged ok by the data-quality gate as they stand; held, blocked, edited-since and unjudged rows, rows whose live listing an administrator rejected or flagged, and rows of other tables are left for Review and counted. A row the live table refuses is marked with the reason; the others are still published. Service-role only.';
revoke all on function public.fn_sync_commit_clean(uuid) from public, anon, authenticated;
grant execute on function public.fn_sync_commit_clean(uuid) to service_role;

-- ── 3 · the slot is the hour the scheduler wakes at ─────────────────────────
-- A run that is already due stays due (it is served at the next wake). A daily schedule, or an enabled one
-- that somehow has no next run, runs at the next 21:00 UTC. A weekly or every-N-days schedule keeps its DAY
-- and moves to 21:00 on it, so its rhythm is not broken. A schedule that is off is not given a run.
update public.email_ingest_config c
   set schedule_hour_utc = 21,
       schedule_tz       = 'Asia/Riyadh',
       schedule_label    = case c.schedule_kind
                             when 'weekly' then 'Every ' || (array['Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday'])[c.schedule_weekday + 1]
                                                || ' at 21:00 UTC (' || (array['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday'])[c.schedule_weekday + 1] || ' 00:00 Asia/Riyadh)'
                             when 'every_n_days' then 'Every ' || c.schedule_interval_days || ' days at 21:00 UTC (00:00 Asia/Riyadh)'
                             else 'Daily at 21:00 UTC (00:00 Asia/Riyadh)' end,
       next_run_at       = case
                             when not c.schedule_enabled then c.next_run_at
                             when c.next_run_at is not null and c.next_run_at <= now() then c.next_run_at
                             when c.schedule_kind = 'daily' or c.next_run_at is null then
                               (date_trunc('day', now() at time zone 'UTC') + interval '21 hours'
                                 + case when (now() at time zone 'UTC')::time >= time '21:00' then interval '1 day' else interval '0' end) at time zone 'UTC'
                             else (date_trunc('day', c.next_run_at at time zone 'UTC') + interval '21 hours') at time zone 'UTC'
                           end
 where c.schedule_hour_utc is distinct from 21 or c.schedule_tz is distinct from 'Asia/Riyadh'
    or (c.schedule_enabled and c.next_run_at is null);

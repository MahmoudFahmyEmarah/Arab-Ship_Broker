-- Data Sync — the scheduled sync's publisher, fn_sync_commit_clean (20261130100000, owner ruling 30 Nov 2026).
--
--   psql "$SUPABASE_DB_URL" -f supabase/tests/data_sync/auto_commit_smoke.sql
--
-- BEGIN … ROLLBACK: writes cargo listings transiently, leaves nothing behind.
-- Prints AUTO COMMIT SMOKE: ALL ASSERTIONS PASSED or raises.
--   A1  clean cargo rows are committed and go live approved; a held row, a gate-blocked row, a row edited since
--       the gate, a row the gate never judged and a row whose rule could not be evaluated are left untouched
--   A2  the result says how many of each, and the batch is 'partial' — never 'committed' while rows wait
--   A3  a plain commit of the same batch would have been refused outright (which is why the publisher selects)
--   A4  a second call commits nothing more: no new audit row, no row changed
--   A5  a batch with no clean row is not touched; a batch the gate never ran on is 'not_gated'; a committed
--       batch is 'closed'; an unknown batch is an error
--   A6  a listing an administrator REJECTED or FLAGGED is not approved again by the publisher
--   A7  a vessel row is left to a reviewer (the publisher commits cargo listings only)
--   A8  one row the live table refuses does not hold the others back: they are published, the refused row is
--       marked with the reason and is not offered to the publisher again
--   A9  what was published is one undoable batch
--   A10 the columns exist; the function is callable by the service role only
--   A11 the migration's data step left every schedule on 21:00 UTC / Asia/Riyadh

begin;

do $$
declare
  v_batch uuid; v_empty uuid; v_ungated uuid; v_mixed uuid; r jsonb; v_n int; i int; v_key text; v_status text;
  v_ver timestamptz := public.fn_dq_rules_version();
  v_l1 text; v_l2 text;
  v_held uuid; v_blocked uuid; v_edited uuid; v_never uuid; v_error uuid; v_vessel uuid; v_rej uuid; v_flag uuid; v_bad uuid;
  v_snap jsonb; v_p jsonb;
begin
  if exists (select 1 from public.cargo_listings where ref like 'ZZ-AC-%') then raise exception 'cargo ZZ-AC-* exist — pick another test key'; end if;
  -- active ports with a plain five-character code: a legacy spaced code ('AE JEA') resolves to a reference port the
  -- registry does not hold, and a refused row is not what A1 tests (staging rehearsal, 1 Dec 2026)
  select min(locode), max(locode) into v_l1, v_l2 from public.ports
   where is_verified and is_active and locode ~ '^[A-Z]{2}[A-Z0-9]{3}$' and locode !~ '^ZZ';
  if v_l1 is null or v_l1 = v_l2 then raise exception 'the test needs two verified, active ports with a plain code in the registry'; end if;

  insert into public.sync_batch (source, label, status) values ('email', 'SMOKE-AUTO', 'gated') returning id into v_batch;
  -- three clean cargo rows: a route the market can place, judged ok as they stand
  for i in 1..3 loop
    v_key := 'ZZ-AC-' || i;
    v_p := jsonb_build_object('ref', v_key, 'commodity_name', 'Wheat', 'cargo_type', 'Dry Bulk', 'qty_min_mt', 1000 * i, 'qty_max_mt', 1000 * i,
                              'status', 'IN', 'load_port_locode', v_l1, 'disch_port_locode', v_l2);
    insert into public.sync_staged_row (batch_id, sheet, target_table, key_column, business_key, classification, payload, row_index, gate_status, gate_payload_hash, gate_rules_version, gated_at)
    values (v_batch, 'cargo', 'cargo_listings', 'ref', v_key, 'new', v_p, i, 'ok', md5(v_p::text), v_ver, now());
  end loop;
  -- held for a decision (a hold is an error flag: classification invalid)
  v_p := jsonb_build_object('ref', 'ZZ-AC-H', 'commodity_name', 'Wheat', 'cargo_type', 'Dry Bulk', 'qty_min_mt', 10, 'qty_max_mt', 10, 'status', 'IN', 'load_port_locode', v_l1, 'disch_port_locode', v_l2);
  insert into public.sync_staged_row (batch_id, sheet, target_table, key_column, business_key, classification, payload, row_index, flags, gate_status, gate_payload_hash, gate_rules_version, gated_at)
  values (v_batch, 'cargo', 'cargo_listings', 'ref', 'ZZ-AC-H', 'invalid', v_p, 5, '[{"level":"error","field":"ref","msg":"possible duplicate of ZZ-AC-1 — Merge or Keep both"}]'::jsonb, 'ok', md5(v_p::text), v_ver, now()) returning id into v_held;
  -- blocked by the gate
  v_p := v_p || '{"ref":"ZZ-AC-B"}'::jsonb;
  insert into public.sync_staged_row (batch_id, sheet, target_table, key_column, business_key, classification, payload, row_index, flags, gate_status, gate_payload_hash, gate_rules_version, gated_at)
  values (v_batch, 'cargo', 'cargo_listings', 'ref', 'ZZ-AC-B', 'invalid', v_p, 6, '[{"level":"error","rule":"DQ-SMOKE","msg":"smoke block"}]'::jsonb, 'blocked', md5(v_p::text), v_ver, now()) returning id into v_blocked;
  -- edited since the gate judged it (the hash is of the payload before the edit)
  v_p := v_p || '{"ref":"ZZ-AC-E"}'::jsonb;
  insert into public.sync_staged_row (batch_id, sheet, target_table, key_column, business_key, classification, payload, row_index, gate_status, gate_payload_hash, gate_rules_version, gated_at)
  values (v_batch, 'cargo', 'cargo_listings', 'ref', 'ZZ-AC-E', 'new', v_p, 7, 'ok', md5('{"before":"the edit"}'), v_ver, now()) returning id into v_edited;
  -- never judged
  v_p := v_p || '{"ref":"ZZ-AC-N"}'::jsonb;
  insert into public.sync_staged_row (batch_id, sheet, target_table, key_column, business_key, classification, payload, row_index)
  values (v_batch, 'cargo', 'cargo_listings', 'ref', 'ZZ-AC-N', 'new', v_p, 8) returning id into v_never;
  -- a rule that could not be evaluated
  v_p := v_p || '{"ref":"ZZ-AC-X"}'::jsonb;
  insert into public.sync_staged_row (batch_id, sheet, target_table, key_column, business_key, classification, payload, row_index, gate_status, gate_payload_hash, gate_rules_version, gated_at)
  values (v_batch, 'cargo', 'cargo_listings', 'ref', 'ZZ-AC-X', 'updated', v_p, 9, 'error', md5(v_p::text), v_ver, now()) returning id into v_error;
  -- a vessel circulated by email: gate ok, but the registry is a reviewer's step
  v_p := jsonb_build_object('imo_number', '9999991', 'vessel_name', 'ZZ AUTO SMOKE');
  insert into public.sync_staged_row (batch_id, sheet, target_table, key_column, business_key, classification, payload, row_index, gate_status, gate_payload_hash, gate_rules_version, gated_at)
  values (v_batch, 'vessels', 'vessels', 'imo_number', '9999991', 'new', v_p, 10, 'ok', md5(v_p::text), v_ver, now()) returning id into v_vessel;
  -- two listings an administrator turned down, circulated again: clean rows by every other measure
  insert into public.cargo_listings (ref, commodity_name, cargo_type, qty_min_mt, qty_max_mt, review_status) values ('ZZ-AC-REJ', 'Wheat', 'Dry Bulk', 500, 500, 'REJECTED');
  insert into public.cargo_listings (ref, commodity_name, cargo_type, qty_min_mt, qty_max_mt, review_status) values ('ZZ-AC-FLG', 'Wheat', 'Dry Bulk', 600, 600, 'FLAGGED');
  v_p := jsonb_build_object('ref', 'ZZ-AC-REJ', 'commodity_name', 'Wheat', 'cargo_type', 'Dry Bulk', 'qty_min_mt', 550, 'qty_max_mt', 550, 'status', 'IN', 'load_port_locode', v_l1, 'disch_port_locode', v_l2);
  insert into public.sync_staged_row (batch_id, sheet, target_table, key_column, business_key, classification, payload, row_index, gate_status, gate_payload_hash, gate_rules_version, gated_at)
  values (v_batch, 'cargo', 'cargo_listings', 'ref', 'ZZ-AC-REJ', 'updated', v_p, 11, 'ok', md5(v_p::text), v_ver, now()) returning id into v_rej;
  v_p := v_p || '{"ref":"ZZ-AC-FLG"}'::jsonb;
  insert into public.sync_staged_row (batch_id, sheet, target_table, key_column, business_key, classification, payload, row_index, gate_status, gate_payload_hash, gate_rules_version, gated_at)
  values (v_batch, 'cargo', 'cargo_listings', 'ref', 'ZZ-AC-FLG', 'updated', v_p, 12, 'ok', md5(v_p::text), v_ver, now()) returning id into v_flag;

  select jsonb_agg(to_jsonb(s) order by s.row_index) into v_snap from public.sync_staged_row s where s.id in (v_held, v_blocked, v_edited, v_never, v_error, v_vessel, v_rej, v_flag);

  -- ── A3 · the plain commit refuses the whole batch over the unjudged rows ───
  begin
    perform public.commit_sync_batch(v_batch);
    raise exception 'A3: a plain commit of a batch with unjudged rows went through';
  exception when sqlstate '55000' then
    if sqlerrm not like 'GATE_STALE:%' then raise; end if;
  end;
  if exists (select 1 from public.cargo_listings where ref in ('ZZ-AC-1', 'ZZ-AC-2', 'ZZ-AC-3')) then raise exception 'A3: the refused commit wrote something'; end if;

  -- ── A1 / A2 · the publisher commits the three clean cargo rows and nothing else ───
  r := public.fn_sync_commit_clean(v_batch);
  if r->>'state' <> 'published' or not (r->>'committed')::boolean or (r->>'clean')::int <> 3 or (r->>'inserted')::int <> 3 or (r->>'updated')::int <> 0 or jsonb_array_length(r->'refused') <> 0 then
    raise exception 'A1: expected 3 clean rows inserted, got %', r;
  end if;
  if (r->>'held')::int <> 2 or (r->>'not_judged')::int <> 3 or (r->>'rejected_live')::int <> 2 or (r->>'other_sheets')::int <> 1 then
    raise exception 'A2: expected 2 held (the hold, the block), 3 not judged (edited, never, error), 2 turned down live, 1 vessel, got %', r;
  end if;
  if r->>'status' <> 'partial' or (select status from public.sync_batch where id = v_batch) <> 'partial' then raise exception 'A2: rows are waiting, so the batch is partial, got %', r->>'status'; end if;
  select count(*) into v_n from public.cargo_listings where ref in ('ZZ-AC-1', 'ZZ-AC-2', 'ZZ-AC-3') and review_status::text = 'APPROVED';
  if v_n <> 3 then raise exception 'A1: expected the 3 clean listings live and approved, got %', v_n; end if;
  if exists (select 1 from public.cargo_listings where ref in ('ZZ-AC-H', 'ZZ-AC-B', 'ZZ-AC-E', 'ZZ-AC-N', 'ZZ-AC-X')) then raise exception 'A1: a row that was not clean reached the live table'; end if;
  if (select jsonb_agg(to_jsonb(s) order by s.row_index) from public.sync_staged_row s where s.id in (v_held, v_blocked, v_edited, v_never, v_error, v_vessel, v_rej, v_flag)) is distinct from v_snap then
    raise exception 'A1: a row left for Review was changed by the publisher';
  end if;
  if (select count(*) from public.sync_staged_row where batch_id = v_batch and committed) <> 3 then raise exception 'A1: exactly the three clean rows are marked committed'; end if;

  -- ── A6 · a person's rejection stands ──────────────────────────────────────
  if (select review_status::text from public.cargo_listings where ref = 'ZZ-AC-REJ') <> 'REJECTED' or (select qty_min_mt from public.cargo_listings where ref = 'ZZ-AC-REJ') <> 500 then
    raise exception 'A6: the rejected listing was written or approved again by the publisher';
  end if;
  if (select review_status::text from public.cargo_listings where ref = 'ZZ-AC-FLG') <> 'FLAGGED' then raise exception 'A6: the flagged listing was approved by the publisher'; end if;
  -- ── A7 · the vessel waits for a reviewer ──────────────────────────────────
  if exists (select 1 from public.vessels where imo_number = '9999991') or (select committed from public.sync_staged_row where id = v_vessel) then raise exception 'A7: the publisher wrote a vessel'; end if;

  -- ── A4 · a second call: nothing more ───────────────────────────────────────
  select jsonb_agg(to_jsonb(s) order by s.row_index) into v_snap from public.sync_staged_row s where s.batch_id = v_batch;
  r := public.fn_sync_commit_clean(v_batch);
  if r->>'state' <> 'nothing_clean' or (r->>'committed')::boolean or (r->>'clean')::int <> 0 then raise exception 'A4: a second call must commit nothing, got %', r; end if;
  if (select count(*) from public.sync_commit_audit where batch_id = v_batch and undone_at is null) <> 3 then raise exception 'A4: the audit must hold the three commits and no more'; end if;
  if (select jsonb_agg(to_jsonb(s) order by s.row_index) from public.sync_staged_row s where s.batch_id = v_batch) is distinct from v_snap then raise exception 'A4: the second call changed a staged row'; end if;

  -- ── A5 · nothing clean → untouched; gate never ran → not_gated; closed; unknown ──
  insert into public.sync_batch (source, label, status) values ('email', 'SMOKE-AUTO-EMPTY', 'gated') returning id into v_empty;
  v_p := jsonb_build_object('ref', 'ZZ-AC-Z', 'commodity_name', 'Wheat', 'cargo_type', 'Dry Bulk', 'qty_min_mt', 1, 'qty_max_mt', 1, 'status', 'IN', 'load_port_locode', v_l1, 'disch_port_locode', v_l2);
  insert into public.sync_staged_row (batch_id, sheet, target_table, key_column, business_key, classification, payload, row_index, flags, gate_status, gate_payload_hash, gate_rules_version, gated_at)
  values (v_empty, 'cargo', 'cargo_listings', 'ref', 'ZZ-AC-Z', 'invalid', v_p, 1, '[{"level":"error","msg":"held"}]'::jsonb, 'ok', md5(v_p::text), v_ver, now());
  r := public.fn_sync_commit_clean(v_empty);
  if r->>'state' <> 'nothing_clean' or (r->>'held')::int <> 1 or (select status from public.sync_batch where id = v_empty) <> 'gated' then raise exception 'A5: a batch with no clean row must stay gated and untouched, got %', r; end if;
  insert into public.sync_batch (source, label, status) values ('email', 'SMOKE-AUTO-UNGATED', 'gate_failed') returning id into v_ungated;
  v_p := v_p || '{"ref":"ZZ-AC-U"}'::jsonb;
  insert into public.sync_staged_row (batch_id, sheet, target_table, key_column, business_key, classification, payload, row_index, gate_status, gate_payload_hash, gate_rules_version, gated_at)
  values (v_ungated, 'cargo', 'cargo_listings', 'ref', 'ZZ-AC-U', 'new', v_p, 1, 'ok', md5(v_p::text), v_ver, now());
  r := public.fn_sync_commit_clean(v_ungated);
  if r->>'state' <> 'not_gated' or (r->>'committed')::boolean or exists (select 1 from public.cargo_listings where ref = 'ZZ-AC-U') then
    raise exception 'A5: a batch the gate did not run on must not be published, got %', r;
  end if;
  begin
    perform public.fn_sync_commit_clean(gen_random_uuid());
    raise exception 'A5: an unknown batch was accepted';
  exception when sqlstate 'P0002' then null; end;

  -- ── A8 · one row the live table refuses does not hold the others back ──────
  insert into public.sync_batch (source, label, status) values ('email', 'SMOKE-AUTO-MIXED', 'gated') returning id into v_mixed;
  v_p := jsonb_build_object('ref', 'ZZ-AC-M1', 'commodity_name', 'Wheat', 'cargo_type', 'Dry Bulk', 'qty_min_mt', 71, 'qty_max_mt', 71, 'status', 'IN', 'load_port_locode', v_l1, 'disch_port_locode', v_l2);
  insert into public.sync_staged_row (batch_id, sheet, target_table, key_column, business_key, classification, payload, row_index, gate_status, gate_payload_hash, gate_rules_version, gated_at)
  values (v_mixed, 'cargo', 'cargo_listings', 'ref', 'ZZ-AC-M1', 'new', v_p, 1, 'ok', md5(v_p::text), v_ver, now());
  -- gate-ok, but it names no port on either side: the live route gate refuses it when the commit approves it
  v_p := jsonb_build_object('ref', 'ZZ-AC-M2', 'commodity_name', 'Wheat', 'cargo_type', 'Dry Bulk', 'qty_min_mt', 72, 'qty_max_mt', 72, 'status', 'IN');
  insert into public.sync_staged_row (batch_id, sheet, target_table, key_column, business_key, classification, payload, row_index, gate_status, gate_payload_hash, gate_rules_version, gated_at)
  values (v_mixed, 'cargo', 'cargo_listings', 'ref', 'ZZ-AC-M2', 'new', v_p, 2, 'ok', md5(v_p::text), v_ver, now()) returning id into v_bad;
  v_p := jsonb_build_object('ref', 'ZZ-AC-M3', 'commodity_name', 'Wheat', 'cargo_type', 'Dry Bulk', 'qty_min_mt', 73, 'qty_max_mt', 73, 'status', 'IN', 'load_port_locode', v_l1, 'disch_port_locode', v_l2);
  insert into public.sync_staged_row (batch_id, sheet, target_table, key_column, business_key, classification, payload, row_index, gate_status, gate_payload_hash, gate_rules_version, gated_at)
  values (v_mixed, 'cargo', 'cargo_listings', 'ref', 'ZZ-AC-M3', 'new', v_p, 3, 'ok', md5(v_p::text), v_ver, now());
  begin
    perform public.commit_sync_batch(v_mixed);
    raise exception 'A8: the test row was expected to be refused by the live table — the case no longer proves anything';
  exception when others then
    if sqlerrm like 'A8:%' then raise; end if;
  end;
  if exists (select 1 from public.cargo_listings where ref like 'ZZ-AC-M_') then raise exception 'A8: the refused commit left a listing behind'; end if;
  r := public.fn_sync_commit_clean(v_mixed);
  if r->>'state' <> 'published' or (r->>'inserted')::int <> 2 or jsonb_array_length(r->'refused') <> 1 or r->'refused'->0->>'key' <> 'ZZ-AC-M2' then
    raise exception 'A8: expected the two good rows published and the third refused, got %', r;
  end if;
  if (select count(*) from public.cargo_listings where ref in ('ZZ-AC-M1', 'ZZ-AC-M3') and review_status::text = 'APPROVED') <> 2 or exists (select 1 from public.cargo_listings where ref = 'ZZ-AC-M2') then
    raise exception 'A8: the good rows must be live and the refused one absent';
  end if;
  if not exists (select 1 from public.sync_staged_row s where s.id = v_bad and s.classification = 'invalid' and not s.committed
                    and exists (select 1 from jsonb_array_elements(s.flags) f where f->>'rule' = 'PUBLISH' and f->>'level' = 'error' and f->>'prev' = 'new')) then
    raise exception 'A8: the refused row must be marked on the row, with the reason';
  end if;
  if r->>'status' <> 'partial' or (select status from public.sync_batch where id = v_mixed) <> 'partial' then raise exception 'A8: the batch is partial while the refused row waits, got %', r->>'status'; end if;
  r := public.fn_sync_commit_clean(v_mixed);
  if r->>'state' <> 'nothing_clean' or (r->>'held')::int <> 1 then raise exception 'A8: the refused row must not be offered to the publisher again, got %', r; end if;

  -- ── A9 · what was published is one undoable batch ──────────────────────────
  r := public.undo_sync_batch(v_batch, false, 'smoke');
  if not coalesce((r->>'ok')::boolean, false) then raise exception 'A9: the undo did not go through: %', r; end if;
  if exists (select 1 from public.cargo_listings where ref in ('ZZ-AC-1', 'ZZ-AC-2', 'ZZ-AC-3')) then raise exception 'A9: the undo left a published listing behind'; end if;
  r := public.fn_sync_commit_clean(v_batch);
  if r->>'state' <> 'closed' then raise exception 'A5: an undone batch is closed to the publisher, got %', r; end if;

  -- ── A10 · the columns, and who may call the function ───────────────────────
  if not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'email_ingest_config'
                    and column_name = 'schedule_auto_commit' and is_nullable = 'NO' and column_default = 'true')
     or not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'sync_batch' and column_name = 'publish_pending_since' and is_nullable = 'YES') then
    raise exception 'A10: schedule_auto_commit (not null, default true) and sync_batch.publish_pending_since must exist';
  end if;
  if has_function_privilege('anon', 'public.fn_sync_commit_clean(uuid)', 'execute') or has_function_privilege('authenticated', 'public.fn_sync_commit_clean(uuid)', 'execute')
     or not has_function_privilege('service_role', 'public.fn_sync_commit_clean(uuid)', 'execute') then
    raise exception 'A10: fn_sync_commit_clean must be callable by the service role only';
  end if;

  -- ── A11 · the slot ────────────────────────────────────────────────────────
  if exists (select 1 from public.email_ingest_config where schedule_hour_utc <> 21 or schedule_tz is distinct from 'Asia/Riyadh') then
    raise exception 'A11: the stored slot must be 21:00 UTC / Asia/Riyadh after the migration';
  end if;
  if exists (select 1 from public.email_ingest_config where schedule_enabled and next_run_at is null) then
    raise exception 'A11: an enabled schedule must have a next run';
  end if;
  -- (a run already due, or a pending retry, keeps its own time: only a slot in the future sits on the hour)
  if exists (select 1 from public.email_ingest_config
              where schedule_enabled and coalesce(schedule_retry_count, 0) = 0 and next_run_at > now() and extract(hour from next_run_at at time zone 'UTC') <> 21) then
    raise exception 'A11: an enabled schedule''s next slot must sit on 21:00 UTC';
  end if;

  raise notice 'AUTO COMMIT SMOKE: ALL ASSERTIONS PASSED';
end $$;

rollback;

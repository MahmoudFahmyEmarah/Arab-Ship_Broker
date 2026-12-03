-- Data Sync · duplicate control and the broker list (24–25 Nov 2026). Runs after migrations 20261124100000 and
-- 20261124140000 and rolls everything back. Every name is invented.
--   psql … -f supabase/tests/data_sync/dedup_broker_smoke.sql
begin;
do $smoke$
declare
  r   jsonb;
  n   integer;
  v_b uuid;
  v_l uuid;
  v_probe integer;
begin
  -- ── the message ledger ────────────────────────────────────────────────────
  n := public.fn_sync_ledger_record('[{"message_key":"mid:zz-1@x","mailbox":"circ@test","sender":"a@b","subject":"s","received_at":"2026-11-24T08:00:00Z","content_sha":"abc","extractor_version":"t","extraction":{"cargo":[{"commodity":"Wheat"},{"commodity":"Corn"}],"vessels":[]}},{"message_key":"","mailbox":"x"}]'::jsonb);
  assert n = 1, 'one message recorded; a row without a key is ignored';
  assert (select cargo_count = 2 and vessel_count = 0 and read_count = 1 from public.sync_email_message where message_key = 'mid:zz-1@x'), 'counts come from the extraction';
  perform public.fn_sync_ledger_record('[{"message_key":"mid:zz-1@x","mailbox":"circ@test","content_sha":"abc","extractor_version":"t2","extraction":{"cargo":[],"vessels":[]}}]'::jsonb);
  assert (select read_count = 2 and cargo_count = 0 and extractor_version = 't2' from public.sync_email_message where message_key = 'mid:zz-1@x'), 'a second read replaces the extraction and is counted';
  assert public.fn_sync_ledger_mark_batch(array['mid:zz-1@x', 'mid:none'], null) = 1, 'marking touches only known messages';
  assert (select window_days = 21 and qty_pct = 10 and laycan_days = 3 and hold_near_duplicates and skip_processed_mail from public.sync_dedup_settings), 'the settings row carries the contract defaults';

  -- ── the broker list ───────────────────────────────────────────────────────
  r := public.fn_broker_load('{"label":"t","entities":[{"name":"ZZ Northwind","source":"vault:t"},{"name":"zz northwind","source":"dup"},{"name":"ZZ Acme","source":"platform"},{"name":"  "}],
                              "aliases":[{"alias_key":"n:zznorthwind","broker":"ZZ Northwind","raw":"ZZ Northwind","source":"vault:t"},
                                         {"alias_key":"d:zznorthwind.test","broker":"zz NORTHWIND","raw":"zznorthwind.test","source":"rule"},
                                         {"alias_key":"n:zzacme","broker":"ZZ Acme","raw":"ZZ Acme","source":"platform"},
                                         {"alias_key":"x:bad","broker":"ZZ Acme"},{"alias_key":"n:zznobody","broker":"No Such Broker"}]}'::jsonb);
  assert (r->>'entities_added')::int = 2, format('two brokers, one per name whatever its case (%s)', r);
  assert (r->>'aliases_added')::int = 3, format('three aliases; a malformed key and an alias of an unknown broker are skipped (%s)', r);
  select id into v_b from public.broker_entities where lower(name) = 'zz northwind';
  r := public.fn_broker_load('{"label":"t2","entities":[{"name":"ZZ Northwind"}],"aliases":[{"alias_key":"n:zznorthwind","broker":"ZZ Acme"},{"alias_key":"p:201000000001","broker":"ZZ Acme"}]}'::jsonb);
  assert (r->>'entities_added')::int = 0 and (r->>'aliases_added')::int = 1 and (r->>'aliases_kept_on_another_broker')::int = 1,
    format('loading again adds nothing twice, and an alias is NEVER taken from the broker that has it (%s)', r);
  assert (select broker_id = v_b from public.broker_aliases where alias_key = 'n:zznorthwind'), 'the alias still points at its first broker';

  -- ── unknown senders are queued, known ones are not ────────────────────────
  n := public.fn_broker_queue_senders('[{"sender_key":"d:zzstranger.test","raw":"desk@zzstranger.test","source":"email","sample_ref":"EM-1"},
                                         {"sender_key":"d:zznorthwind.test","raw":"x","source":"email"},{"sender_key":"bad"}]'::jsonb);
  assert n = 1 and (select status = 'pending' and seen_count = 1 from public.broker_sender_queue where sender_key = 'd:zzstranger.test'),
    'a sender no alias knows is queued; a known sender and a malformed key are not';
  perform public.fn_broker_queue_senders('[{"sender_key":"d:zzstranger.test","raw":"desk@zzstranger.test","source":"email","sample_ref":"EM-2"}]'::jsonb);
  assert (select seen_count = 2 and sample_ref = 'EM-2' from public.broker_sender_queue where sender_key = 'd:zzstranger.test'), 'seen again → counted again, not queued twice';
  r := public.fn_broker_load('{"label":"t3","entities":[],"aliases":[{"alias_key":"d:zzstranger.test","broker":"ZZ Acme","raw":"zzstranger.test","source":"admin"}]}'::jsonb);
  assert (r->>'queue_entries_linked')::int = 1 and (select status = 'linked' and broker_id is not null from public.broker_sender_queue where sender_key = 'd:zzstranger.test'),
    'giving the sender an alias takes it out of the queue';

  -- ── identity keys are stored without disturbing the listing ───────────────
  -- a probe trigger counts row-trigger firings on the listing table (updated_at cannot show it: now() is the
  -- same instant for the whole transaction)
  create temporary table zz_probe (n integer not null) on commit drop;
  insert into zz_probe values (0);
  create function pg_temp.zz_probe_fn() returns trigger language plpgsql as $f$ begin update zz_probe set n = n + 1; return new; end $f$;
  create trigger zz_probe_trg before update on public.cargo_listings for each row execute function pg_temp.zz_probe_fn();
  insert into public.cargo_listings (ref, commodity_name, cargo_type, qty_min_mt, qty_max_mt)
  values ('ZZ-ID-1', 'ZZ Unobtainium', 'Dry Bulk', 100, 100) returning id into v_l;
  n := public.fn_sync_backfill_identity(jsonb_build_array(jsonb_build_object('id', v_l, 'identity_key', 'v1|L:BGVAR||N:zz|b:' || v_b || '|100|100', 'identity_near', 'L:BGVAR|N:zz|b:' || v_b, 'broker_entity_id', v_b)));
  assert n = 1, 'one listing keyed';
  select zz_probe.n into v_probe from zz_probe;
  assert v_probe = 0, 'an identity key is not a commercial change: no row trigger fired (no updated_at bump, no match refresh)';
  assert (select identity_key like 'v1|L:BGVAR|%' and broker_entity_id = v_b and last_seen_at is not null from public.cargo_listings where id = v_l), 'key, broker and a first last-seen are stored';
  assert public.fn_sync_backfill_identity(jsonb_build_array(jsonb_build_object('id', v_l, 'identity_key', 'v1|L:BGVAR||N:zz|b:' || v_b || '|100|100', 'identity_near', 'L:BGVAR|N:zz|b:' || v_b, 'broker_entity_id', v_b))) = 0,
    'storing the same keys again writes nothing';
  assert (select count(*) from pg_trigger where tgrelid = 'public.cargo_listings'::regclass and not tgisinternal and tgenabled = 'D') = 0, 'every trigger is enabled again afterwards';
  update public.cargo_listings set notes = 'x' where id = v_l;
  select zz_probe.n into v_probe from zz_probe;
  assert v_probe = 1, 'and they fire again on an ordinary update';
  drop trigger zz_probe_trg on public.cargo_listings;
  begin
    perform public.fn_sync_backfill_identity('{"not":"an array"}'::jsonb);
    assert false, 'a non-array was accepted';
  exception when sqlstate '22023' then null; end;

  -- ── the upload checksum on a batch ────────────────────────────────────────
  insert into public.sync_batch (source, status, file_name, file_sha256) values ('upload', 'committed', 'zz.xlsx', repeat('a', 64));
  assert (select count(*) from public.sync_batch where source = 'upload' and file_sha256 = repeat('a', 64) and status = 'committed') = 1, 'a batch records the checksum of its file';

  raise notice 'ALL ASSERTIONS PASSED · duplicate control and the broker list';
end
$smoke$;
rollback;

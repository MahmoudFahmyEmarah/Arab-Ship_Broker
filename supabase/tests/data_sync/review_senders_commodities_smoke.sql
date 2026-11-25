-- Manual Review · senders, the broker list and commodity mapping (25 Nov 2026). Runs after migrations
-- 20261124100000–20261125100000 and rolls everything back. Every name is invented.
--   psql … -f supabase/tests/data_sync/review_senders_commodities_smoke.sql
begin;
do $smoke$
declare
  r        jsonb;
  n        integer;
  v_b      uuid;   -- the broker that stays
  v_new    uuid;   -- a broker created from a sender
  v_l1     uuid;   -- a listing that arrived from the unknown sender
  v_l2     uuid;   -- the same cargo, already under the broker (another source)
  v_l3     uuid;   -- a listing under an unknown commodity name
  v_l5     uuid;
  v_wheat  uuid;
  v_q      uuid;
  v_cid    uuid;
  v_probe  integer;
  v_ver    integer;
  v_bt     uuid;   -- an open batch
  v_bx     uuid;   -- a committed batch
  v_s1     uuid;
  v_s2     uuid;
  v_s3     uuid;
  v_old    uuid;
  v_l6     uuid;
  v_l7     uuid;
  v_q2     uuid;
  v_held   jsonb;
  k_prov   text := 'v1|L:BGVAR||C:zz|d:zzstranger.test|100|100';
  k_name   text := 'v1|L:BGVAR||N:zzhardwheat12pct|d:zzs.test|500|500';
begin
  -- ── one part of a stored identity ─────────────────────────────────────────
  assert public.fn_identity_swap('v1|L:A||C:x|d:s.test|10|', 5, 'd:s.test', 'b:1') = 'v1|L:A||C:x|b:1|10|', 'the sender part is replaced and the empty parts survive';
  assert public.fn_identity_swap('v1|L:A||C:x|d:s.test|10|', 5, 'd:other', 'b:1') = 'v1|L:A||C:x|d:s.test|10|', 'another sender is left alone';
  assert public.fn_identity_swap('L:A|N:k|d:s.test', 2, 'N:k', 'C:9') = 'L:A|C:9|d:s.test', 'the near key takes the same swap';
  assert public.fn_identity_swap('v1|a|b', 2, null, 'x') = 'v1|a|b' and public.fn_identity_swap(null, 2, 'a', 'x') is null, 'nothing to swap → unchanged';

  -- ── a queued sender is linked to a broker ─────────────────────────────────
  perform public.fn_broker_load('{"label":"t","entities":[{"name":"ZZ Northwind","source":"vault:t"}],
                                  "aliases":[{"alias_key":"n:zznorthwind","broker":"ZZ Northwind","raw":"ZZ Northwind","source":"vault:t"}]}'::jsonb);
  select id into v_b from public.broker_entities where lower(name) = 'zz northwind';
  perform public.fn_broker_queue_senders('[{"sender_key":"d:zzstranger.test","raw":"desk@zzstranger.test","source":"email","sample_ref":"EM-1"},
                                          {"sender_key":"p:201000000009","raw":"+20 100 000 0009","source":"whatsapp"},
                                          {"sender_key":"e:zz@free.test","raw":"zz@free.test","source":"email"}]'::jsonb);

  insert into public.cargo_listings (ref, commodity_name, cargo_type, qty_min_mt, qty_max_mt) values ('ZZ-RV-1', 'ZZ Unobtainium', 'Dry Bulk', 100, 100) returning id into v_l1;
  insert into public.cargo_listings (ref, commodity_name, cargo_type, qty_min_mt, qty_max_mt) values ('ZZ-RV-2', 'ZZ Unobtainium', 'Dry Bulk', 100, 100) returning id into v_l2;
  perform public.fn_sync_backfill_identity(jsonb_build_array(
    jsonb_build_object('id', v_l1, 'identity_key', k_prov, 'identity_near', 'L:BGVAR|C:zz|d:zzstranger.test', 'broker_entity_id', ''),
    jsonb_build_object('id', v_l2, 'identity_key', 'v1|L:BGVAR||C:zz|b:' || v_b || '|100|100', 'identity_near', 'L:BGVAR|C:zz|b:' || v_b, 'broker_entity_id', v_b, 'sender_key', 'n:zznorthwind')));
  assert (select sender_key is null from public.cargo_listings where id = v_l1) and (select sender_key = 'n:zznorthwind' from public.cargo_listings where id = v_l2),
    'the backfill stores a sender key only when it is given one';

  create temporary table zz_probe (n integer not null) on commit drop;
  insert into zz_probe values (0);
  create function pg_temp.zz_probe_fn() returns trigger language plpgsql as $f$ begin update zz_probe set n = n + 1; return new; end $f$;
  create trigger zz_probe_trg before update on public.cargo_listings for each row execute function pg_temp.zz_probe_fn();

  r := public.fn_broker_link_sender('d:zzstranger.test', v_b);
  assert (r->>'listings_rekeyed')::int = 1 and (r->>'broker_id')::uuid = v_b and not (r->>'broker_created')::boolean, format('one listing moves onto the broker (%s)', r);
  assert (select identity_key = 'v1|L:BGVAR||C:zz|b:' || v_b || '|100|100' and identity_near = 'L:BGVAR|C:zz|b:' || v_b
                 and broker_entity_id = v_b and sender_key = 'd:zzstranger.test' from public.cargo_listings where id = v_l1),
    'its identity now names the broker, and it remembers the sender it arrived under';
  assert jsonb_array_length(r->'twins') = 1 and (r->'twins'->0->>'count')::int = 2, format('the two listings are reported as the same cargo — nothing is merged (%s)', r->'twins');
  assert (select count(*) from public.cargo_listings where id in (v_l1, v_l2)) = 2, 'both listings are still there';
  assert (select status = 'linked' and broker_id = v_b from public.broker_sender_queue where sender_key = 'd:zzstranger.test')
     and (select broker_id = v_b and source = 'review' from public.broker_aliases where alias_key = 'd:zzstranger.test'), 'the queue entry is linked and the alias saved';
  select zz_probe.n into v_probe from zz_probe;
  assert v_probe = 0, 'a re-key is not a commercial change: no row trigger fired';
  assert (select count(*) from pg_trigger where tgrelid = 'public.cargo_listings'::regclass and not tgisinternal and tgenabled = 'D') = 0, 'every trigger is on again';
  begin
    perform public.fn_broker_link_sender('d:zzstranger.test', v_b);
    assert false, 'a linked sender was linked again';
  exception when sqlstate '55000' then null; end;
  begin
    perform public.fn_broker_link_sender('p:201000000009');
    assert false, 'a link with no broker was accepted';
  exception when sqlstate '22023' then null; end;
  begin
    perform public.fn_broker_link_sender('d:nobody.test', v_b);
    assert false, 'a sender that is not queued was linked';
  exception when sqlstate 'P0002' then null; end;

  -- a new broker from the sender
  r := public.fn_broker_link_sender('p:201000000009', null, 'ZZ Newco', 'n:zznewco');
  v_new := (r->>'broker_id')::uuid;
  assert (r->>'broker_created')::boolean and v_new <> v_b
     and (select count(*) from public.broker_aliases where broker_id = v_new and alias_key in ('p:201000000009', 'n:zznewco')) = 2,
    format('a new broker is created and known by the sender and by its own name (%s)', r);

  -- ── unlink: exactly the sender's listings go back ─────────────────────────
  r := public.fn_broker_unlink_sender('d:zzstranger.test');
  assert (r->>'listings_rekeyed')::int = 1, format('one listing goes back (%s)', r);
  assert (select identity_key = k_prov and identity_near = 'L:BGVAR|C:zz|d:zzstranger.test' and broker_entity_id is null from public.cargo_listings where id = v_l1),
    'the listing is under its provisional sender again';
  assert (select broker_entity_id = v_b and identity_key like '%|b:' || v_b || '|%' from public.cargo_listings where id = v_l2), 'the broker''s own listing is not touched';
  assert (select status = 'pending' and broker_id is null from public.broker_sender_queue where sender_key = 'd:zzstranger.test')
     and not exists (select 1 from public.broker_aliases where alias_key = 'd:zzstranger.test'), 'the sender waits in the queue again, the alias is gone';
  begin
    perform public.fn_broker_unlink_sender('d:zzstranger.test');
    assert false, 'an unlinked sender was unlinked';
  exception when sqlstate 'P0002' then null; end;

  -- ── rename ────────────────────────────────────────────────────────────────
  r := public.fn_broker_rename(v_b, 'ZZ Northwind Shipping', 'n:zznorthwindshipping');
  assert (r->>'renamed')::boolean and (r->>'alias_added')::boolean
     and (select count(*) from public.broker_aliases where broker_id = v_b and alias_key in ('n:zznorthwind', 'n:zznorthwindshipping')) = 2,
    'renamed; the old name and the new one both resolve to it';
  begin
    perform public.fn_broker_rename(v_b, 'zz newco');
    assert false, 'two brokers were given one name';
  exception when sqlstate '23505' then null; end;

  -- ── merge two brokers, and undo it ────────────────────────────────────────
  perform public.fn_broker_link_sender('d:zzstranger.test', v_new);
  assert (select identity_key like '%|b:' || v_new || '|%' from public.cargo_listings where id = v_l1), 'the listing is under the new broker';
  r := public.fn_broker_merge(v_new, v_b);
  assert (r->>'aliases_moved')::int = 3 and (r->>'listings_rekeyed')::int = 1 and jsonb_array_length(r->'twins') = 1, format('three aliases and one listing move; the twin shows (%s)', r);
  assert (select merged_into = v_b and not is_active from public.broker_entities where id = v_new), 'the merged entry is retired, pointing at the one that stays';
  assert (select identity_key = (select identity_key from public.cargo_listings where id = v_l2) from public.cargo_listings where id = v_l1), 'both listings now carry one identity';
  begin
    perform public.fn_broker_merge(v_new, v_b);
    assert false, 'a merged broker was merged again';
  exception when sqlstate '55000' then null; end;
  begin
    perform public.fn_broker_merge(v_b, v_b);
    assert false, 'a broker was merged into itself';
  exception when sqlstate '22023' then null; end;
  -- a sender linked to the retired entry lands on the broker that stays
  r := public.fn_broker_link_sender('e:zz@free.test', v_new);
  assert (r->>'broker_id')::uuid = v_b, 'linking to a merged broker links to the one it was merged into';

  r := public.fn_broker_unmerge(v_new);
  assert (r->>'aliases_returned')::int = 3 and (r->>'listings_rekeyed')::int = 1, format('its own aliases and its own listing come back (%s)', r);
  assert (select merged_into is null and is_active from public.broker_entities where id = v_new)
     and (select identity_key like '%|b:' || v_new || '|%' and broker_entity_id = v_new from public.cargo_listings where id = v_l1)
     and (select broker_entity_id = v_b from public.cargo_listings where id = v_l2)
     and (select broker_id = v_b from public.broker_aliases where alias_key = 'e:zz@free.test'),
    'the entry is active again with what was its own; what was linked after the merge stays where it was put';
  select zz_probe.n into v_probe from zz_probe;
  assert v_probe = 0, 'none of the broker operations fired a row trigger on a listing';
  drop trigger zz_probe_trg on public.cargo_listings;

  -- ── an unknown commodity name: another name for one we hold ───────────────
  select id into v_wheat from public.commodities where canonical_name = 'Wheat' and is_active;
  assert v_wheat is not null, 'the catalogue holds Wheat';
  insert into public.commodity_review_queue (raw_name, sample_ref, source) values ('ZZ Hard Wheat 12pct', 'ZZ-RV-3', 'email') returning id into v_q;
  insert into public.cargo_listings (ref, commodity_name, cargo_type, packaging_type, qty_min_mt, qty_max_mt)
  values ('ZZ-RV-3', 'ZZ Hard Wheat 12pct', 'Break Bulk', 'in bulk', 500, 500) returning id into v_l3;
  perform public.fn_sync_backfill_identity(jsonb_build_array(
    jsonb_build_object('id', v_l3, 'identity_key', k_name, 'identity_near', 'L:BGVAR|N:zzhardwheat12pct|d:zzs.test', 'broker_entity_id', '')));
  assert (select commodity_id is null and 'UNMAPPED' = any (resolve_flags) from public.cargo_listings where id = v_l3), 'the listing is live and unmapped';
  r := public.fn_commodity_review_usage('zz hard wheat 12PCT', 'zzhardwheat12pct');
  assert (r->>'live')::int = 1 and r->'sample_refs' ? 'ZZ-RV-3', format('the form can say how many listings use the name (%s)', r);

  select public.fn_classification_ref_version() into v_ver;
  r := public.fn_commodity_review_resolve(v_q, 'alias', v_wheat, null, 'zzhardwheat12pct');
  assert (r->>'listings_relinked')::int = 1 and (r->>'alias_added')::boolean and not (r->>'commodity_created')::boolean and jsonb_array_length(r->'skipped') = 0,
    format('the name becomes an alias and its listing is relinked (%s)', r);
  assert (r->>'cargo_type_changed')::int = 1, 'the listing was Break Bulk; wheat in bulk is Dry Bulk';
  assert public.fn_classification_ref_version() > v_ver and (r->>'ref_version')::int = public.fn_classification_ref_version()
     and (select count(*) from public.classification_ref_versions where version > v_ver) = 1, 'a change of the rules is ONE new reference version';
  v_ver := public.fn_classification_ref_version() - 1;
  assert (select commodity_id = v_wheat and commodity_name = 'Wheat' and asb_regime::text = 'GRAIN' and cargo_type::text = 'Dry Bulk' and is_grain_cargo
                 and ref_version = v_ver + 1 and identity_key = 'v1|L:BGVAR||C:' || v_wheat || '|d:zzs.test|500|500'
                 and identity_near = 'L:BGVAR|C:' || v_wheat || '|d:zzs.test'
            from public.cargo_listings where id = v_l3),
    'the listing is re-classified by the trigger and its identity names the commodity';
  assert (public.fn_resolve_cargo_class(null, 'zz hard wheat 12pct', 'in bulk')->>'matched')::boolean, 'the next message with this name resolves';
  assert (select status = 'mapped' and resolution = 'alias' and mapped_commodity_id = v_wheat from public.commodity_review_queue where id = v_q)
     and exists (select 1 from public.market_names where market_name = 'ZZ Hard Wheat 12pct' and regime::text = 'GRAIN'), 'the queue entry is mapped; market_names is in step';
  begin
    perform public.fn_commodity_review_resolve(v_q, 'alias', v_wheat);
    assert false, 'a mapped name was mapped again';
  exception when sqlstate '55000' then null; end;

  r := public.fn_commodity_review_undo(v_q);
  assert (r->>'listings_restored')::int = 1 and (r->>'listings_left')::int = 0 and not (r->>'commodity_removed')::boolean, format('undo restores the listing (%s)', r);
  assert (select commodity_id is null and commodity_name = 'ZZ Hard Wheat 12pct' and cargo_type::text = 'Break Bulk' and not coalesce(is_grain_cargo, false)
                 and identity_key = k_name and 'UNMAPPED' = any (resolve_flags) from public.cargo_listings where id = v_l3),
    'the listing is exactly as it was';
  assert not (public.fn_resolve_cargo_class(null, 'ZZ Hard Wheat 12pct', 'in bulk')->>'matched')::boolean
     and not exists (select 1 from public.market_names where market_name = 'ZZ Hard Wheat 12pct')
     and (select status = 'pending' and mapped_commodity_id is null and resolution is null from public.commodity_review_queue where id = v_q)
     and not exists (select 1 from public.classification_sync_audit where sync_label = 'review:' || v_q)
     and exists (select 1 from public.commodities where id = v_wheat and is_active),
    'the alias and the market name are gone, the name is pending, Wheat is untouched';
  assert (select count(*) from pg_trigger where tgrelid = 'public.cargo_listings'::regclass and not tgisinternal and tgenabled = 'D') = 0, 'the classification trigger is on again';

  -- ── an unknown commodity name: a new commodity ────────────────────────────
  begin
    perform public.fn_commodity_review_resolve(v_q, 'new', null, '{"name":"ZZ Unobtainium Ore","family":"Salt & Minerals","regime":"IMSBC","code":"ZZ ORE","default_packing":"Bulk"}'::jsonb);
    assert false, 'an IMSBC commodity was accepted without its group';
  exception when sqlstate '22023' then null; end;
  begin
    perform public.fn_commodity_review_resolve(v_q, 'new', null, '{"name":"ZZ Unobtainium Ore","family":"Ores","regime":"IMSBC","code":"ZZ ORE","hazard_group":"C","default_packing":"Bulk"}'::jsonb);
    assert false, 'a family outside the eleven was accepted';
  exception when sqlstate '22023' then null; end;
  begin
    perform public.fn_commodity_review_resolve(v_q, 'new', null, '{"name":"wheat","family":"Grains & Oilseeds","regime":"GRAIN","code":"GRAIN","default_packing":"Bulk"}'::jsonb);
    assert false, 'a commodity the catalogue already holds was created again';
  exception when sqlstate '23505' then null; end;

  r := public.fn_commodity_review_resolve(v_q, 'new', null,
        '{"name":"ZZ Unobtainium Ore","family":"Salt & Minerals","regime":"IMSBC","code":"ZZ ORE","hazard_group":"C","default_packing":"Bulk","note":"smoke"}'::jsonb, 'zzhardwheat12pct');
  v_cid := (r->>'commodity_id')::uuid;
  assert (r->>'commodity_created')::boolean and (r->>'alias_added')::boolean and (r->>'listings_relinked')::int = 1, format('a new commodity, known by the queued name too (%s)', r);
  assert (select regime::text = 'IMSBC' and hazard_group = 'C' and family = 'Salt & Minerals' and default_packing = 'Bulk' and cargo_type::text = 'Dry Bulk'
                 and imsbc_category::text = 'Cat_C' and not is_grain and 'ZZ Hard Wheat 12pct' = any (display_aliases) from public.commodities where id = v_cid),
    'the catalogue row carries the contract''s fields';
  assert (select commodity_id = v_cid and commodity_name = 'ZZ Unobtainium Ore' and asb_regime::text = 'IMSBC' and hazard_group = 'C' and commodity_category = 'Salt & Minerals'
            from public.cargo_listings where id = v_l3), 'the listing is classified under it';
  -- a GRAIN commodity never keeps a hazard group, whatever the form sent
  insert into public.commodity_review_queue (raw_name, source) values ('ZZ Spelt', 'email');
  r := public.fn_commodity_review_resolve((select id from public.commodity_review_queue where raw_name = 'ZZ Spelt'), 'new', null,
        '{"name":"ZZ Spelt","family":"Grains & Oilseeds","regime":"grain","code":"GRAIN","hazard_group":"B","default_packing":"Bulk","dry_css":true}'::jsonb);
  assert (select hazard_group = '-' and is_grain and not dry_css and coalesce(display_aliases, '{}') = '{}' from public.commodities where id = (r->>'commodity_id')::uuid)
     and not (r->>'alias_added')::boolean, 'no group outside IMSBC, no dry-CSS outside CSS, and a name is not its own alias';

  -- undo refuses once something else depends on the commodity it created
  insert into public.cargo_listings (ref, commodity_id, commodity_name, cargo_type, qty_min_mt, qty_max_mt)
  values ('ZZ-RV-5', v_cid, 'ZZ Unobtainium Ore', 'Dry Bulk', 10, 10) returning id into v_l5;
  begin
    perform public.fn_commodity_review_undo(v_q);
    assert false, 'a commodity another listing uses was removed';
  exception when sqlstate '55000' then null; end;
  assert exists (select 1 from public.commodities where id = v_cid) and (select commodity_id = v_cid from public.cargo_listings where id = v_l3), 'a refused undo changes nothing';
  delete from public.cargo_listings where id = v_l5;
  r := public.fn_commodity_review_undo(v_q);
  assert (r->>'commodity_removed')::boolean and (r->>'listings_restored')::int = 1
     and not exists (select 1 from public.commodities where id = v_cid)
     and (select commodity_id is null and identity_key = k_name from public.cargo_listings where id = v_l3)
     and not exists (select 1 from public.market_names where market_name in ('ZZ Unobtainium Ore', 'ZZ Hard Wheat 12pct')),
    format('undo removes the commodity it created and restores the listing (%s)', r);
  begin
    perform public.fn_commodity_review_undo(v_q);
    assert false, 'a pending name was undone';
  exception when sqlstate '55000' then null; end;

  -- ══ what the non-author review asked to see proven (25 Nov 2026) ══════════

  -- ── the rows of OPEN batches follow a re-key; a finished batch's rows do not ─
  insert into public.sync_batch (source, status, file_name) values ('email', 'draft', 'zz-open') returning id into v_bt;
  insert into public.sync_batch (source, status, file_name) values ('email', 'committed', 'zz-done') returning id into v_bx;
  insert into public.sync_staged_row (batch_id, sheet, target_table, key_column, business_key, classification, payload, raw)
  values (v_bt, 'cargo', 'cargo_listings', 'ref', 'ZZ-ST-1', 'new',
          jsonb_build_object('ref', 'ZZ-ST-1', 'identity_key', 'v1|L:BGVAR||C:zz|d:zzlate.test|7|7', 'identity_near', 'L:BGVAR|C:zz|d:zzlate.test', 'sender_key', 'd:zzlate.test'),
          jsonb_build_object('_SENDER_KEY', 'd:zzlate.test')) returning id into v_s1;
  insert into public.sync_staged_row (batch_id, sheet, target_table, key_column, business_key, classification, payload, raw)
  values (v_bx, 'cargo', 'cargo_listings', 'ref', 'ZZ-ST-2', 'unchanged',
          jsonb_build_object('ref', 'ZZ-ST-2', 'identity_key', 'v1|L:BGVAR||C:zz|d:zzlate.test|7|7', 'sender_key', 'd:zzlate.test'), '{}'::jsonb) returning id into v_s2;
  perform public.fn_broker_queue_senders('[{"sender_key":"d:zzlate.test","raw":"a@zzlate.test","source":"email"}]'::jsonb);
  r := public.fn_broker_link_sender('d:zzlate.test', v_b);
  assert jsonb_array_length(r->'staged') = 1 and (r->'staged'->0->>'id')::uuid = v_s1 and (r->'staged'->0->>'batch_id')::uuid = v_bt and r->'staged'->0->>'source' = 'email',
    format('the link reports the staged row it re-keyed, so the gate can judge it again (%s)', r->'staged');
  assert (select payload->>'identity_key' = 'v1|L:BGVAR||C:zz|b:' || v_b || '|7|7' and payload->>'identity_near' = 'L:BGVAR|C:zz|b:' || v_b
                 and payload->>'broker_entity_id' = v_b::text and payload->>'sender_key' = 'd:zzlate.test'
                 and raw->>'_SENDER_KEY' = 'b:' || v_b and raw->>'IDENTITY_KEY' = payload->>'identity_key'
            from public.sync_staged_row where id = v_s1), 'a row waiting in an open batch commits under the broker, not under the old sender';
  assert (select payload->>'identity_key' like '%|d:zzlate.test|%' and not payload ? 'broker_entity_id' from public.sync_staged_row where id = v_s2), 'a leftover row of a finished batch is not touched';
  r := public.fn_broker_unlink_sender('d:zzlate.test');
  assert jsonb_array_length(r->'staged') = 1
     and (select payload->>'identity_key' = 'v1|L:BGVAR||C:zz|d:zzlate.test|7|7' and payload->'broker_entity_id' = 'null'::jsonb and raw->>'_SENDER_KEY' = 'd:zzlate.test'
            from public.sync_staged_row where id = v_s1), 'and an unlink takes the staged row back with the listings';

  -- ── an alias sitting on a RETIRED broker unlinks the listings of the broker it answers as ─
  insert into public.broker_entities (name, source) values ('ZZ Old Name', 'platform') returning id into v_old;
  perform public.fn_broker_merge(v_old, v_b);
  insert into public.broker_aliases (alias_key, broker_id, raw, source) values ('n:zzoldname', v_old, 'ZZ Old Name', 'platform');
  insert into public.cargo_listings (ref, commodity_name, cargo_type, qty_min_mt, qty_max_mt) values ('ZZ-RV-6', 'ZZ Unobtainium', 'Dry Bulk', 60, 60) returning id into v_l6;
  perform public.fn_sync_backfill_identity(jsonb_build_array(
    jsonb_build_object('id', v_l6, 'identity_key', 'v1|L:BGVAR||C:zz|b:' || v_b || '|60|60', 'identity_near', 'L:BGVAR|C:zz|b:' || v_b, 'broker_entity_id', v_b, 'sender_key', 'n:zzoldname')));
  r := public.fn_broker_unlink_sender('n:zzoldname');
  assert (r->>'listings_rekeyed')::int = 1 and (r->>'broker_id')::uuid = v_b
     and (select identity_key = 'v1|L:BGVAR||C:zz|n:zzoldname|60|60' and broker_entity_id is null from public.cargo_listings where id = v_l6),
    format('the listing was keyed on the broker the alias answers as, and that is where it is taken from (%s)', r);

  -- ── a NEW broker cannot take a name that is already how another broker is written ─
  perform public.fn_broker_queue_senders('[{"sender_key":"e:zz2@free.test","raw":"zz2@free.test","source":"email"}]'::jsonb);
  begin
    perform public.fn_broker_link_sender('e:zz2@free.test', null, 'ZZ Northwind', 'n:zznorthwind');
    assert false, 'a second broker was made of a name that already resolves to another';
  exception when sqlstate '23505' then null; end;
  assert not exists (select 1 from public.broker_entities where lower(name) = 'zz northwind')
     and (select status = 'pending' from public.broker_sender_queue where sender_key = 'e:zz2@free.test'), 'nothing was created and the sender still waits';

  -- ── undo after the sender was linked: the link survives, only the commodity goes back ─
  r := public.fn_commodity_review_resolve(v_q, 'alias', v_wheat, null, null);   -- no key given: the listing's own name part is used
  assert (r->>'listings_relinked')::int = 1
     and (select identity_key = 'v1|L:BGVAR||C:' || v_wheat || '|d:zzs.test|500|500' and identity_near = 'L:BGVAR|C:' || v_wheat || '|d:zzs.test' from public.cargo_listings where id = v_l3),
    'without a key from the caller the listing''s own N: part is swapped';
  perform public.fn_broker_queue_senders('[{"sender_key":"d:zzs.test","raw":"desk@zzs.test","source":"email"}]'::jsonb);
  perform public.fn_broker_link_sender('d:zzs.test', v_b);
  assert (select identity_key = 'v1|L:BGVAR||C:' || v_wheat || '|b:' || v_b || '|500|500' and broker_entity_id = v_b from public.cargo_listings where id = v_l3), 'mapped, then linked';
  r := public.fn_commodity_review_undo(v_q);
  assert (r->>'listings_restored')::int = 1
     and (select commodity_id is null and commodity_name = 'ZZ Hard Wheat 12pct' and broker_entity_id = v_b
                 and identity_key = 'v1|L:BGVAR||N:zzhardwheat12pct|b:' || v_b || '|500|500'
                 and identity_near = 'L:BGVAR|N:zzhardwheat12pct|b:' || v_b
            from public.cargo_listings where id = v_l3),
    'the undo takes back the commodity part only: the listing is still under its broker, and its identity says so';
  r := public.fn_broker_unlink_sender('d:zzs.test');
  assert (r->>'listings_rekeyed')::int = 1 and (select identity_key = k_name and broker_entity_id is null from public.cargo_listings where id = v_l3),
    'so the link can still be undone, and the listing is exactly where it began';

  -- ── undo of a NEW commodity: a deleted listing, a leftover of a finished batch and a released row do not block it ─
  insert into public.cargo_listings (ref, commodity_name, cargo_type, qty_min_mt, qty_max_mt) values ('ZZ-RV-7', 'ZZ Hard Wheat 12pct', 'Break Bulk', 70, 70) returning id into v_l7;
  r := public.fn_commodity_review_resolve(v_q, 'new', null,
        '{"name":"ZZ Unobtainium Ore","family":"Salt & Minerals","regime":"IMSBC","code":"ZZ ORE","hazard_group":"C","default_packing":"Bulk"}'::jsonb, 'zzhardwheat12pct');
  v_cid := (r->>'commodity_id')::uuid;
  assert (r->>'listings_relinked')::int = 2, format('two listings carry the name (%s)', r);
  -- what the application does when it releases a held row: the row takes the commodity and keeps what it was
  v_held := jsonb_build_object('ref', 'ZZ-ST-3', 'commodity_name', 'ZZ Hard Wheat 12pct', 'notes', 'as staged');
  insert into public.sync_staged_row (batch_id, sheet, target_table, key_column, business_key, classification, payload, raw, flags)
  values (v_bt, 'cargo', 'cargo_listings', 'ref', 'ZZ-ST-3', 'new',
          v_held || jsonb_build_object('commodity_id', v_cid, 'commodity_name', 'ZZ Unobtainium Ore'),
          jsonb_build_object('_UNMAPPED', false, '_RELEASED_BY', v_q::text,
                             '_HELD_BEFORE', jsonb_build_object('payload', v_held, 'raw', jsonb_build_object('_UNMAPPED', true), 'flags', '[{"level":"error","msg":"held"}]'::jsonb, 'diff', null, 'classification', 'invalid')),
          '[]'::jsonb) returning id into v_s3;
  insert into public.sync_staged_row (batch_id, sheet, target_table, key_column, business_key, classification, payload)
  values (v_bx, 'cargo', 'cargo_listings', 'ref', 'ZZ-ST-4', 'unchanged', jsonb_build_object('ref', 'ZZ-ST-4', 'commodity_id', v_cid));
  delete from public.cargo_listings where id = v_l7;
  r := public.fn_commodity_review_undo(v_q);
  assert (r->>'listings_restored')::int = 1 and (r->>'listings_left')::int = 1 and (r->>'rows_held_again')::int = 1 and (r->>'commodity_removed')::boolean,
    format('one listing restored, the deleted one counted and not in the way, the released row held again, the commodity removed (%s)', r);
  assert (select payload = v_held and raw = '{"_UNMAPPED": true}'::jsonb and classification = 'invalid' and diff is null and flags->0->>'msg' = 'held'
            from public.sync_staged_row where id = v_s3), 'the released row is exactly the held row it was';
  assert not exists (select 1 from public.commodities where id = v_cid) and (select identity_key = k_name from public.cargo_listings where id = v_l3), 'and the rest is back';

  -- ── a second queued name mapped onto the created commodity keeps it ───────
  r := public.fn_commodity_review_resolve(v_q, 'new', null,
        '{"name":"ZZ Unobtainium Ore","family":"Salt & Minerals","regime":"IMSBC","code":"ZZ ORE","hazard_group":"C","default_packing":"Bulk"}'::jsonb, 'zzhardwheat12pct');
  v_cid := (r->>'commodity_id')::uuid;
  insert into public.commodity_review_queue (raw_name, source) values ('ZZ Unob. Ore fines', 'email') returning id into v_q2;
  perform public.fn_commodity_review_resolve(v_q2, 'alias', v_cid);
  begin
    perform public.fn_commodity_review_undo(v_q);
    assert false, 'a commodity another queued name was mapped onto was removed';
  exception when sqlstate '55000' then null; end;
  perform public.fn_commodity_review_undo(v_q2);
  r := public.fn_commodity_review_undo(v_q);
  assert (r->>'commodity_removed')::boolean and not exists (select 1 from public.commodities where id = v_cid), 'once the second name is unmapped, the first can be';

  -- ── the undo removes only the market names THIS mapping inserted ──────────
  insert into public.commodity_review_queue (raw_name, source) values ('zz casey', 'email') returning id into v_q2;
  r := public.fn_commodity_review_resolve(v_q2, 'new', null, '{"name":"ZZ Casey","family":"General & Bagged Cargo","regime":"CSS","code":"CSS-12","default_packing":"Unverified"}'::jsonb);
  assert not (r->>'alias_added')::boolean
     and (select count(*) from public.classification_sync_audit where sync_label = 'review:' || v_q2 and kind = 'market_name_inserted') = 1
     and not exists (select 1 from public.market_names where market_name = 'zz casey'), 'a name that differs only in case is not a second market name, and is not recorded as one';
  insert into public.market_names (market_name, regime) values ('zz casey', 'CSS');
  perform public.fn_commodity_review_undo(v_q2);
  assert exists (select 1 from public.market_names where market_name = 'zz casey') and not exists (select 1 from public.market_names where market_name = 'ZZ Casey'),
    'a market name that arrived another way survives the undo';

  raise notice 'ALL ASSERTIONS PASSED · Manual Review senders, brokers and commodity mapping';
end
$smoke$;
rollback;

-- Commodities rules editor (25–26 Nov 2026). Runs after migrations 20261124100000–20261126100000 and rolls
-- everything back. Every name it adds is invented.
--   psql … -f supabase/tests/classification/rules_editor_smoke.sql
begin;
do $smoke$
declare
  r     jsonb;
  n     integer;
  v_bad text;
  v_admin uuid := '00000000-0000-4000-8000-00000000c0a1';   -- a super admin
  v_sub   uuid := '00000000-0000-4000-8000-00000000c0a2';   -- a sub admin
  v_c     uuid;
  v_l1    uuid;  v_l2 uuid;  v_l3 uuid;  v_l4 uuid;  v_l5 uuid;
  v_q     uuid;
  v_ver   integer;
  v_rev   integer;
  p       jsonb;
begin
  -- ══ STAGE A · the member picker and the Ledger readout after the vault sync ══

  -- the catalogue files combined cargoes as MULTI-PARCEL (the state the picker was not written for)
  assert exists (select 1 from public.market_names where regime::text = 'MULTI-PARCEL' and market_name like '%+%'),
    'the reference holds combined "+" names under MULTI-PARCEL';
  insert into public.market_names (market_name, regime, code, group_or_cat, note)
  values ('ZZ Corn + ZZ Wheat', 'MULTI-PARCEL', 'MULTI', '-', 'smoke'), ('ZZ Unplaced Name', 'UNMAPPED', null, null, 'smoke'),
         ('ZZ Corn Single', 'GRAIN', 'GRAIN', '-', 'smoke');

  select count(*) into n from public.search_commodity_names('zz corn', 60);
  assert n = 1 and (select display_name = 'ZZ Corn Single' and regime = 'GRAIN' and form = 'dry-bulk' from public.search_commodity_names('zz corn', 60)),
    format('the picker offers the single commodity and not the combined one (% hits)', n);
  assert (select count(*) from public.search_commodity_names('zz unplaced', 60)) = 0, 'an UNMAPPED name is still hidden';
  select count(*) into n from public.search_commodity_names('+', 60) s where s.source = 'market';
  assert n = 0, format('no combined market name is offered at all (% found)', n);
  select string_agg(s.display_name, ', ') into v_bad
    from (select distinct m.market_name from public.market_names m where m.regime::text in ('MULTI-PARCEL', 'UNMAPPED')) x
    cross join lateral public.search_commodity_names(x.market_name, 60) s
   where s.source = 'market' and lower(s.display_name) = lower(x.market_name);
  assert v_bad is null, format('a multi-parcel or unmapped market name is offered by its own name: %', v_bad);
  -- the rest of the picker is as it was: a plain grain still comes back
  assert exists (select 1 from public.search_commodity_names('wheat', 60) where lower(display_name) = 'wheat'), 'Wheat is still offered';

  -- "-" is the contract's "no hazard group", not a group to show
  r := public.fn_classify_commodity('ZZ Corn Single');
  assert (r->>'matched')::boolean and r->>'regime' = 'GRAIN' and r->>'group_or_cat' is distinct from '-',
    format('a GRAIN name does not read "-" as its group (%s)', r);
  select string_agg(m.market_name, ', ' order by m.market_name) into v_bad
    from public.market_names m
   where (public.fn_classify_commodity(m.market_name)->>'group_or_cat') = '-';
  assert v_bad is null, format('the readout shows "-" as a group for: %', left(v_bad, 300));
  -- an IMSBC name keeps its real group
  assert not exists (select 1 from public.market_names m
                      where m.regime::text = 'IMSBC' and m.group_or_cat in ('A', 'B', 'C', 'A and B')
                        and coalesce(public.fn_classify_commodity(m.market_name)->>'group_or_cat', '') = ''),
    'an IMSBC name still shows a group';
  -- a combined name is recognised as such by the classifier (the form splits it into parcels)
  r := public.fn_classify_commodity('ZZ Corn + ZZ Wheat');
  assert (r->>'matched')::boolean and r->>'regime' = 'MULTI-PARCEL', format('the classifier names the multi-parcel regime (%s)', r);

  -- ══ STAGE B · the engine: preview, apply, re-classification ═════════════

  set local session_replication_role = replica;
  insert into auth.users (id, email, aud, role) values (v_admin, 'zz-super@rules.test', 'authenticated', 'authenticated'), (v_sub, 'zz-sub@rules.test', 'authenticated', 'authenticated');
  insert into public.users (id, supabase_user_id, email, full_name, company, role, admin_tier, subscription_tier, is_active)
  values (v_admin, v_admin, 'zz-super@rules.test', 'ZZ Super', 'Arab ShipBroker', 'admin', 'super', 'T4', true),
         (v_sub, v_sub, 'zz-sub@rules.test', 'ZZ Sub', 'Arab ShipBroker', 'admin', 'sub', 'T4', true);
  set local session_replication_role = origin;

  -- the resolver split changed nothing: the public function and the core agree on a real commodity
  assert (select public.fn_resolve_cargo_class(c.id, null, 'in bb', null) = public.fn_resolve_cargo_class_core(c, c.canonical_name, 'in bb', null)
            from public.commodities c where c.canonical_name = 'Wheat'), 'the public resolver is its lookup plus the core';

  -- ── who, and why ──────────────────────────────────────────────────────────
  p := '{"canonical_name":"ZZ Sugarine","regime":"CSS","official_code":"CSS-12","family":"General & Bagged Cargo","default_packing":"Unverified"}'::jsonb;
  begin
    perform public.fn_commodity_rule_apply(null, p, 'smoke', null, v_sub);
    assert false, 'a sub admin changed a rule';
  exception when sqlstate '42501' then null; end;
  begin
    perform public.fn_commodity_rule_apply(null, p, '   ', null, v_admin);
    assert false, 'a change without a note was accepted';
  exception when sqlstate '22023' then null; end;
  begin
    perform public.fn_commodity_rule_apply(null, p || '{"family":"Ores"}'::jsonb, 'smoke', null, v_admin);
    assert false, 'a family outside the closed set was accepted';
  exception when sqlstate '22023' then null; end;
  begin
    perform public.fn_commodity_rule_apply(null, p || '{"regime":"IMSBC"}'::jsonb, 'smoke', null, v_admin);
    assert false, 'an IMSBC commodity was accepted without its group';
  exception when sqlstate '22023' then null; end;
  begin
    perform public.fn_commodity_rule_apply(null, p || '{"sort_order":1}'::jsonb, 'smoke', null, v_admin);
    assert false, 'a field that is not a rule field was accepted';
  exception when sqlstate '22023' then null; end;

  -- ── create ────────────────────────────────────────────────────────────────
  select public.fn_classification_ref_version() into v_ver;
  r := public.fn_commodity_rule_apply(null, p || '{"hazard_group":"B","dry_css":false}'::jsonb, 'a new commodity for the smoke', null, v_admin);
  v_c := (r->>'commodity_id')::uuid;
  assert r->>'kind' = 'create' and (r->>'ref_version')::int > v_ver and (r->>'ref_version')::int = public.fn_classification_ref_version()
     and (select count(*) from public.classification_ref_versions where version > v_ver) = 1 and (r->>'rule_rev')::int = 1, format('created as ONE new version (%s)', r);
  v_ver := (r->>'ref_version')::int;
  assert (select regime::text = 'CSS' and hazard_group = '-' and cargo_type::text = 'Break Bulk' and imsbc_category::text = 'Non_DG' and not is_grain
                 and category_label = 'General & Bagged Cargo' and is_active from public.commodities where id = v_c),
    'no hazard group outside IMSBC, and the legacy columns are derived';
  assert (select regime::text = 'CSS' and code = 'CSS-12' and group_or_cat = '-' from public.market_names where market_name = 'ZZ Sugarine'), 'market_names has the new name';
  assert (select kind = 'create' and note = 'a new commodity for the smoke' and actor = v_admin and ref_version = v_ver from public.classification_changes where id = (r->>'change_id')::uuid), 'the history has it';

  -- three listings: nothing said about packing, in bags, in bulk
  insert into public.cargo_listings (ref, commodity_name, cargo_type, qty_min_mt, qty_max_mt) values ('ZZ-RE-1', 'ZZ Sugarine', 'Break Bulk', 100, 100) returning id into v_l1;
  insert into public.cargo_listings (ref, commodity_name, cargo_type, packaging_type, qty_min_mt, qty_max_mt) values ('ZZ-RE-2', 'ZZ Sugarine', 'Break Bulk', 'in bags', 200, 200) returning id into v_l2;
  insert into public.cargo_listings (ref, commodity_name, cargo_type, packaging_type, qty_min_mt, qty_max_mt) values ('ZZ-RE-3', 'ZZ Sugarine', 'Break Bulk', 'in bulk', 300, 300) returning id into v_l3;
  assert (select count(*) from public.cargo_listings where id in (v_l1, v_l2, v_l3) and commodity_id = v_c and cargo_type::text = 'Break Bulk' and asb_code = 'CSS-12') = 3,
    'under CSS all three are Break Bulk / CSS-12';

  -- ── preview: the numbers, and nothing written ─────────────────────────────
  p := '{"regime":"IMSBC","official_code":"ZZ SUGAR","hazard_group":"C","default_packing":"Bulk"}'::jsonb;
  select rule_rev into v_rev from public.commodities where id = v_c;
  select public.fn_classification_ref_version() into v_ver;
  r := public.fn_commodity_rule_preview(v_c, p);
  assert jsonb_array_length(r->'errors') = 0 and (r->'listings'->>'listings')::int = 3 and (r->'listings'->>'would_change')::int = 2
     and (r->'listings'->>'cargo_type')::int = 2 and (r->>'rule_rev')::int = v_rev and r->'listings'->'sample_refs' ?| array['ZZ-RE-1', 'ZZ-RE-3'],
    format('the preview says two of three listings change cargo type — the bagged one stays CSS-12 (%s)', r->'listings');
  assert (select regime::text = 'CSS' and rule_rev = v_rev from public.commodities where id = v_c) and public.fn_classification_ref_version() = v_ver
     and (select cargo_type::text = 'Break Bulk' from public.cargo_listings where id = v_l1)
     and not exists (select 1 from public.classification_sync_audit where sync_label like 'rule:%' and kind = 'listing'),
    'a preview writes nothing';
  r := public.fn_commodity_rule_preview(v_c, '{"regime":"IMSBC"}'::jsonb);
  assert jsonb_array_length(r->'errors') = 1, format('a preview reports what is missing instead of failing (%s)', r->'errors');

  -- ── apply: the listings follow, and the result is a fixed point of the listing trigger ─
  begin
    perform public.fn_commodity_rule_apply(v_c, p, 'sugarine is a solid bulk cargo', v_rev + 5, v_admin);
    assert false, 'a stale edit was accepted';
  exception when sqlstate '40001' then null; end;
  r := public.fn_commodity_rule_apply(v_c, p, 'sugarine is a solid bulk cargo', v_rev, v_admin);
  assert r->>'kind' = 'edit' and (r->>'listings_changed')::int = 2 and (r->>'cargo_type_changed')::int = 2 and jsonb_array_length(r->'skipped') = 0
     and (r->>'rule_rev')::int = v_rev + 1,
    format('the apply changes exactly what the preview said (%s)', r);
  assert (select cargo_type::text = 'Dry Bulk' and asb_regime::text = 'IMSBC' and asb_code = 'ZZ SUGAR' and hazard_group = 'C' and packing = 'Bulk'
                 and ref_version = (r->>'ref_version')::int from public.cargo_listings where id = v_l1)
     and (select cargo_type::text = 'Dry Bulk' and asb_regime::text = 'IMSBC' from public.cargo_listings where id = v_l3)
     and (select cargo_type::text = 'Break Bulk' and asb_regime::text = 'CSS' and asb_code = 'CSS-12' and packing = 'Bags' from public.cargo_listings where id = v_l2),
    'the stored (derived) Break Bulk was NOT fed back as evidence: silent and bulk listings are Dry Bulk now, the bagged one stays a CSS unit load';
  assert (select count(*) from public.cargo_listings l
           where l.id in (v_l1, v_l2, v_l3)
             and (public.fn_resolve_cargo_class(l.commodity_id, l.commodity_name, l.packaging_type, l.cargo_type::text)->>'cargo_type') = l.cargo_type::text
             and (public.fn_resolve_cargo_class(l.commodity_id, l.commodity_name, l.packaging_type, l.cargo_type::text)->>'code') = l.asb_code) = 3,
    'what was written is what the listing trigger computes from the row as it now is';
  assert (select count(*) from public.classification_sync_audit a
           where a.sync_label = 'rule:' || (r->>'change_id') and a.kind = 'listing' and a.before->>'cargo_type' = 'Break Bulk' and a.after->>'cargo_type' = 'Dry Bulk') = 2,
    'each re-classified listing has a before and an after image';
  assert (select regime::text = 'IMSBC' and code = 'ZZ SUGAR' and group_or_cat = 'C' from public.market_names where market_name = 'ZZ Sugarine')
     and (select cargo_type::text = 'Dry Bulk' and hazard_class = 'C' and imsbc_category::text = 'Cat_C' from public.commodities where id = v_c),
    'market_names and the legacy columns followed';
  begin
    perform public.fn_commodity_rule_apply(v_c, p, 'again', null, v_admin);
    assert false, 'a change that changes nothing became a version';
  exception when sqlstate '22023' then null; end;

  -- a listing whose source said Break Bulk without saying how it is packed keeps that statement
  insert into public.cargo_listings (ref, commodity_name, cargo_type, qty_min_mt, qty_max_mt) values ('ZZ-RE-5', 'ZZ Sugarine', 'Break Bulk', 500, 500) returning id into v_l5;
  assert (select cargo_type::text = 'Break Bulk' and asb_code = 'CSS-12' and 'VERIFY_PACKING' = any (resolve_flags) from public.cargo_listings where id = v_l5), 'stated Break Bulk on a bulk commodity is kept and flagged';
  r := public.fn_commodity_rule_apply(v_c, '{"ref_note":"group confirmed against the schedule"}'::jsonb, 'note only', null, v_admin);
  assert (r->>'listings_changed')::int = 0 and (select cargo_type::text = 'Break Bulk' and 'VERIFY_PACKING' = any (resolve_flags) from public.cargo_listings where id = v_l5),
    format('a change that alters no outcome touches no listing, and the stated type survives (%s)', r);

  -- ── aliases ───────────────────────────────────────────────────────────────
  insert into public.cargo_listings (ref, commodity_name, cargo_type, packaging_type, qty_min_mt, qty_max_mt) values ('ZZ-RE-4', 'ZZ Sugarine Raw', 'Dry Bulk', 'in bulk', 400, 400) returning id into v_l4;
  insert into public.commodity_review_queue (raw_name, sample_ref, source) values ('ZZ Sugarine Raw', 'ZZ-RE-4', 'email') returning id into v_q;
  assert (select commodity_id is null and 'UNMAPPED' = any (resolve_flags) from public.cargo_listings where id = v_l4), 'a listing under an unknown name';
  r := public.fn_commodity_rule_preview(v_c, '{"display_aliases":["ZZ Sugarine Raw"]}'::jsonb);
  assert (r->>'newly_matching')::int = 1 and r->'aliases_added' ? 'ZZ Sugarine Raw', format('the preview counts the listing the new alias would pick up (%s)', r);
  r := public.fn_commodity_rule_apply(v_c, '{"display_aliases":["ZZ Sugarine Raw", " zz sugarine raw ", "ZZ Sugarine"]}'::jsonb, 'raw sugarine is sugarine', null, v_admin);
  assert r->>'kind' = 'aliases' and (r->>'listings_linked')::int = 1 and (select display_aliases = array['ZZ Sugarine Raw'] from public.commodities where id = v_c),
    format('one alias is kept of the three spellings sent (a repeat and the commodity''s own name are dropped) (%s)', r);
  assert (select commodity_id = v_c and commodity_name = 'ZZ Sugarine' and asb_regime::text = 'IMSBC' and cargo_type::text = 'Dry Bulk' from public.cargo_listings where id = v_l4)
     and (select status = 'mapped' and mapped_commodity_id = v_c from public.commodity_review_queue where id = v_q)
     and (select note = 'alias of ZZ Sugarine' and regime::text = 'IMSBC' from public.market_names where market_name = 'ZZ Sugarine Raw'),
    'the listing is linked and classified, the queued name is closed, market_names knows the alias';
  begin
    perform public.fn_commodity_rule_apply(v_c, '{"display_aliases":["ZZ Sugarine Raw", "Wheat"]}'::jsonb, 'smoke', null, v_admin);
    assert false, 'another commodity''s name was taken as an alias';
  exception when sqlstate '22023' then null; end;
  begin
    perform public.fn_commodity_rule_apply(v_c, '{"display_aliases":["ZZ Sugarine Raw", "wheats"]}'::jsonb, 'smoke', null, v_admin);
    assert false, 'the plural of another commodity''s name was taken as an alias';
  exception when sqlstate '22023' then null; end;

  -- ── rename: the old name stays findable ───────────────────────────────────
  r := public.fn_commodity_rule_apply(v_c, '{"canonical_name":"ZZ Sugarine Fine"}'::jsonb, 'the trade calls it fine', null, v_admin);
  assert r->>'kind' = 'rename' and (select 'ZZ Sugarine' = any (display_aliases) and canonical_name = 'ZZ Sugarine Fine' from public.commodities where id = v_c),
    'renamed, and the old name is an alias';
  assert (select count(*) from public.cargo_listings where commodity_id = v_c and commodity_name = 'ZZ Sugarine Fine') = 5, 'its five listings show the new name';
  assert (public.fn_resolve_cargo_class(null, 'zz sugarine', 'in bulk')->>'commodity_id')::uuid = v_c, 'a message that still uses the old name resolves';
  assert not exists (select 1 from public.fn_commodity_market_rows(array[v_c]) w left join public.market_names m on m.market_name = w.market_name
                      where m.market_name is null or (m.regime, m.code, m.group_or_cat) is distinct from (w.regime, w.code, w.group_or_cat)),
    'market_names equals the catalogue for every name of the commodity';

  -- ── retire and reactivate ─────────────────────────────────────────────────
  r := public.fn_commodity_rule_apply(v_c, '{"is_active":false}'::jsonb, 'not traded any more', null, v_admin);
  assert r->>'kind' = 'retire' and (r->>'listings_changed')::int = 0
     and not exists (select 1 from public.market_names where market_name in ('ZZ Sugarine Fine', 'ZZ Sugarine', 'ZZ Sugarine Raw'))
     and (select count(*) from public.cargo_listings where commodity_id = v_c and asb_regime::text in ('IMSBC', 'CSS')) = 5,
    format('retired: not offered any more, its listings keep their links and their classification (%s)', r);
  assert not (public.fn_resolve_cargo_class(null, 'ZZ Sugarine Raw', 'in bulk')->>'matched')::boolean, 'an alias of a retired commodity no longer resolves';
  r := public.fn_commodity_rule_apply(v_c, '{"is_active":true}'::jsonb, 'traded again', null, v_admin);
  assert r->>'kind' = 'reactivate' and (select count(*) from public.market_names where market_name in ('ZZ Sugarine Fine', 'ZZ Sugarine', 'ZZ Sugarine Raw')) = 3, 'reactivated: its names are back';
  assert (select count(*) from public.classification_changes where commodity_id = v_c) = 7
     and (select rule_rev = 7 from public.commodities where id = v_c),
    'seven changes, seven versions of the rule, one history';

  raise notice 'ALL ASSERTIONS PASSED · Commodities rules editor';
end
$smoke$;
rollback;

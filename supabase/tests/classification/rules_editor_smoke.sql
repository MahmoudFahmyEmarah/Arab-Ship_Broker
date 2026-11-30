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
  v_ch    uuid;  v_ch2 uuid;
  v_b     uuid;  v_c2 uuid;  v_c3 uuid;
  v_lb1   uuid;  v_lb2 uuid;  v_lm1 uuid;
  v_q2    uuid;  v_q3 uuid;
  v_bt    uuid;  v_s1 uuid;  v_s2 uuid;
  v_held  jsonb;
  v_img   jsonb;
  v_batch uuid;
  v_row   jsonb;
  v_p1    uuid;  v_p2 uuid;  v_p3 uuid;
  ru      record;
  v_r     uuid;  v_lr uuid;  v_lx uuid;
  v_real  uuid;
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
  assert jsonb_array_length(r->'errors') = 2 and r->'listings' = 'null'::jsonb, format('a preview reports what is missing — the group, and the code that goes with the new regime — instead of failing (%s)', r->'errors');
  r := public.fn_commodity_rule_preview(v_c, '{"regime":"Ores","dry_css":"n/a"}'::jsonb);
  assert jsonb_array_length(r->'errors') >= 2, format('and a regime outside the closed set, or a yes/no that is neither, is reported the same way (%s)', r->'errors');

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
  assert (r->'listings'->>'would_change')::int = 0 and (r->'listings'->>'cargo_type')::int = 0 and r->'listings' ? 'differs' and r->'listings'->'sample_refs' = '[]'::jsonb,
    format('an alias is not a field a listing is classified by: the preview says it re-classifies none, as the apply does (%s)', r->'listings');
  r := public.fn_commodity_rule_preview(v_c, '{"canonical_name":"ZZ Sugarine Raw"}'::jsonb);
  assert jsonb_array_length(r->'errors') = 0 and (r->>'newly_matching')::int = 1,
    format('a rename is counted too: the listing that carries the new name unmapped would be linked (%s)', r);
  r := public.fn_commodity_rule_preview(v_c, '{"is_active":false,"display_aliases":["ZZ Sugarine Raw"]}'::jsonb);
  assert (r->>'newly_matching')::int = 0, format('a commodity being retired links nothing (%s)', r);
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

  -- ══ STAGE B · revert ════════════════════════════════════════════════════

  -- the regime edit (CSS → IMSBC) is reverted AFTER the commodity was renamed, given an alias and a fifth and
  -- sixth listing, and after someone edited its sort order: none of that is undone
  update public.commodities set sort_order = 7 where id = v_c;
  select id into v_ch from public.classification_changes where commodity_id = v_c and kind = 'edit' and 'regime' = any (fields) order by seq limit 1;
  select rule_rev into v_rev from public.commodities where id = v_c;
  begin
    perform public.fn_commodity_rule_revert(v_ch, 'smoke', v_sub);
    assert false, 'a sub admin reverted a rule';
  exception when sqlstate '42501' then null; end;
  r := public.fn_commodity_rule_revert(v_ch, 'sugarine is a unit load after all', v_admin);
  assert r->>'kind' = 'revert' and (r->>'rule_rev')::int = v_rev + 1, format('a revert is one more version of the rule (%s)', r);
  assert (select regime::text = 'CSS' and official_code = 'CSS-12' and hazard_group = '-' and default_packing = 'Unverified' and cargo_type::text = 'Break Bulk'
                 and canonical_name = 'ZZ Sugarine Fine' and sort_order = 7 and 'ZZ Sugarine Raw' = any (display_aliases) and is_active
            from public.commodities where id = v_c),
    'only the fields that change touched went back: the later rename, the alias and the sort order stand';
  assert (select count(*) from public.cargo_listings where commodity_id = v_c) = 5
     and (select count(*) from public.cargo_listings where commodity_id = v_c and asb_regime::text = 'CSS' and asb_code = 'CSS-12' and cargo_type::text = 'Break Bulk') = 5,
    'NO listing is left classified under the reverted rule — not the two the change wrote, not the two that arrived since';
  assert (select reverted_by_change_id = (r->>'change_id')::uuid from public.classification_changes where id = v_ch)
     and (select kind = 'revert' and reverts_change_id = v_ch and source = 'revert' from public.classification_changes where id = (r->>'change_id')::uuid),
    'the history links the change and its revert';
  assert (select regime::text = 'CSS' and code = 'CSS-12' from public.market_names where market_name = 'ZZ Sugarine Fine'), 'market_names followed the revert';
  begin
    perform public.fn_commodity_rule_revert(v_ch, 'again', v_admin);
    assert false, 'a change was reverted twice';
  exception when sqlstate '55000' then null; end;
  begin
    perform public.fn_commodity_rule_revert((r->>'change_id')::uuid, 'undo the undo', v_admin);
    assert false, 'a revert was reverted';
  exception when sqlstate '55000' then null; end;
  begin
    perform public.fn_commodity_rule_revert((select id from public.classification_changes where commodity_id = v_c and kind = 'create'), 'smoke', v_admin);
    assert false, 'a creation was reverted';
  exception when sqlstate '55000' then null; end;

  -- reverted at once, a change puts its listings back EXACTLY (the before-images), not merely re-derived
  r := public.fn_commodity_rule_apply(v_c, '{"regime":"IMSBC","official_code":"ZZ SUGAR","hazard_group":"C","default_packing":"Bulk"}'::jsonb, 'solid bulk again', null, v_admin);
  v_ch := (r->>'change_id')::uuid;
  assert (r->>'listings_changed')::int >= 3, format('several listings follow the rule (%s)', r);
  select jsonb_object_agg(a.key, a.before - 'ref_version') into v_img from public.classification_sync_audit a where a.sync_label = 'rule:' || v_ch and a.kind = 'listing';
  n := (r->>'listings_changed')::int;
  r := public.fn_commodity_rule_revert(v_ch, 'no — a unit load', v_admin);
  assert (r->>'listings_restored')::int = n and (r->>'listings_left')::int = 0 and (r->>'listings_changed')::int = 0,
    format('every listing the change wrote is restored from its before-image, none needs re-deriving (%s)', r);
  assert not exists (
    select 1 from public.cargo_listings l
     where v_img ? l.id::text
       and (v_img->(l.id::text)) is distinct from (to_jsonb((select q from (select l.commodity_id, l.commodity_name, l.cargo_type, l.is_grain_cargo, l.css_category, l.commodity_category, l.packaging_type,
                                                                              l.packing, l.asb_regime, l.asb_code, l.hazard_group, l.resolve_flags, l.identity_key, l.identity_near) q)))),
    'each of them equals its before-image, field for field';

  -- a later change of the same field blocks the earlier one's revert until it is reverted itself
  r := public.fn_commodity_rule_apply(v_c, '{"default_packing":"Bags"}'::jsonb, 'usually bagged', null, v_admin);      v_ch := (r->>'change_id')::uuid;
  r := public.fn_commodity_rule_apply(v_c, '{"default_packing":"Pallets"}'::jsonb, 'no, palletised', null, v_admin);   v_ch2 := (r->>'change_id')::uuid;
  begin
    perform public.fn_commodity_rule_revert(v_ch, 'smoke', v_admin);
    assert false, 'an earlier change was reverted over a later one of the same field';
  exception when sqlstate '55000' then null; end;
  perform public.fn_commodity_rule_revert(v_ch2, 'undo pallets', v_admin);
  r := public.fn_commodity_rule_revert(v_ch, 'undo bags', v_admin);
  assert (select default_packing = 'Unverified' from public.commodities where id = v_c), 'newest first, then the older one';

  -- ── an alias added and taken back: the listing it linked, the name it closed, the row it released ──
  r := public.fn_commodity_rule_apply(null, '{"canonical_name":"ZZ Barlite","regime":"GRAIN","official_code":"GRAIN","family":"Grains & Oilseeds","default_packing":"Bulk"}'::jsonb, 'smoke', null, v_admin);
  v_b := (r->>'commodity_id')::uuid;
  insert into public.cargo_listings (ref, commodity_name, cargo_type, packaging_type, qty_min_mt, qty_max_mt) values ('ZZ-RB-1', 'ZZ Barlite', 'Dry Bulk', 'in bulk', 5, 5) returning id into v_lb1;
  insert into public.cargo_listings (ref, commodity_name, cargo_type, packaging_type, qty_min_mt, qty_max_mt) values ('ZZ-RB-2', 'ZZ Barlite Feed', 'Break Bulk', 'in bulk', 6, 6) returning id into v_lb2;
  perform public.fn_sync_backfill_identity(jsonb_build_array(
    jsonb_build_object('id', v_lb1, 'identity_key', 'v1|L:ZZRE||C:' || v_b || '|d:zz.test|5|5', 'identity_near', 'L:ZZRE|C:' || v_b || '|d:zz.test', 'broker_entity_id', ''),
    jsonb_build_object('id', v_lb2, 'identity_key', 'v1|L:ZZRE||N:zz barlite feed|d:zz.test|6|6', 'identity_near', 'L:ZZRE|N:zz barlite feed|d:zz.test', 'broker_entity_id', '')));
  insert into public.commodity_review_queue (raw_name, sample_ref, source) values ('ZZ Barlite Feed', 'ZZ-RB-2', 'email') returning id into v_q2;
  r := public.fn_commodity_rule_apply(v_b, '{"display_aliases":["ZZ Barlite Feed"]}'::jsonb, 'feed barlite is barlite', null, v_admin);
  v_ch := (r->>'change_id')::uuid;
  assert (r->>'listings_linked')::int = 1 and r->'queue_closed' ? v_q2::text
     and (select commodity_id = v_b and is_grain_cargo and identity_key = 'v1|L:ZZRE||C:' || v_b || '|d:zz.test|6|6' from public.cargo_listings where id = v_lb2),
    format('the alias links the listing, moves its identity onto the commodity and closes the queued name (%s)', r);
  -- what the application does when it releases a row held under that name (lib/sync/review.ts releaseHeldRows)
  insert into public.sync_batch (source, status, file_name) values ('email', 'draft', 'zz-rules-open') returning id into v_bt;
  v_held := jsonb_build_object('ref', 'ZZ-RB-9', 'commodity_name', 'ZZ Barlite Feed');
  insert into public.sync_staged_row (batch_id, sheet, target_table, key_column, business_key, classification, payload, raw)
  values (v_bt, 'cargo', 'cargo_listings', 'ref', 'ZZ-RB-9', 'new', v_held || jsonb_build_object('commodity_id', v_b),
          jsonb_build_object('_UNMAPPED', false, '_RELEASED_BY', v_ch::text,
                             '_HELD_BEFORE', jsonb_build_object('payload', v_held, 'raw', jsonb_build_object('_UNMAPPED', true), 'flags', '[]'::jsonb, 'diff', null, 'classification', 'invalid')))
  returning id into v_s1;
  r := public.fn_commodity_rule_revert(v_ch, 'not the same thing', v_admin);
  assert (r->>'listings_restored')::int = 1 and (r->>'queue_reopened')::int = 1 and (r->>'rows_held_again')::int = 1, format('the revert takes all three back (%s)', r);
  assert (select commodity_id is null and commodity_name = 'ZZ Barlite Feed' and cargo_type::text = 'Break Bulk' and 'UNMAPPED' = any (resolve_flags)
                 and identity_key = 'v1|L:ZZRE||N:zz barlite feed|d:zz.test|6|6' and identity_near = 'L:ZZRE|N:zz barlite feed|d:zz.test'
            from public.cargo_listings where id = v_lb2)
     and (select status = 'pending' and mapped_commodity_id is null from public.commodity_review_queue where id = v_q2)
     and (select payload = v_held and classification = 'invalid' and raw = '{"_UNMAPPED": true}'::jsonb from public.sync_staged_row where id = v_s1)
     and (select coalesce(display_aliases, '{}') = '{}' from public.commodities where id = v_b)
     and not exists (select 1 from public.market_names where market_name = 'ZZ Barlite Feed'),
    'the listing is unlinked with its own name and identity, the name waits again, the row is held again, the alias is gone everywhere';

  -- ══ STAGE B · merge ═════════════════════════════════════════════════════
  r := public.fn_commodity_rule_apply(null, '{"canonical_name":"ZZ Barlite Malt","regime":"IMSBC","official_code":"ZZ MALT","hazard_group":"C","family":"Grains & Oilseeds","default_packing":"Bulk","display_aliases":["ZZ Malt"]}'::jsonb, 'smoke', null, v_admin);
  v_c2 := (r->>'commodity_id')::uuid;
  r := public.fn_commodity_rule_apply(null, '{"canonical_name":"ZZ Barlite Husk","regime":"IMSBC","official_code":"ZZ HUSK","hazard_group":"B","family":"Grains & Oilseeds","default_packing":"Bulk"}'::jsonb, 'smoke', null, v_admin);
  v_c3 := (r->>'commodity_id')::uuid;
  insert into public.cargo_listings (ref, commodity_name, cargo_type, packaging_type, qty_min_mt, qty_max_mt) values ('ZZ-RM-1', 'ZZ Barlite Malt', 'Dry Bulk', 'in bulk', 5, 5) returning id into v_lm1;
  perform public.fn_sync_backfill_identity(jsonb_build_array(
    jsonb_build_object('id', v_lm1, 'identity_key', 'v1|L:ZZRE||C:' || v_c2 || '|d:zz.test|5|5', 'identity_near', 'L:ZZRE|C:' || v_c2 || '|d:zz.test', 'broker_entity_id', '')));
  insert into public.sync_staged_row (batch_id, sheet, target_table, key_column, business_key, classification, payload, raw)
  values (v_bt, 'cargo', 'cargo_listings', 'ref', 'ZZ-RM-9', 'new',
          jsonb_build_object('ref', 'ZZ-RM-9', 'commodity_id', v_c2, 'identity_key', 'v1|L:ZZRE||C:' || v_c2 || '|d:zz.test|9|9'), '{}'::jsonb) returning id into v_s2;
  insert into public.commodity_review_queue (raw_name, source, status, mapped_commodity_id, resolution) values ('ZZ Malted Barlite', 'email', 'mapped', v_c2, 'alias') returning id into v_q3;

  perform public.fn_commodity_merge(v_c3, v_c2, 'husk is malt, for our purposes', v_admin);
  assert (select merged_into = v_c2 and not is_active from public.commodities where id = v_c3), 'a first merge: husk into malt';
  begin
    perform public.fn_commodity_merge(v_c2, v_c2, 'smoke', v_admin);
    assert false, 'a commodity was merged into itself';
  exception when sqlstate '22023' then null; end;
  begin
    perform public.fn_commodity_merge(v_c2, v_c3, 'smoke', v_admin);
    assert false, 'a commodity was merged into a retired, merged one';
  exception when sqlstate '55000' then null; end;
  begin
    perform public.fn_commodity_merge(v_c2, v_b, 'smoke', v_sub);
    assert false, 'a sub admin merged commodities';
  exception when sqlstate '42501' then null; end;

  r := public.fn_commodity_merge(v_c2, v_b, 'malt barlite is barlite', v_admin);
  v_ch := (r->>'change_id')::uuid;
  assert (r->>'listings_changed')::int = 1 and r->'aliases_moved' ? 'ZZ Malt' and jsonb_array_length(r->'staged') = 1 and jsonb_array_length(r->'twins') = 1
     and (r->'twins'->0->>'count')::int = 2,
    format('one listing moves, the alias moves, the staged row is reported, and the two listings that now share an identity are REPORTED (%s)', r);
  assert (select merged_into = v_b and not is_active from public.commodities where id = v_c2)
     and (select merged_into = v_b from public.commodities where id = v_c3)
     and (select 'ZZ Malt' = any (display_aliases) from public.commodities where id = v_b),
    'the one that goes is retired into the one that stays; the commodity merged into it earlier follows (no chain); its alias moved';
  assert (select commodity_id = v_b and commodity_name = 'ZZ Barlite' and asb_regime::text = 'GRAIN' and is_grain_cargo
                 and identity_key = 'v1|L:ZZRE||C:' || v_b || '|d:zz.test|5|5' from public.cargo_listings where id = v_lm1)
     and (select count(*) from public.cargo_listings where id in (v_lm1, v_lb1)) = 2,
    'its listing is under the commodity that stays, re-classified by that rule; both listings still exist';
  assert (select payload->>'commodity_id' = v_b::text and payload->>'identity_key' = 'v1|L:ZZRE||C:' || v_b || '|d:zz.test|9|9' and raw->'_MERGED'->-1->>'from' = v_c2::text
            from public.sync_staged_row where id = v_s2)
     and (select mapped_commodity_id = v_b from public.commodity_review_queue where id = v_q3), 'the row waiting in Review and the Manual Review entry followed';
  assert (public.fn_resolve_cargo_class(null, 'ZZ Barlite Malt', 'in bulk')->>'commodity_id')::uuid = v_b
     and (public.fn_resolve_cargo_class(null, 'zz malt', 'in bulk')->>'commodity_id')::uuid = v_b
     and (public.fn_resolve_cargo_class(null, 'ZZ Barlite Husk', 'in bulk')->>'commodity_id')::uuid = v_b
     and (select regime::text = 'GRAIN' and note = 'alias of ZZ Barlite' from public.market_names where market_name = 'ZZ Barlite Malt'),
    'every old name resolves to the commodity that stays, in the resolver and in market_names';
  begin
    perform public.fn_commodity_rule_apply(v_c2, '{"ref_note":"x"}'::jsonb, 'smoke', null, v_admin);
    assert false, 'a merged commodity was edited';
  exception when sqlstate '55000' then null; end;
  begin
    perform public.fn_commodity_merge(v_c2, v_b, 'again', v_admin);
    assert false, 'a merged commodity was merged again';
  exception when sqlstate '55000' then null; end;

  -- unmerge (History → Revert on the merge)
  r := public.fn_commodity_rule_revert(v_ch, 'they are traded apart', v_admin);
  assert r->>'kind' = 'revert' and (r->>'listings_restored')::int = 1 and (r->>'listings_left')::int = 0 and jsonb_array_length(r->'staged') = 1, format('the merge is undone (%s)', r);
  assert (select merged_into is null and is_active and 'ZZ Malt' = any (display_aliases) from public.commodities where id = v_c2)
     and (select merged_into = v_c2 and not is_active from public.commodities where id = v_c3)
     and (select not ('ZZ Malt' = any (coalesce(display_aliases, '{}'))) from public.commodities where id = v_b),
    'malt is its own commodity again with its alias, and husk is merged into malt as it was';
  assert (select commodity_id = v_c2 and commodity_name = 'ZZ Barlite Malt' and asb_regime::text = 'IMSBC' and not coalesce(is_grain_cargo, false)
                 and identity_key = 'v1|L:ZZRE||C:' || v_c2 || '|d:zz.test|5|5' from public.cargo_listings where id = v_lm1)
     and (select commodity_id = v_b from public.cargo_listings where id = v_lb1)
     and (select payload->>'commodity_id' = v_c2::text and payload->>'identity_key' = 'v1|L:ZZRE||C:' || v_c2 || '|d:zz.test|9|9' and jsonb_array_length(raw->'_MERGED') = 0 from public.sync_staged_row where id = v_s2)
     and (select mapped_commodity_id = v_c2 from public.commodity_review_queue where id = v_q3),
    'its listing, the staged row and the Manual Review entry are back with it; the other commodity''s own listing never moved';
  assert (public.fn_resolve_cargo_class(null, 'zz malt', 'in bulk')->>'commodity_id')::uuid = v_c2
     and (select regime::text = 'IMSBC' and code = 'ZZ MALT' from public.market_names where market_name = 'ZZ Barlite Malt')
     and (select note = 'alias of ZZ Barlite Malt' from public.market_names where market_name = 'ZZ Barlite Husk'),
    'the names resolve as before the merge';
  assert not exists (
    select 1 from public.commodities c
     cross join lateral public.fn_commodity_market_rows(array[c.id]) w
      left join public.market_names m on m.market_name = w.market_name
     where c.canonical_name like 'ZZ %' and (m.market_name is null or (m.regime, m.code, m.group_or_cat) is distinct from (w.regime, w.code, w.group_or_cat))),
    'after all of it, market_names equals the catalogue for every commodity the suite touched';
  assert (select count(*) from pg_trigger where tgrelid = 'public.cargo_listings'::regclass and not tgisinternal and tgenabled = 'D') = 0, 'no listing trigger was left off';

  -- ══ STAGE B · the guard ═════════════════════════════════════════════════
  -- The suite itself runs as a direct database session, which is not guarded. The application always arrives
  -- with a role set; that is reproduced here with SET LOCAL ROLE, exactly as the API does.
  select to_jsonb(c) into v_row from public.commodities c where c.id = v_b;
  set local role service_role;
  begin
    update public.commodities set regime = 'CSS' where id = v_b;
    assert false, 'the application changed a regime outside the versioned functions';
  exception when sqlstate '42501' then null; end;
  begin
    update public.commodities set display_aliases = array['ZZ Sneaked In'] where id = v_b;
    assert false, 'the application changed the aliases outside the versioned functions';
  exception when sqlstate '42501' then null; end;
  begin
    update public.commodities set is_active = false where id = v_b;
    assert false, 'the application retired a commodity outside the versioned functions';
  exception when sqlstate '42501' then null; end;
  begin
    update public.commodities set cargo_type = 'Break Bulk', is_grain = false where id = v_b;
    assert false, 'the application changed derived legacy columns outside the versioned functions';
  exception when sqlstate '42501' then null; end;
  begin
    insert into public.commodities (canonical_name, cargo_type, imsbc_category) values ('ZZ Sneaked In', 'Dry Bulk', 'Non_DG');
    assert false, 'the application inserted a commodity outside the versioned functions';
  exception when sqlstate '42501' then null; end;
  begin
    delete from public.commodities where id = v_b;
    assert false, 'the application deleted a commodity';
  exception when sqlstate '42501' then null; end;
  begin
    insert into public.market_names (market_name, regime) values ('ZZ Sneaked In', 'CSS');
    assert false, 'the application wrote market_names directly';
  exception when sqlstate '42501' then null; end;
  begin
    update public.market_names set regime = 'CSS' where market_name = 'ZZ Barlite';
    assert false, 'the application changed market_names directly';
  exception when sqlstate '42501' then null; end;
  -- the SECURITY DEFINER writers of the Database view are guarded too: the role is the caller's, whoever owns them
  begin
    perform public.edit_live_record('commodities', 'ZZ Barlite', '{"is_active": false}'::jsonb, null);
    assert false, 'the Database view retired a commodity';
  exception when sqlstate '42501' then null; end;
  -- what is not a rule stays free, and the versioned functions work for the application
  update public.commodities set sort_order = 3, notes = 'free to edit', default_sf_m3t = 1.25 where id = v_b;
  r := public.fn_commodity_rule_apply(v_b, '{"ref_note":"through the API role"}'::jsonb, 'a versioned change by the application', null, v_admin);
  reset role;
  assert (to_jsonb((select c from public.commodities c where c.id = v_b)) - array['sort_order', 'notes', 'default_sf_m3t', 'updated_at', 'ref_note', 'rule_rev'])
       = (v_row - array['sort_order', 'notes', 'default_sf_m3t', 'updated_at', 'ref_note', 'rule_rev'])
     and (select sort_order = 3 and notes = 'free to edit' and ref_note = 'through the API role' from public.commodities where id = v_b)
     and not exists (select 1 from public.commodities where canonical_name = 'ZZ Sneaked In')
     and not exists (select 1 from public.market_names where market_name = 'ZZ Sneaked In'),
    'nine direct writes of a rule were refused and changed nothing; sort order and notes were free; the versioned change went through';

  -- ── Manual Review's mapping is a versioned writer, and part of the history ──
  insert into public.commodity_review_queue (raw_name, source) values ('ZZ Barlite Pearl', 'email') returning id into v_q3;
  select rule_rev into v_rev from public.commodities where id = v_b;
  set local role service_role;
  r := public.fn_commodity_review_resolve(v_q3, 'alias', v_b, null, 'zz barlite pearl', v_admin);
  reset role;
  assert (r->>'alias_added')::boolean and (select 'ZZ Barlite Pearl' = any (display_aliases) and rule_rev = v_rev + 1 from public.commodities where id = v_b)
     and (select count(*) from public.classification_changes where commodity_id = v_b and kind = 'review' and source = 'manual-review' and detail->>'queue_id' = v_q3::text) = 1,
    'a mapping made in Manual Review passes the guard, moves the rule revision and appears in the history';
  begin
    perform public.fn_commodity_rule_apply(v_b, '{"display_aliases":[]}'::jsonb, 'smoke', null, v_admin);
    assert false, 'the editor took back an alias that Manual Review mapped';
  exception when sqlstate '55000' then null; end;
  begin
    perform public.fn_commodity_rule_revert((select id from public.classification_changes where commodity_id = v_b and kind = 'review'), 'smoke', v_admin);
    assert false, 'a Manual Review mapping was reverted from the editor';
  exception when sqlstate '55000' then null; end;
  set local role service_role;
  r := public.fn_commodity_review_undo(v_q3, v_admin);
  reset role;
  assert not exists (select 1 from public.classification_changes where commodity_id = v_b and kind = 'review')
     and (select not ('ZZ Barlite Pearl' = any (coalesce(display_aliases, '{}'))) from public.commodities where id = v_b),
    'its undo, in Manual Review, takes the alias and its history row back';
  -- a commodity Manual Review created cannot be un-created once the editor has changed it
  insert into public.commodity_review_queue (raw_name, source) values ('ZZ Review Made', 'email') returning id into v_q3;
  r := public.fn_commodity_review_resolve(v_q3, 'new', null, '{"name":"ZZ Review Made","family":"General & Bagged Cargo","regime":"CSS","code":"CSS-12","default_packing":"Unverified"}'::jsonb, 'zz review made', v_admin);
  perform public.fn_commodity_rule_apply((r->>'commodity_id')::uuid, '{"default_packing":"Bags"}'::jsonb, 'the editor changes it', null, v_admin);
  begin
    perform public.fn_commodity_review_undo(v_q3, v_admin);
    assert false, 'a commodity with editor history was deleted by a Manual Review undo';
  exception when sqlstate '55000' then null; end;
  assert exists (select 1 from public.commodities where canonical_name = 'ZZ Review Made'), 'it is still there';

  -- ── a batch undo skips the catalogue rows an old workbook batch wrote ─────
  insert into public.sync_batch (source, status, file_name) values ('upload', 'committed', 'zz-old-workbook') returning id into v_batch;
  insert into public.sync_commit_audit (batch_id, table_name, key_column, business_key, op, before, after)
  values (v_batch, 'commodities', 'canonical_name', 'ZZ Barlite', 'update',
          to_jsonb((select c from public.commodities c where c.id = v_b)) || '{"category_label":"B","cargo_type":"Break Bulk"}'::jsonb,
          to_jsonb((select c from public.commodities c where c.id = v_b)));
  select to_jsonb(c) into v_row from public.commodities c where c.id = v_b;
  set local role service_role;
  r := public.undo_sync_batch(v_batch, false, 'smoke');
  reset role;
  assert (r->>'ok')::boolean and (r->>'catalogue_skipped')::int = 1 and (r->>'reverted')::int = 0, format('the undo runs and says it skipped the catalogue row (%s)', r);
  assert to_jsonb((select c from public.commodities c where c.id = v_b)) = v_row
     and (select undone_at is not null and undo_conflict ? 'skipped' from public.sync_commit_audit where batch_id = v_batch)
     and (select status = 'undone' from public.sync_batch where id = v_batch),
    'the commodity is untouched, the audit row is closed with the reason, the batch is undone';

  -- ══ STAGE B · proposed changes ══════════════════════════════════════════
  -- the workbook's classification sheet states four things: one the platform already says, one that differs,
  -- one about a name the catalogue does not know, and one that says nothing
  p := '[{"name":"Wheat","statement":{"regime":"GRAIN","official_code":"GRAIN"}},
         {"name":"ZZ Barlite","statement":{"regime":"IMSBC","official_code":"ZZ BARLITE","hazard_group":"B"}},
         {"name":"ZZ Brand New","statement":{"regime":"CSS","official_code":"CSS-12","hazard_group":""}},
         {"name":"  ","statement":{"regime":"CSS"}}]'::jsonb;
  r := public.fn_classification_proposal_queue(p, 'workbook', null, v_admin);
  assert (r->>'queued')::int = 2 and (r->>'same_as_platform')::int = 1 and (r->>'invalid')::int = 1 and (r->>'already_waiting')::int = 0,
    format('what the platform already says is not a proposal; what differs and what is new are queued (%s)', r);
  select id into v_p1 from public.classification_proposals where source = 'workbook' and name = 'ZZ Barlite';
  select id into v_p2 from public.classification_proposals where source = 'workbook' and name = 'ZZ Brand New';
  assert (select commodity_id = v_b and status = 'pending' and base_rule_rev = (select rule_rev from public.commodities where id = v_b) from public.classification_proposals where id = v_p1)
     and (select commodity_id is null and statement = '{"regime":"CSS","official_code":"CSS-12"}'::jsonb from public.classification_proposals where id = v_p2)
     and (select regime::text = 'GRAIN' from public.commodities where id = v_b),
    'a proposal knows its commodity (or that there is none), keeps only what the source states, and changes nothing';

  -- the same workbook again: nothing new
  r := public.fn_classification_proposal_queue(p, 'workbook', null, v_admin);
  assert (r->>'queued')::int = 0 and (r->>'already_waiting')::int = 2 and (select seen_count = 2 from public.classification_proposals where id = v_p1)
     and (select count(*) from public.classification_proposals where source = 'workbook') = 2,
    format('uploading the same workbook again queues nothing (%s)', r);

  -- reject: remembered
  begin
    perform public.fn_classification_proposal_decide(v_p1, 'reject', null, 'smoke', null, v_sub);
    assert false, 'a sub admin decided a proposal';
  exception when sqlstate '42501' then null; end;
  r := public.fn_classification_proposal_decide(v_p1, 'reject', null, 'barlite is a grain', null, v_admin);
  assert r->>'status' = 'rejected' and (select regime::text = 'GRAIN' from public.commodities where id = v_b), 'rejected, and the rule is untouched';
  r := public.fn_classification_proposal_queue(p, 'workbook', null, v_admin);
  assert (r->>'queued')::int = 0 and (r->>'already_decided')::int = 1 and (r->>'already_waiting')::int = 1
     and (select status = 'rejected' from public.classification_proposals where id = v_p1),
    format('a rejected statement does not come back with the next upload (%s)', r);
  begin
    perform public.fn_classification_proposal_decide(v_p1, 'approve', null, 'smoke', null, v_admin);
    assert false, 'a decided proposal was decided again';
  exception when sqlstate '55000' then null; end;

  -- a newer statement about the same name replaces the one still waiting
  r := public.fn_classification_proposal_queue('[{"name":"zz brand new","statement":{"regime":"CSS","official_code":"CSS-10"}}]'::jsonb, 'workbook', null, v_admin);
  assert (r->>'queued')::int = 1 and (r->>'superseded')::int = 1
     and (select count(*) from public.classification_proposals where source = 'workbook' and name_key = 'zz brand new' and status = 'pending') = 1
     and (select status = 'superseded' from public.classification_proposals where id = v_p2),
    format('one open proposal per source and name (%s)', r);
  select id into v_p2 from public.classification_proposals where source = 'workbook' and name_key = 'zz brand new' and status = 'pending';

  -- approving a NEW name needs what the sheet cannot state
  begin
    perform public.fn_classification_proposal_decide(v_p2, 'approve', null, 'smoke', null, v_admin);
    assert false, 'a new commodity was created without a family';
  exception when sqlstate '22023' then null; end;
  r := public.fn_classification_proposal_decide(v_p2, 'approve', '{"family":"General & Bagged Cargo","default_packing":"Big Bags","canonical_name":"ZZ Brand New"}'::jsonb, null, null, v_admin);
  assert r->>'status' = 'applied' and (r->>'changed')::boolean and r->>'kind' = 'create'
     and (select regime::text = 'CSS' and official_code = 'CSS-10' and family = 'General & Bagged Cargo' and default_packing = 'Big Bags' from public.commodities where canonical_name = 'ZZ Brand New')
     and (select status = 'applied' and change_id = (r->>'change_id')::uuid and commodity_id = (r->>'commodity_id')::uuid from public.classification_proposals where id = v_p2)
     and (select source = 'proposal' from public.classification_changes where id = (r->>'change_id')::uuid),
    format('approved with the reviewer''s family and packing: an ordinary versioned change, marked as coming from a proposal (%s)', r);

  -- a proposal from the Database view; the rule moved since the reviewer looked → look again
  r := public.fn_classification_proposal_queue('[{"name":"ZZ Barlite","statement":{"default_packing":"Bags"}}]'::jsonb, 'database-view', null, v_admin);
  select id into v_p3 from public.classification_proposals where source = 'database-view' and name = 'ZZ Barlite' and status = 'pending';
  assert (r->>'queued')::int = 1 and v_p3 is not null, 'the Database view proposes instead of writing';
  select rule_rev into v_rev from public.commodities where id = v_b;
  begin
    perform public.fn_classification_proposal_decide(v_p3, 'approve', null, 'smoke', v_rev - 1, v_admin);
    assert false, 'a proposal was approved against a rule that had moved';
  exception when sqlstate '40001' then null; end;
  r := public.fn_classification_proposal_decide(v_p3, 'approve', null, 'bagged by default', v_rev, v_admin);
  assert (r->>'changed')::boolean and (select default_packing = 'Bags' from public.commodities where id = v_b), 'approved against the revision the reviewer saw';
  -- applied, then reverted: remembered as reverted, and not queued again
  perform public.fn_commodity_rule_revert((r->>'change_id')::uuid, 'not bagged after all', v_admin);
  assert (select status = 'reverted' from public.classification_proposals where id = v_p3) and (select default_packing = 'Bulk' from public.commodities where id = v_b),
    'reverting the change marks the proposal reverted';
  r := public.fn_classification_proposal_queue('[{"name":"ZZ Barlite","statement":{"default_packing":"Bags"}}]'::jsonb, 'database-view', null, v_admin);
  assert (r->>'queued')::int = 0 and (r->>'already_decided')::int = 1, format('and the same statement is not proposed again (%s)', r);
  -- the platform came to say it by another road: approving applies nothing
  perform public.fn_classification_proposal_queue('[{"name":"ZZ Barlite","statement":{"ref_note":"checked against the Grain Code"}}]'::jsonb, 'database-view', null, v_admin);
  select id into v_p3 from public.classification_proposals where source = 'database-view' and name = 'ZZ Barlite' and status = 'pending';
  perform public.fn_commodity_rule_apply(v_b, '{"ref_note":"checked against the Grain Code"}'::jsonb, 'done by hand', null, v_admin);
  select count(*) into n from public.classification_changes where commodity_id = v_b;
  r := public.fn_classification_proposal_decide(v_p3, 'approve', null, null, null, v_admin);
  assert r->>'status' = 'applied' and not (r->>'changed')::boolean and (select count(*) from public.classification_changes where commodity_id = v_b) = n,
    format('nothing left to apply: closed without a version (%s)', r);

  -- ══ STAGE B · what the non-author review asked to see proven (26 Nov 2026) ══

  -- commodities the vault itself carries, as they are: no aliases stored (NULL), a near-twin beside them
  select id into v_real from public.commodities where canonical_name = 'Linseed' and is_active;
  assert v_real is not null and exists (select 1 from public.commodities where canonical_name = 'Linseeds' and is_active), 'the catalogue carries Linseed and Linseeds side by side';
  r := public.fn_commodity_rule_apply(v_real, '{"ref_note":"checked"}'::jsonb, 'smoke', null, v_admin);
  assert r->'fields' = '["ref_note"]'::jsonb, format('a commodity with a near-twin can be edited, and only what changed is recorded (%s)', r->'fields');
  r := public.fn_commodity_rule_revert((r->>'change_id')::uuid, 'smoke', v_admin);
  assert (select ref_note is null from public.commodities where id = v_real), 'and reverted';
  begin
    perform public.fn_commodity_rule_apply(v_real, '{"display_aliases":["Linseeds"]}'::jsonb, 'smoke', null, v_admin);
    assert false, 'the name of its near-twin was taken as an alias';
  exception when sqlstate '22023' then null; end;
  select id into v_real from public.commodities where is_active and merged_into is null and display_aliases is null and canonical_name not like 'ZZ %' order by canonical_name limit 1;
  assert v_real is not null, 'the catalogue has commodities that never had an alias (NULL)';
  r := public.fn_commodity_rule_apply(v_real, '{"display_aliases":["ZZ Probe Alias"]}'::jsonb, 'smoke', null, v_admin);
  assert r->'fields' = '["display_aliases"]'::jsonb and r->>'kind' = 'aliases', format('its first alias is an alias change and nothing else (%s)', r);
  r := public.fn_commodity_rule_revert((r->>'change_id')::uuid, 'smoke', v_admin);
  assert (select coalesce(display_aliases, '{}') = '{}' from public.commodities where id = v_real)
     and not exists (select 1 from public.market_names where market_name = 'ZZ Probe Alias'), 'the first change of a commodity without aliases can be reverted';
  begin
    perform public.fn_commodity_rule_apply(v_real, '{}'::jsonb, 'smoke', null, v_admin);
    assert false, 'an empty patch became a version';
  exception when sqlstate '22023' then null; end;

  -- a packed default: what the re-classification writes is what the listing trigger computes — and it comes back
  r := public.fn_commodity_rule_apply(null, '{"canonical_name":"ZZ Ricelike","regime":"GRAIN","official_code":"GRAIN","family":"Grains & Oilseeds","default_packing":"Bulk"}'::jsonb, 'smoke', null, v_admin);
  v_r := (r->>'commodity_id')::uuid;
  insert into public.cargo_listings (ref, commodity_name, cargo_type, qty_min_mt, qty_max_mt) values ('ZZ-RR-1', 'ZZ Ricelike', 'Dry Bulk', 9, 9) returning id into v_lr;
  r := public.fn_commodity_rule_apply(v_r, '{"default_packing":"Bags"}'::jsonb, 'always bagged', null, v_admin);
  assert (select packing = 'Bags' and asb_code = 'CSS-12' and cargo_type::text = 'Break Bulk' and not ('VERIFY_PACKING' = any (resolve_flags)) from public.cargo_listings where id = v_lr),
    'with a packed default the listing is a CSS unit load, and is NOT marked "the source stated Break Bulk"';
  assert (select (q.o->>'packing') = l.packing and (q.o->>'code') = l.asb_code and (q.o->>'cargo_type') = l.cargo_type::text
                 and coalesce(array(select jsonb_array_elements_text(q.o->'flags')), '{}') = l.resolve_flags
            from public.cargo_listings l
            cross join lateral (select public.fn_resolve_cargo_class(l.commodity_id, l.commodity_name, l.packaging_type, l.cargo_type::text) as o) q
           where l.id = v_lr),
    'the write is a fixed point of the listing trigger (packing, code, type and flags)';
  update public.cargo_listings set packaging_type = packaging_type, cargo_type = cargo_type, notes = 'touched' where id = v_lr;
  r := public.fn_commodity_rule_apply(v_r, '{"default_packing":"Bulk"}'::jsonb, 'bulk after all', null, v_admin);
  assert (select packing = 'Bulk' and asb_regime::text = 'GRAIN' and cargo_type::text = 'Dry Bulk' from public.cargo_listings where id = v_lr),
    'and when the default returns to Bulk the listing follows — it is not stuck as a packed cargo';
  begin
    perform public.fn_commodity_rule_apply(v_r, '{"regime":"CSS"}'::jsonb, 'smoke', null, v_admin);
    assert false, 'a regime was changed and the old code kept';
  exception when sqlstate '22023' then null; end;
  begin
    perform public.fn_commodity_rule_apply(v_r, '{"regime":"CSS","official_code":"GRAIN"}'::jsonb, 'smoke', null, v_admin);
    assert false, 'a CSS commodity was given a code that is not a CSS category';
  exception when sqlstate '22023' then null; end;

  -- a rename that is reverted leaves no market name behind
  r := public.fn_commodity_rule_apply(v_r, '{"canonical_name":"ZZ Ricelike Parboiled"}'::jsonb, 'smoke', null, v_admin);
  perform public.fn_commodity_rule_revert((r->>'change_id')::uuid, 'smoke', v_admin);
  assert (select canonical_name = 'ZZ Ricelike' and coalesce(display_aliases, '{}') = '{}' from public.commodities where id = v_r)
     and not exists (select 1 from public.market_names where market_name = 'ZZ Ricelike Parboiled')
     and (select commodity_name = 'ZZ Ricelike' from public.cargo_listings where id = v_lr),
    'the name, the alias list, the listing and market_names are as before the rename';
  -- a rename picks up the listings that were waiting under the new name
  insert into public.cargo_listings (ref, commodity_name, cargo_type, packaging_type, qty_min_mt, qty_max_mt) values ('ZZ-RR-2', 'ZZ Ricelike Long', 'Dry Bulk', 'in bulk', 8, 8) returning id into v_lx;
  r := public.fn_commodity_rule_apply(v_r, '{"canonical_name":"ZZ Ricelike Long"}'::jsonb, 'smoke', null, v_admin);
  assert (r->>'listings_linked')::int = 1 and (select commodity_id = v_r from public.cargo_listings where id = v_lx), format('a rename links the listings that carried the new name (%s)', r);
  perform public.fn_commodity_rule_revert((r->>'change_id')::uuid, 'smoke', v_admin);
  assert (select commodity_id is null and commodity_name = 'ZZ Ricelike Long' from public.cargo_listings where id = v_lx), 'and its revert lets them go again';

  -- an alias taken back AFTER the commodity was edited: the listing it linked still goes back
  r := public.fn_commodity_rule_apply(v_r, '{"display_aliases":["ZZ Ricelike Long"]}'::jsonb, 'smoke', null, v_admin);
  v_ch := (r->>'change_id')::uuid;
  assert (select commodity_id = v_r and commodity_category = 'Grains & Oilseeds' from public.cargo_listings where id = v_lx), 'linked by the alias';
  perform public.fn_commodity_rule_apply(v_r, '{"family":"General & Bagged Cargo"}'::jsonb, 'a later edit that re-classifies', null, v_admin);
  assert (select commodity_category = 'General & Bagged Cargo' from public.cargo_listings where id = v_lx), 'the later edit changed the linked listing';
  r := public.fn_commodity_rule_revert(v_ch, 'not the same thing', v_admin);
  assert (r->>'listings_restored')::int = 1 and (select commodity_id is null and commodity_name = 'ZZ Ricelike Long' and 'UNMAPPED' = any (resolve_flags) from public.cargo_listings where id = v_lx)
     and (select family = 'General & Bagged Cargo' from public.commodities where id = v_r),
    format('the listing is unlinked although its classification had changed since; the later edit stands (%s)', r);
  -- an alias taken off in the ordinary way puts its queued name back in Manual Review
  insert into public.commodity_review_queue (raw_name, source) values ('ZZ Ricelike Long', 'email') returning id into v_q3;
  perform public.fn_commodity_rule_apply(v_r, '{"display_aliases":["ZZ Ricelike Long"]}'::jsonb, 'smoke', null, v_admin);
  assert (select status = 'mapped' and resolution is null from public.commodity_review_queue where id = v_q3), 'the editor closed the queued name';
  perform public.fn_commodity_rule_apply(v_r, '{"display_aliases":[]}'::jsonb, 'smoke', null, v_admin);
  assert (select status = 'pending' and mapped_commodity_id is null from public.commodity_review_queue where id = v_q3), 'taking the alias off (not a revert) makes the name wait again';

  -- an unmerge AFTER the commodity that stayed was edited: the listing still returns
  r := public.fn_commodity_merge(v_c2, v_b, 'again', v_admin);
  v_ch := (r->>'change_id')::uuid;
  perform public.fn_commodity_rule_apply(v_b, '{"family":"General & Bagged Cargo"}'::jsonb, 'an edit of the one that stayed', null, v_admin);
  assert (select commodity_id = v_b and commodity_category = 'General & Bagged Cargo' from public.cargo_listings where id = v_lm1), 'the moved listing was re-classified by the later edit';
  r := public.fn_commodity_rule_revert(v_ch, 'apart again', v_admin);
  assert (r->>'listings_restored')::int = 1 and (r->>'listings_rederived')::int = 1 and (r->>'listings_left')::int = 0, format('it returns, classified by its own commodity''s rule (%s)', r);
  assert (select commodity_id = v_c2 and commodity_name = 'ZZ Barlite Malt' and asb_regime::text = 'IMSBC' and commodity_category = 'Grains & Oilseeds'
                 and identity_key = 'v1|L:ZZRE||C:' || v_c2 || '|d:zz.test|5|5' from public.cargo_listings where id = v_lm1)
     and (select count(*) from public.cargo_listings where commodity_id = v_b and id = v_lm1) = 0,
    'no listing is stranded on the commodity that stayed';
  -- two merges in a row keep both markers on a staged row, and come apart in the right order
  perform public.fn_commodity_merge(v_c2, v_b, 'first', v_admin);
  r := public.fn_commodity_merge(v_b, v_r, 'second', v_admin);
  assert (select jsonb_array_length(raw->'_MERGED') = 2 and payload->>'commodity_id' = v_r::text from public.sync_staged_row where id = v_s2), 'the staged row remembers both merges';
  begin
    perform public.fn_commodity_rule_revert((select id from public.classification_changes where kind = 'merge' and other_commodity_id = v_c2 and reverted_by_change_id is null), 'smoke', v_admin);
    assert false, 'the older merge was undone before the newer one';
  exception when sqlstate '55000' then null; end;
  perform public.fn_commodity_rule_revert((r->>'change_id')::uuid, 'undo the second', v_admin);
  perform public.fn_commodity_rule_revert((select id from public.classification_changes where kind = 'merge' and other_commodity_id = v_c2 and reverted_by_change_id is null), 'undo the first', v_admin);
  assert (select jsonb_array_length(raw->'_MERGED') = 0 and payload->>'commodity_id' = v_c2::text from public.sync_staged_row where id = v_s2)
     and (select merged_into is null and is_active from public.commodities where id = v_c2) and (select merged_into is null and is_active from public.commodities where id = v_b),
    'undone newest first, the staged row is back with the commodity it started on';

  -- proposals: a statement the source returns to is the open one again; a broken statement is shown, not dropped
  perform public.fn_classification_proposal_queue('[{"name":"ZZ Ricelike","statement":{"default_packing":"Bags"}}]'::jsonb, 'workbook', null, v_admin);
  perform public.fn_classification_proposal_queue('[{"name":"ZZ Ricelike","statement":{"default_packing":"Pallets"}}]'::jsonb, 'workbook', null, v_admin);
  r := public.fn_classification_proposal_queue('[{"name":"ZZ Ricelike","statement":{"default_packing":"Bags"}}]'::jsonb, 'workbook', null, v_admin);
  assert (r->>'queued')::int = 1
     and (select count(*) from public.classification_proposals where source = 'workbook' and name_key = 'zz ricelike' and status = 'pending' and statement->>'default_packing' = 'Bags') = 1
     and (select count(*) from public.classification_proposals where source = 'workbook' and name_key = 'zz ricelike' and status = 'pending') = 1,
    format('the earlier statement is the open one again, and only it (%s)', r);
  r := public.fn_classification_proposal_queue('[{"name":"ZZ Ricelike","statement":{"dry_css":"n/a"}},{"name":"ZZ Ricelike","statement":{"regime":"Ores"}}]'::jsonb, 'database-view', null, v_admin);
  assert (r->>'queued')::int = 2 - 1 + (r->>'superseded')::int, format('a statement the rules cannot read is queued for a person to reject, it does not break the upload (%s)', r);

  -- ══ STAGE B · Data Quality rules follow the catalogue ════════════════════
  assert (select count(*) from public.dq_rules q, jsonb_array_elements(q.checks) ck where q.deleted_at is null and ck->>'table' in ('commodities', 'market_names') and ck ? 'fix_sql') = 0,
    'no rule offers a one-click fix that would write a rule field';
  assert (select count(*) from public.classification_sync_audit where sync_label = 'dq-rules-20261126' and kind = 'dq_rule') >= 6
     and (select count(*) from public.dq_rule_versions where changed_by_name = 'Migration 20261126100000')
       = (select count(*) from public.classification_sync_audit where sync_label = 'dq-rules-20261126' and kind = 'dq_rule'),
    'each rule that changed has its row from before, and a version of its own';
  -- the three rules judge the synced catalogue as correct: dry-bulk CSS commodities, the pellet in Group C
  for ru in
    select q.code, ck->>'violation_sql' as vsql from public.dq_rules q, jsonb_array_elements(q.checks) ck
     where q.code in ('DQ-D02', 'DQ-X06') and ck->>'table' = 'commodities'
  loop
    execute format('select string_agg(r.canonical_name, '', '' order by r.canonical_name) from public.commodities r where r.is_active and r.canonical_name not like ''ZZ %%'' and (%s)', ru.vsql) into v_bad;
    assert v_bad is null, format('%s still refuses a commodity the catalogue carries correctly: %s', ru.code, v_bad);
  end loop;
  assert exists (select 1 from public.commodities where is_active and dry_css and regime::text = 'CSS' and cargo_type::text = 'Dry Bulk'), 'the catalogue does carry dry-bulk CSS commodities (the case the rule refused)';
  -- and they still catch what they are for
  select ck->>'violation_sql' into v_bad from public.dq_rules q, jsonb_array_elements(q.checks) ck where q.code = 'DQ-D02' and ck->>'table' = 'commodities';
  execute format('select count(*) from (select ''CSS''::public.cargo_regime_enum as regime, ''Dry Bulk''::public.cargo_type_enum as cargo_type, false as dry_css) r where %s', v_bad) into n;
  assert n = 1, 'DQ-D02 still refuses CSS + Dry Bulk for a commodity that is not traded as dry bulk';
  select ck->>'violation_sql' into v_bad from public.dq_rules q, jsonb_array_elements(q.checks) ck where q.code = 'DQ-X06' and ck->>'table' = 'commodities';
  execute format('select count(*) from (select ''ZZ Soya Meal''::text as canonical_name, true as is_grain, null::text as hazard_class, ''Dry Bulk''::public.cargo_type_enum as cargo_type, false as dry_css) r where %s', v_bad) into n;
  assert n = 1, 'DQ-X06 still refuses a meal filed as GRAIN';
  assert (select count(*) from public.dq_rules q, jsonb_array_elements(q.checks) ck where q.code = 'DQ-X04' and ck->>'violation_sql' like '%MULTI-PARCEL%') = 2,
    'DQ-X04 looks for combined cargoes where they are now';

  raise notice 'ALL ASSERTIONS PASSED · Commodities rules editor';
end
$smoke$;
rollback;

-- Classification contract · resolver smoke (24 Nov 2026). Runs after migrations 20261124110000–130000 and rolls
-- everything back. Each assertion is a rule of the contract; the names are the ones the reference sync loaded.
--   psql … -f supabase/tests/classification/resolver_contract_smoke.sql
begin;
do $smoke$
declare
  r   jsonb;
  v   uuid;
  l   public.cargo_listings%rowtype;
  n   integer;
begin
  -- ── the reference is loaded and closed ────────────────────────────────────
  assert (select count(*) from public.classification_families) = 11, 'there are 11 families';
  assert (select count(*) from public.packing_forms) = 8, 'there are 8 packing forms';
  assert public.fn_classification_ref_version() >= 1, 'a reference version exists';
  select count(*) into n from public.commodities where is_active and merged_into is null and regime is not null and family is not null;
  assert n >= 140, format('the synced names carry regime and family (%s)', n);
  assert not exists (select 1 from public.commodities where hazard_group is not null and hazard_group not in ('A', 'B', 'C', 'A and B', '-')),
    'hazard_group holds one closed value — no "C (default)", no "verify (some B)"';
  assert not exists (select 1 from public.commodities where official_code like 'DEFAULT%'), 'no instruction is stored in a code column';
  assert not exists (select 1 from public.market_names where group_or_cat ~ '\(' or code like 'DEFAULT%'), 'market_names is clean too';
  assert not exists (select 1 from public.commodities where regime::text <> 'IMSBC' and hazard_group is not null and hazard_group <> '-'),
    'a hazard group exists only under IMSBC';
  assert (select count(*) from public.commodities where dry_css) = 3, 'three dry-bulk CSS commodities';

  -- ── T2 · packing from the evidence ────────────────────────────────────────
  assert public.fn_packing_from_evidence('in bulk') = 'Bulk', 'in bulk';
  assert public.fn_packing_from_evidence('blk') = 'Bulk', 'blk';
  assert public.fn_packing_from_evidence('in BB 110x110x110, uw 1,25mt') = 'Big Bags', 'in BB';
  assert public.fn_packing_from_evidence('jumbo bags') = 'Big Bags', 'jumbo bags';
  assert public.fn_packing_from_evidence('Big bags (1-1.5 t)') = 'Big Bags', 'the Ledger label';
  assert public.fn_packing_from_evidence('50 kg bags') = 'Bags', '50 kg bags';
  assert public.fn_packing_from_evidence('bagged') = 'Bags', 'bagged';
  assert public.fn_packing_from_evidence('in sling bags') = 'Pallets', 'sling bags are unit loads';
  assert public.fn_packing_from_evidence('coils') = 'Coils', 'coils';
  assert public.fn_packing_from_evidence('Break-bulk') = 'Unverified', '"break-bulk" is not "bulk"';
  assert public.fn_packing_from_evidence(null) is null and public.fn_packing_from_evidence('') is null and public.fn_packing_from_evidence('firm, 2.5%') is null,
    'no evidence → null, never a default';

  -- ── the contract's proof test (section 07) ────────────────────────────────
  r := public.fn_resolve_cargo_class(null, 'Grain', 'in bulk');
  assert r->>'cargo_type' = 'Dry Bulk' and r->>'regime' = 'GRAIN' and r->>'code' = 'GRAIN' and r->>'family' = 'Grains & Oilseeds',
    format('grain in bulk → Dry Bulk / GRAIN / GRAIN (%s)', r);
  assert (r->>'is_grain')::boolean and r->>'hazard_group' = '-', 'bulk grain is a grain cargo with no hazard group';
  r := public.fn_resolve_cargo_class(null, 'Grain', 'in bb');
  assert r->>'cargo_type' = 'Break Bulk' and r->>'regime' = 'CSS' and r->>'code' = 'CSS-10' and r->>'family' = 'Grains & Oilseeds',
    format('grain in big bags → Break Bulk / CSS / CSS-10, same family (%s)', r);
  assert not (r->>'is_grain')::boolean and r->>'css_category' = 'CSS-10', 'bagged grain is not a Grain Code cargo';

  -- ── T3 · packing overrides the base ───────────────────────────────────────
  r := public.fn_resolve_cargo_class(null, 'Fertiliser (Urea)', 'bagged');
  assert r->>'regime' = 'CSS' and r->>'code' = 'CSS-12' and r->>'cargo_type' = 'Break Bulk' and r->>'hazard_group' = '-', format('bagged urea → CSS-12 (%s)', r);
  r := public.fn_resolve_cargo_class(null, 'Fertiliser (Urea)', null);
  assert r->>'regime' = 'IMSBC' and r->>'hazard_group' = 'C' and r->>'cargo_type' = 'Dry Bulk' and r->>'packing' = 'Bulk', format('silent urea → its bulk default (%s)', r);
  r := public.fn_resolve_cargo_class(null, 'Soybean Meal', 'in big bags');
  assert r->>'regime' = 'CSS' and r->>'code' = 'CSS-10' and r->>'hazard_group' = '-', 'a group-B bulk cargo in big bags loses its IMSBC group';
  r := public.fn_resolve_cargo_class(null, 'Soybean Meal', 'in bulk');
  assert r->>'regime' = 'IMSBC' and r->>'hazard_group' = 'B' and r->>'family' = 'Grains & Oilseeds', 'family is independent of regime (seed cake, group B, Grains & Oilseeds)';
  r := public.fn_resolve_cargo_class(null, 'Steel Coils', null);
  assert r->>'packing' = 'Coils' and r->>'code' = 'CSS-06' and r->>'cargo_type' = 'Break Bulk', format('coil steel (%s)', r);
  r := public.fn_resolve_cargo_class(null, 'Coal', 'in bulk');
  assert r->>'hazard_group' = 'A and B', 'a combined group is one closed value';
  r := public.fn_resolve_cargo_class(null, 'Fertilisers Npk', 'in bulk');
  assert r->>'hazard_group' = 'B' and r->'flags' ? 'VERIFY', format('a split-group commodity takes the more hazardous group and is flagged (%s)', r);

  -- ── T4 · cargo type is derived; the dry-bulk CSS exception ────────────────
  r := public.fn_resolve_cargo_class(null, 'Steel Scrap', 'in bulk');
  assert r->>'regime' = 'CSS' and r->>'code' = 'CSS-09' and r->>'cargo_type' = 'Dry Bulk', format('scrap in bulk: CSS regime, traded as dry bulk (%s)', r);
  r := public.fn_resolve_cargo_class(null, 'Steel Scrap', 'bundles');
  assert r->>'cargo_type' = 'Break Bulk' and r->>'packing' = 'Units', 'scrap in bundles is break bulk';
  r := public.fn_resolve_cargo_class(null, 'Steel Rebars', null);
  assert r->>'cargo_type' = 'Break Bulk' and r->>'regime' = 'CSS', 'finished steel is break bulk';
  r := public.fn_resolve_cargo_class(null, 'Corn + Wheat', null, 'Dry Bulk');
  assert r->>'regime' = 'MULTI-PARCEL' and r->>'code' = 'MULTI' and r->>'family' = 'Multi-parcel' and r->>'cargo_type' = 'Dry Bulk' and r->'flags' ? 'MULTI_PARCEL',
    format('multi-parcel keeps the stored cargo type and is flagged (%s)', r);

  -- ── T1 · names: aliases, merged names, and abstention ─────────────────────
  r := public.fn_resolve_cargo_class(null, 'Corn', 'in bulk');
  assert r->>'master_name' = 'Corn (Maize)' and r->>'regime' = 'GRAIN', format('the vault name resolves to the platform name (%s)', r);
  r := public.fn_resolve_cargo_class(null, 'maize', null);
  assert r->>'master_name' = 'Corn (Maize)', 'Maize is the same commodity';
  r := public.fn_resolve_cargo_class(null, 'Scrap', null);
  assert r->>'master_name' = 'Steel Scrap' and r->>'cargo_type' = 'Dry Bulk', 'Scrap resolves to Steel Scrap';
  r := public.fn_resolve_cargo_class(null, 'Urea', null);
  assert r->>'master_name' = 'Fertiliser (Urea)', 'Urea resolves to Fertiliser (Urea)';
  r := public.fn_resolve_cargo_class(null, 'sfs', 'in bulk');
  assert r->>'master_name' = 'Sunflower Seeds' and r->>'regime' = 'GRAIN', format('sfs is Sunflower Seeds — grain, not seed cake (%s)', r);
  r := public.fn_resolve_cargo_class(null, 'Ammonium Nitrate BB', null);
  assert r->>'master_name' = 'Ammonium Nitrate' and r->>'packing' = 'Big Bags' and r->>'code' = 'CSS-10', format('packing in a retired name still counts as evidence (%s)', r);
  select id into v from public.commodities where canonical_name = 'Wheat';
  r := public.fn_resolve_cargo_class(v, 'whatever the row says', 'in bulk');
  assert r->>'master_name' = 'Wheat', 'the commodity id wins over the name';
  r := public.fn_resolve_cargo_class(null, 'Unobtainium Ore', 'in bb');
  assert not (r->>'matched')::boolean and r->'flags' ? 'UNMAPPED' and r->>'regime' is null and r->>'cargo_type' is null and r->>'packing' = 'Big Bags',
    format('an unknown commodity is UNMAPPED — nothing is guessed, not even the nearest name (%s)', r);
  r := public.fn_resolve_cargo_class(null, 'Wheats of the world', null);
  assert not (r->>'matched')::boolean, 'a name that merely starts like a known one does not match';

  -- ── T2 fallback · silent messages ─────────────────────────────────────────
  r := public.fn_resolve_cargo_class(null, 'Rice', null);
  assert r->>'packing' = 'Unverified' and r->'flags' ? 'PACKING_UNVERIFIED' and r->>'regime' = 'GRAIN', format('silent rice stays Unverified, it is not assumed bulk (%s)', r);
  r := public.fn_resolve_cargo_class(null, 'Wheat', null);
  assert r->>'packing' = 'Bulk' and not (r->'flags' ? 'PACKING_UNVERIFIED'), 'silent wheat is bulk by default';

  -- ── packing not stated, but the source says Break Bulk (owner ruling, 25 Nov 2026) ─────
  r := public.fn_resolve_cargo_class(null, 'Salt', null, 'Break Bulk');
  assert r->>'cargo_type' = 'Break Bulk' and r->>'regime' = 'CSS' and r->>'code' = 'CSS-12' and r->>'packing' = 'Unverified'
     and r->'flags' ? 'VERIFY_PACKING' and r->>'hazard_group' = '-',
    format('salt stated Break Bulk with no packing stays Break Bulk under CSS-12, flagged (%s)', r);
  r := public.fn_resolve_cargo_class(null, 'Wheat', null, 'Break Bulk');
  assert r->>'cargo_type' = 'Break Bulk' and r->>'packing' = 'Unverified' and not (r->>'is_grain')::boolean,
    format('even a bulk-by-default commodity: stated Break Bulk is not flipped to its bulk default (%s)', r);
  r := public.fn_resolve_cargo_class(null, 'Salt', null, 'Dry Bulk');
  assert r->>'cargo_type' = 'Dry Bulk' and r->>'regime' = 'IMSBC' and not (r->'flags' ? 'VERIFY_PACKING'), 'stated Dry Bulk with no packing keeps the bulk regime';
  r := public.fn_resolve_cargo_class(null, 'Salt', 'in bulk', 'Break Bulk');
  assert r->>'cargo_type' = 'Dry Bulk' and r->>'packing' = 'Bulk', 'STATED packing always wins over a stated cargo type';
  r := public.fn_resolve_cargo_class(null, 'Steel Scrap', null, 'Break Bulk');
  assert r->>'cargo_type' = 'Break Bulk' and r->>'code' = 'CSS-09' and r->'flags' ? 'VERIFY_PACKING', 'scrap stated Break Bulk with no packing stays Break Bulk';
  r := public.fn_resolve_cargo_class(null, 'Steel Rebars', null, 'Dry Bulk');
  assert r->>'cargo_type' = 'Break Bulk', 'a break-bulk commodity stated Dry Bulk is still derived Break Bulk';

  -- ── the batch form keeps the order ────────────────────────────────────────
  r := public.fn_resolve_cargo_class_batch('[{"commodity_name":"Wheat","packing_evidence":"in bulk"},{"commodity_name":"Unobtainium Ore"},{"commodity_name":"Grain","packing_evidence":"in bb"}]'::jsonb);
  assert jsonb_array_length(r) = 3 and r->0->>'regime' = 'GRAIN' and r->1->>'matched' = 'false' and r->2->>'code' = 'CSS-10', format('batch (%s)', r);

  -- ── the trigger: derived beats stored, on a plain insert and update ───────
  insert into public.cargo_listings (ref, commodity_name, cargo_type, qty_min_mt, qty_max_mt, packaging_type, is_grain_cargo)
  values ('ZZ-CLASS-1', 'Grain', 'Dry Bulk', 3000, 3000, 'big bags', true)
  returning * into l;
  assert l.cargo_type::text = 'Break Bulk' and l.asb_regime::text = 'CSS' and l.asb_code = 'CSS-10' and l.packing = 'Big Bags' and not l.is_grain_cargo,
    format('insert: the source said Dry Bulk + grain; bagged grain is stored Break Bulk / CSS-10 (%s %s %s)', l.cargo_type, l.asb_regime, l.asb_code);
  assert l.commodity_id is not null and l.commodity_category = 'Grains & Oilseeds' and l.css_category = 'CSS-10' and l.ref_version >= 1, 'insert: linked, family and version stored';

  update public.cargo_listings set packaging_type = 'bulk' where ref = 'ZZ-CLASS-1' returning * into l;
  assert l.cargo_type::text = 'Dry Bulk' and l.asb_regime::text = 'GRAIN' and l.is_grain_cargo and l.css_category is null and l.hazard_group = '-',
    'update of the packing re-derives everything';
  update public.cargo_listings set cargo_type = 'Break Bulk', is_grain_cargo = false where ref = 'ZZ-CLASS-1' returning * into l;
  assert l.cargo_type::text = 'Dry Bulk' and l.is_grain_cargo, 'a hand-typed cargo type does not survive: it is derived';
  update public.cargo_listings set notes = 'unrelated edit' where ref = 'ZZ-CLASS-1' returning * into l;
  assert l.cargo_type::text = 'Dry Bulk' and l.notes = 'unrelated edit', 'an unrelated update goes through untouched';

  insert into public.cargo_listings (ref, commodity_name, cargo_type, qty_min_mt, qty_max_mt)
  values ('ZZ-CLASS-2', 'Unobtainium Ore', 'Break Bulk', 500, 500)
  returning * into l;
  assert l.cargo_type::text = 'Break Bulk' and l.asb_regime is null and 'UNMAPPED' = any (l.resolve_flags) and l.commodity_id is null and l.packing = 'Unverified',
    'an unknown commodity keeps what it was given and carries UNMAPPED';

  insert into public.cargo_listings (ref, commodity_name, cargo_type, qty_min_mt, qty_max_mt)
  values ('ZZ-CLASS-3', 'Scrap', 'Dry Bulk', 5000, 5000)
  returning * into l;
  assert l.commodity_name = 'Steel Scrap' and l.cargo_type::text = 'Dry Bulk' and l.asb_code = 'CSS-09' and l.packing = 'Bulk',
    'a merged name is stored under its master, dry bulk under CSS-09';

  insert into public.cargo_listings (ref, commodity_name, cargo_type, qty_min_mt, qty_max_mt)
  values ('ZZ-CLASS-4', 'Cement', 'Break Bulk', 3000, 3000)
  returning * into l;
  assert l.cargo_type::text = 'Break Bulk' and l.asb_code = 'CSS-12' and l.packing = 'Unverified' and 'VERIFY_PACKING' = any (l.resolve_flags),
    'cement posted as Break Bulk with no packing is kept Break Bulk and flagged';
  update public.cargo_listings set packaging_type = 'big bags' where ref = 'ZZ-CLASS-4' returning * into l;
  assert l.asb_code = 'CSS-10' and l.packing = 'Big Bags' and not ('VERIFY_PACKING' = any (l.resolve_flags)), 'once the packing is stated the flag goes and the code follows it';

  -- ── the stored listings were re-resolved ──────────────────────────────────
  assert not exists (select 1 from public.cargo_listings where packing is null), 'every stored listing has a packing form';
  assert not exists (select 1 from public.cargo_listings x join public.commodities c on c.id = x.commodity_id where c.merged_into is not null),
    'no listing points at a merged (retired) commodity';
  assert not exists (select 1 from public.cargo_listings where asb_regime is not null and (asb_regime::text = 'IMSBC') <> (hazard_group <> '-')),
    'on listings too, a hazard group exists only under IMSBC';
  -- no stored listing was flipped away from a stated Break Bulk on a guess: every Break Bulk → Dry Bulk change
  -- has a STATED bulk packing behind it (its own, or the vault's by reference)
  assert not exists (
      select 1 from public.cargo_listings x
        join public.classification_sync_audit a on a.sync_label = 'listings-20261124' and a.kind = 'listing_before' and a.key = x.id::text
       where a.before->>'cargo_type' = 'Break Bulk' and x.cargo_type::text = 'Dry Bulk' and x.packing <> 'Bulk'),
    'a Break Bulk listing became Dry Bulk only where bulk packing is stated';
  assert not exists (select 1 from public.cargo_listings where asb_regime::text in ('GRAIN', 'IMSBC') and cargo_type::text <> 'Dry Bulk'),
    'GRAIN and IMSBC listings are Dry Bulk';
  assert not exists (select 1 from public.cargo_listings where asb_regime::text = 'GRAIN' and packing in ('Big Bags', 'Bags', 'Pallets')),
    'no packaged cargo is under the Grain Code';
  assert not exists (select 1 from public.cargo_listings where is_grain_cargo is distinct from (asb_regime::text = 'GRAIN') and asb_regime is not null),
    'the grain flag equals regime = GRAIN';

  raise notice 'ALL ASSERTIONS PASSED · classification resolver contract';
end
$smoke$;
rollback;

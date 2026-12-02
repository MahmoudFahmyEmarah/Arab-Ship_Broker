-- DQ-D05 follows the commodity's own rule (20261202100000, owner ruling 1 Dec 2026). Runs after 20261124100000 …
-- 20261202100000 and rolls everything back. Every name is invented (ZZ …); the gate is asked with p_log = false.
--   psql -v ON_ERROR_STOP=1 -f supabase/tests/classification/dq_grain_rule_smoke.sql
begin;

do $g$
declare
  v_tpl  jsonb;
  v_rule public.dq_rules%rowtype;
  v_ck   jsonb;
  v_res  jsonb;
  v_bad  text;
begin
  select * into strict v_rule from public.dq_rules where code = 'DQ-D05' and deleted_at is null;
  select ck into strict v_ck from jsonb_array_elements(v_rule.checks) ck where ck->>'table' = 'commodities' and ck->>'field' = 'is_grain';

  -- G1 · the commodity check reads the rule, not the name list; the rest of the rule says the same
  if v_ck->>'violation_sql' ~* 'grain_list' then raise exception 'G1: the commodity check still reads grain_list: %', v_ck->>'violation_sql'; end if;
  if v_ck->>'violation_sql' !~ 'r\.regime' then raise exception 'G1: the commodity check does not read the regime: %', v_ck->>'violation_sql'; end if;
  if v_ck->>'violation_sql' !~ 'meal\|cake' then raise exception 'G1: the processed-product test was lost: %', v_ck->>'violation_sql'; end if;
  if v_rule.name <> 'GRAIN only where the commodity''s rule says GRAIN' or v_rule.definition !~ 'rule is GRAIN' or v_rule.description ~ 'grain-list items' then
    raise exception 'G1: name / definition / description not aligned: % | % | %', v_rule.name, v_rule.definition, v_rule.description; end if;
  if v_ck ? 'fix_sql' then raise exception 'G1: a one-click fix came back on a commodity rule'; end if;

  -- G2 · the cargo_listings check is exactly as before; history and audit are written
  if (select ck from jsonb_array_elements(v_rule.checks) ck where ck->>'table' = 'cargo_listings')
     is distinct from
     (select ck from public.classification_sync_audit a, jsonb_array_elements(a.before->'checks') ck
       where a.sync_label = 'dq-rules-20261202' and a.key = 'DQ-D05' and ck->>'table' = 'cargo_listings') then
    raise exception 'G2: the cargo_listings check changed'; end if;
  if v_rule.version <> (select (before->>'version')::int + 1 from public.classification_sync_audit where sync_label = 'dq-rules-20261202' and key = 'DQ-D05') then
    raise exception 'G2: the version did not move by one'; end if;
  if not exists (select 1 from public.dq_rule_versions where rule_id = v_rule.id and version = v_rule.version and changed_by_name = 'Migration 20261202100000') then
    raise exception 'G2: no dq_rule_versions row for the new version'; end if;

  -- the gate, asked as the rules editor asks it (a whole commodity row as it would be). It speaks of a rule only
  -- while the rule is on and not audit-only for the channel: without that G3 and G6 would pass saying nothing.
  if not v_rule.enabled or public.fn_dq_effective_mode(v_rule.id, 'admin') = 'audit' then
    raise exception 'PRECONDITION: DQ-D05 is disabled or audit-only on the admin channel here (enabled %, mode %) — the gate assertions cannot be made',
      v_rule.enabled, public.fn_dq_effective_mode(v_rule.id, 'admin'); end if;
  select to_jsonb(c) into strict v_tpl from public.commodities c order by c.canonical_name limit 1;

  -- G3 · a GRAIN commodity whose name is not on the IMO list passes (the defect: Corn, Soybeans, Lentils …)
  v_res := public.fn_dq_validate('commodities', v_tpl || jsonb_build_object('canonical_name', 'ZZ Maize Probe', 'regime', 'GRAIN', 'is_grain', true, 'is_active', true), 'admin', 'dq grain smoke', null, false);
  if exists (select 1 from jsonb_array_elements(coalesce(v_res->'issues', '[]')) i where i->>'rule_code' = 'DQ-D05') then
    raise exception 'G3: a GRAIN commodity was refused by DQ-D05: %', v_res; end if;
  v_res := public.fn_dq_validate('commodities', v_tpl || jsonb_build_object('canonical_name', 'ZZ Soybeans', 'regime', 'GRAIN', 'is_grain', true, 'is_active', true), 'admin', 'dq grain smoke', null, false);
  if exists (select 1 from jsonb_array_elements(coalesce(v_res->'issues', '[]')) i where i->>'rule_code' = 'DQ-D05') then
    raise exception 'G3: Soybeans (GRAIN) was refused by DQ-D05: %', v_res; end if;

  -- G4 · a processed product is never GRAIN, whatever its rule says
  v_res := public.fn_dq_validate('commodities', v_tpl || jsonb_build_object('canonical_name', 'ZZ Soybean Meal', 'regime', 'GRAIN', 'is_grain', true, 'is_active', true), 'admin', 'dq grain smoke', null, false);
  if not exists (select 1 from jsonb_array_elements(coalesce(v_res->'issues', '[]')) i where i->>'rule_code' = 'DQ-D05') then
    raise exception 'G4: a processed product with the grain flag passed DQ-D05: %', v_res; end if;

  -- G5 · the grain flag on a commodity whose rule is not GRAIN is caught (bagged grain is CSS, not GRAIN)
  v_res := public.fn_dq_validate('commodities', v_tpl || jsonb_build_object('canonical_name', 'ZZ Bagged Wheat', 'regime', 'CSS', 'is_grain', true, 'is_active', true), 'admin', 'dq grain smoke', null, false);
  if not exists (select 1 from jsonb_array_elements(coalesce(v_res->'issues', '[]')) i where i->>'rule_code' = 'DQ-D05') then
    raise exception 'G5: the grain flag under a CSS rule passed DQ-D05: %', v_res; end if;

  -- G6 · no grain flag → nothing to say; no stated regime → not refused on that ground
  v_res := public.fn_dq_validate('commodities', v_tpl || jsonb_build_object('canonical_name', 'ZZ Iron Probe', 'regime', 'IMSBC', 'is_grain', false, 'is_active', true), 'admin', 'dq grain smoke', null, false);
  if exists (select 1 from jsonb_array_elements(coalesce(v_res->'issues', '[]')) i where i->>'rule_code' = 'DQ-D05') then
    raise exception 'G6: a commodity without the grain flag was flagged by DQ-D05: %', v_res; end if;
  v_res := public.fn_dq_validate('commodities', (v_tpl - 'regime') || jsonb_build_object('canonical_name', 'ZZ Unstated Grain', 'is_grain', true, 'is_active', true), 'admin', 'dq grain smoke', null, false);
  if exists (select 1 from jsonb_array_elements(coalesce(v_res->'issues', '[]')) i where i->>'rule_code' = 'DQ-D05') then
    raise exception 'G6: a commodity with no stated regime was refused on that ground: %', v_res; end if;

  -- G7 · the live catalogue: every active GRAIN commodity can be edited — DQ-D05 says nothing of it and no rule
  -- fails to evaluate on it (the strict gate refuses on either). A GRAIN name that carries a processed word
  -- ("Feed Barley") would be refused, against the vault: it fails here by name instead of hiding.
  if not exists (select 1 from public.commodities c where c.is_active and c.regime::text = 'GRAIN') then
    raise exception 'G7: the catalogue has no active GRAIN commodity — nothing to prove'; end if;
  select string_agg(c.canonical_name, ', ' order by c.canonical_name) into v_bad
    from public.commodities c,
         lateral public.fn_dq_validate('commodities', to_jsonb(c), 'admin', 'dq grain smoke', null, false) g
   where c.is_active and c.regime::text = 'GRAIN'
     and (coalesce((g->>'errors')::int, 0) > 0
          or exists (select 1 from jsonb_array_elements(coalesce(g->'issues', '[]')) i where i->>'rule_code' = 'DQ-D05'));
  if v_bad is not null then raise exception 'G7: active GRAIN commodities DQ-D05 still refuses (or a rule that does not evaluate): %', v_bad; end if;

  raise notice 'DQ GRAIN RULE SMOKE: ALL ASSERTIONS PASSED';
end
$g$;

rollback;

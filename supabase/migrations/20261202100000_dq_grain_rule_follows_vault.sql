-- ════════════════════════════════════════════════════════════════════════════════════════════════════════════════
-- Data Quality · DQ-D05 follows the commodity's own rule, not the name list (owner ruling, 1 Dec 2026: "Follow the
-- vault")
--
-- DQ-D05 "GRAIN only for bulk items on the grain list" judged a commodity by matching its NAME, as a whole word,
-- against public.grain_list. The list carries the IMO wording — "Maize/Corn", "Soybeans (whole)", "Rapeseed (whole)",
-- "Pulses" — so Corn, Maize, Soybeans, Sunflower Seeds, Linseed, Lentils, Peas and Rapeseeds, all GRAIN in the
-- classification vault, broke the rule. Since 24 Nov 2026 the vault (Admin → Commodities, versioned) is the source
-- of the classification, and the rules editor refuses a change the strict data-quality gate blocks: after
-- 20261126100000 not one of those grains could be edited (found on the staging rehearsal of 1 Dec 2026).
--
-- The commodity check becomes: the grain flag only where the commodity's rule says GRAIN, and never for a processed
-- product (meal, cake, pellets, bran, flour, husks, hulls, feed, screenings, dust — unchanged). A commodity whose
-- regime is not stated is not refused on that ground. The cargo_listings check (processed products) is unchanged.
-- The rule's name, description and definition say the same.
--
-- Changed only where the seeded wording is still there (a rule someone edited since is left alone, with a WARNING);
-- the row from before is kept (classification_sync_audit, 'dq-rules-20261202') for the DOWN, and the change is a
-- new version of the rule (dq_rule_versions). Plain SQL, no data outside dq_rules / dq_rule_versions /
-- classification_sync_audit. DOWN: supabase/rollback/20261202100000_dq_grain_rule_follows_vault_down.sql.
-- ════════════════════════════════════════════════════════════════════════════════════════════════════════════════
set local lock_timeout = '5s';

do $d05$
declare
  LABEL    constant text := 'dq-rules-20261202';
  OLD_LIST constant text := $a$not exists (select 1 from public.grain_list g where g.is_active and lower(r.canonical_name) ~ ('\m' || lower(g.market_name) || '\M'))$a$;
  NEW_RULE constant text := $a$(r.regime is not null and r.regime::text <> 'GRAIN')$a$;
  OLD_NAME constant text := 'GRAIN only for bulk items on the grain list';
  NEW_NAME constant text := 'GRAIN only where the commodity''s rule says GRAIN';
  OLD_DESC constant text := 'GRAIN applies only to grain-list items shipped in bulk.';
  NEW_DESC constant text := 'GRAIN applies only where the commodity''s classification rule says GRAIN (Admin → Commodities, the vault).';
  OLD_DEF  constant text := 'is_grain ⇒ commodity in grain_list and not processed';
  NEW_DEF  constant text := 'is_grain ⇒ the commodity''s rule is GRAIN and it is not a processed product';
  ru     public.dq_rules%rowtype;
  v_new  jsonb;
  v_hits integer;
begin
  select * into ru from public.dq_rules where code = 'DQ-D05' and deleted_at is null;
  if not found then
    raise warning 'DQ-D05: no such rule — nothing changed';
    return;
  end if;

  select count(*) into v_hits
    from jsonb_array_elements(ru.checks) ck
   where ck->>'table' = 'commodities' and ck->>'field' = 'is_grain' and strpos(ck->>'violation_sql', OLD_LIST) > 0;
  if exists (select 1 from public.classification_sync_audit where sync_label = LABEL) then
    if v_hits = 0 then
      raise notice 'DQ-D05: already follows the vault (%), nothing to do', LABEL;
      return;
    end if;
    -- the record of an earlier application is there, yet the rule reads the name list again: the DOWN of
    -- 20261126100000 was run without this migration's DOWN first. That record describes a rule that is gone.
    delete from public.dq_rule_versions where changed_by_name = 'Migration 20261202100000';
    delete from public.classification_sync_audit where sync_label = LABEL;
    raise notice 'DQ-D05: the record of an earlier application was stale (the rule reads the name list again) — replaced';
  end if;
  if v_hits <> 1 then
    raise warning 'DQ-D05: the commodity check no longer carries the grain-list test as seeded (edited since?) — nothing changed; align it by hand in Admin → Data Quality';
    return;
  end if;

  select jsonb_agg(
           case when ck->>'table' = 'commodities' and ck->>'field' = 'is_grain' and strpos(ck->>'violation_sql', OLD_LIST) > 0 then
             ck || jsonb_build_object(
               'violation_sql', replace(ck->>'violation_sql', OLD_LIST, NEW_RULE),
               'observed_sql',  $a$'is_grain true · rule ' || coalesce(r.regime::text, '—') || ' · ' || r.canonical_name$a$,
               'expected_text', 'false — unless the commodity''s rule is GRAIN and it is not a processed product',
               'message',       'The grain flag goes only with a GRAIN rule, and never to a processed product (meal, cake, pellets, bran). Change it in Admin → Commodities (a versioned rule change).')
           else ck end
           order by ord)
    into v_new
    from jsonb_array_elements(ru.checks) with ordinality as t(ck, ord);

  insert into public.classification_sync_audit (sync_label, kind, key, before)
  values (LABEL, 'dq_rule', ru.code, jsonb_build_object('checks', ru.checks, 'version', ru.version, 'updated_at', ru.updated_at,
                                                        'name', ru.name, 'description', ru.description, 'definition', ru.definition));
  update public.dq_rules
     set checks      = v_new,
         name        = case when name = OLD_NAME then NEW_NAME else name end,
         description = replace(description, OLD_DESC, NEW_DESC),
         definition  = case when definition = OLD_DEF then NEW_DEF else definition end,
         version     = version + 1,
         updated_at  = now()
   where id = ru.id;
  insert into public.dq_rule_versions (rule_id, version, snapshot, note, changed_by_name)
  select r.id, r.version, to_jsonb(r) - 'created_at' - 'updated_at',
         'DQ-D05 follows the commodity''s own rule (the vault), not the grain-list names (owner ruling, 1 Dec 2026)',
         'Migration 20261202100000'
    from public.dq_rules r where r.id = ru.id;
  raise notice 'DQ-D05: the grain flag now follows the commodity''s rule (version %)', ru.version + 1;
end
$d05$;

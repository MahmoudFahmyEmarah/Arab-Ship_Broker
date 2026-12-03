-- DOWN for 20261124120000_classification_reference: puts the catalogue back exactly as the sync found it and
-- removes the reference tables.
--
-- Restores from the before-images the sync kept in classification_sync_audit (sync_label 'vault-20261124'):
--   · every commodities row that existed is restored column by column (name, flags, aliases, regime, code …);
--   · the commodities rows the sync inserted are deleted;
--   · market_names rows are restored / the inserted ones deleted.
-- The DOWN of 20261124130000 MUST have run first: it relinks the listings back to the commodities they had
-- (a listing still pointing at a row this DOWN deletes would block it, by foreign key) and drops the resolver
-- that reads the columns removed here. This DOWN refuses while a listing still points at an inserted row.
--
-- It also discards every rule edited in Admin → Commodities since the sync (the platform has been the source
-- since then). It therefore refuses unless the caller states that it knows:
--     set local asb.classification_reference_down = 'rules-exported:<where>';
set local lock_timeout = '5s';

do $$
begin
  if coalesce(current_setting('asb.classification_reference_down', true), '') !~ '^rules-exported:.+' then
    raise exception 'CLASSIFICATION_REFERENCE_DOWN_REFUSED: this discards the classification rules edited on the platform since the vault sync. Export public.commodities first, then: set local asb.classification_reference_down = ''rules-exported:<where>'';'
      using errcode = '55000';
  end if;
  if exists (select 1 from public.cargo_listings l
              join public.classification_sync_audit a
                on a.sync_label = 'vault-20261124' and a.kind = 'commodity_inserted' and a.key = l.commodity_id::text) then
    raise exception 'CLASSIFICATION_REFERENCE_DOWN_REFUSED: listings still point at commodities this sync inserted — run the DOWN of 20261124130000 first, or relink them'
      using errcode = '55000';
  end if;
end $$;

-- 1 · market_names
delete from public.market_names m
 using public.classification_sync_audit a
 where a.sync_label = 'vault-20261124' and a.kind = 'market_name_inserted' and a.key = m.market_name;
update public.market_names m
   set regime = (a.before->>'regime')::public.cargo_regime_enum, code = a.before->>'code',
       group_or_cat = a.before->>'group_or_cat', note = a.before->>'note'
  from public.classification_sync_audit a
 where a.sync_label = 'vault-20261124' and a.kind = 'market_name_before' and a.key = m.market_name;

-- 2 · commodities: the checks on the new columns go first (a restored regime need not agree with a hazard group
--     that is about to be dropped), then the self-references, then delete what was inserted and restore the rest
alter table public.commodities
  drop constraint if exists commodities_not_merged_into_self,
  drop constraint if exists commodities_hazard_group_regime_check,
  drop constraint if exists commodities_hazard_group_check;
update public.commodities set merged_into = null where merged_into is not null;
update public.commodity_review_queue q set mapped_commodity_id = null
  from public.classification_sync_audit a
 where a.sync_label = 'vault-20261124' and a.kind = 'commodity_inserted' and a.key = q.mapped_commodity_id::text;
delete from public.commodities c
 using public.classification_sync_audit a
 where a.sync_label = 'vault-20261124' and a.kind = 'commodity_inserted' and a.key = c.id::text;
update public.commodities c
   set canonical_name  = b.canonical_name,
       display_aliases = b.display_aliases,
       cargo_type      = b.cargo_type,
       imsbc_category  = b.imsbc_category,
       is_dg           = b.is_dg,
       is_grain        = b.is_grain,
       is_active       = b.is_active,
       category_label  = b.category_label,
       official_code   = b.official_code,
       regime          = b.regime,
       hazard_class    = b.hazard_class
  from public.classification_sync_audit a,
       lateral jsonb_populate_record(null::public.commodities, a.before) b
 where a.sync_label = 'vault-20261124' and a.kind = 'commodity_before' and a.key = c.id::text;

-- 3 · the reference objects
alter table public.commodities
  drop column if exists ref_note,
  drop column if exists merged_into,
  drop column if exists dry_css,
  drop column if exists default_packing,
  drop column if exists hazard_group,
  drop column if exists family;

drop function if exists public.fn_classification_ref_version();
drop table if exists public.classification_ref_versions;
drop table if exists public.packing_phrases;
drop table if exists public.packing_forms;
drop table if exists public.classification_families;
-- the audit rows of THIS sync have done their job; rows of other labels (the listing backfill) are kept
delete from public.classification_sync_audit where sync_label = 'vault-20261124';
do $$ begin
  if not exists (select 1 from public.classification_sync_audit) then
    drop table public.classification_sync_audit;
  end if;
end $$;

-- DOWN for 20261124130000_classification_resolver: removes the resolver and its trigger and puts every stored
-- listing back to the classification it had before the one-time re-resolve.
--
-- Restores, from the before-images kept under classification_sync_audit label 'listings-20261124':
-- commodity_id, commodity_name, packaging_type, cargo_type, is_grain_cargo, css_category, commodity_category.
-- A listing created AFTER the re-resolve has no before-image and keeps what the resolver gave it (its values
-- are ordinary column values; only the resolver columns are dropped). Matches are refreshed for the listings
-- whose cargo type or grain flag changes back.
--
-- The application code that writes the resolver columns (lib/sync/sheets.ts, stage.ts) must be rolled back
-- FIRST: a sync commit carrying packing / asb_regime fails once the columns are gone.
-- It refuses unless the caller states that it knows listings are being reclassified back:
--     set local asb.classification_resolver_down = 'confirmed:<who>';
set local lock_timeout = '5s';

do $$
begin
  if coalesce(current_setting('asb.classification_resolver_down', true), '') !~ '^confirmed:.+' then
    raise exception 'CLASSIFICATION_RESOLVER_DOWN_REFUSED: this reclassifies every stored listing back to its earlier values and drops the resolver. Then: set local asb.classification_resolver_down = ''confirmed:<who>'';'
      using errcode = '55000';
  end if;
end $$;

drop trigger if exists trg_cl_q_classify on public.cargo_listings;

do $restore$
declare
  l record;
  n integer := 0;
begin
  create temporary table _changed on commit drop as
    select x.id
      from public.cargo_listings x
      join public.classification_sync_audit a on a.sync_label = 'listings-20261124' and a.kind = 'listing_before' and a.key = x.id::text
     where (a.before->>'cargo_type') is distinct from x.cargo_type::text
        or (a.before->>'is_grain_cargo')::boolean is distinct from x.is_grain_cargo;

  alter table public.cargo_listings disable trigger user;
  update public.cargo_listings x
     set commodity_id       = nullif(a.before->>'commodity_id', '')::uuid,
         commodity_name     = a.before->>'commodity_name',
         packaging_type     = a.before->>'packaging_type',
         cargo_type         = (a.before->>'cargo_type')::public.cargo_type_enum,
         is_grain_cargo     = coalesce((a.before->>'is_grain_cargo')::boolean, false),
         css_category       = a.before->>'css_category',
         commodity_category = a.before->>'commodity_category'
    from public.classification_sync_audit a
   where a.sync_label = 'listings-20261124' and a.kind = 'listing_before' and a.key = x.id::text;
  alter table public.cargo_listings enable trigger user;

  for l in select id from _changed loop
    perform public.fn_refresh_matches_for_cargo(l.id);
    n := n + 1;
  end loop;
  raise notice 'classification DOWN: listings restored; matches refreshed for %', n;
end
$restore$;

delete from public.classification_sync_audit where sync_label = 'listings-20261124';

drop function if exists public.fn_cl_classify();
drop function if exists public.fn_resolve_cargo_class_batch(jsonb);
drop function if exists public.fn_resolve_cargo_class(uuid, text, text, text);
drop function if exists public.fn_packing_from_evidence(text);

alter table public.cargo_listings
  drop constraint if exists cargo_listings_hazard_group_check,
  drop column if exists ref_version,
  drop column if exists resolve_flags,
  drop column if exists hazard_group,
  drop column if exists asb_code,
  drop column if exists asb_regime,
  drop column if exists packing;

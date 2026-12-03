-- ════════════════════════════════════════════════════════════════════════
-- Classification contract · the reference tables, synced ONCE from the vault (24 Nov 2026)
--
-- Owner rulings of 24 Nov 2026: the vault "ArabShipBroker_UNIFIED_CargoMap_24Nov2026.xlsx" (sha1 a99b99c6…,
-- resolver sheet 05_CLASS_MARKET_NAME, 148 names) is loaded here once; from this migration on THE PLATFORM IS
-- THE SOURCE of the classification rules, edited in Admin → Commodities, every change a new reference version.
--
-- Before this, three tables disagreed: the vault (148 names), market_names (86, a July copy that still carried
-- "C (default)", "verify (some B)" and "DEFAULT→GRAIN" in enum columns) and commodities (131, with packing
-- baked into names — "Salt BB (Bags)", "Cement Bulk" — two spellings of one commodity, and the hazard group
-- written into category_label). public.commodities becomes the one resolver table:
--
--   regime · official_code · hazard_group · family · default_packing · dry_css       one closed value each
--   classification_families (11) · packing_forms (8) · packing_phrases                the closed sets, as tables
--   classification_ref_versions                                                        one row per change of the rules
--
-- What the sync does, in this order:
--   0 · keeps the before-image of every commodities and market_names row (classification_sync_audit)
--   1 · updates the names both sides have, inserts the 60-odd the platform lacked
--   2 · makes one commodity of every two names for the same thing (rulings of 24 Nov 2026). Where the two
--       sides differed the PLATFORM's name survives — Corn (Maize), Steel Scrap, Fertiliser (Urea), DDGS, GBFS,
--       Wire Rod in Coils — except two that carried a defect in the name itself (Ammonium Nitrate BB,
--       Sunflower Meal (SFS)), where the plain name survives. The other row is retired with merged_into set
--       and its name becomes an alias. LISTINGS ARE NOT TOUCHED HERE — they are relinked, with their own
--       before-image, by 20261124130000.
--   3 · retires platform-only names that no listing uses
--   4 · fixes the aliases the contract names (sfs = Sunflower Seeds, not Sunflower Meal)
--   5 · brings market_names to the same 148 rows, cleaned
--
-- How each value was derived (rulings of 24 Nov 2026) is in tmp/Data/vault-20261124/reference_from_vault.csv:
-- family = the most frequent family of the name's cargo rows ('+' names are Multi-parcel); default packing =
-- Bulk only for a GRAIN/IMSBC name the vault never left Unverified and mostly carries in bulk.
--
-- Idempotent. Plain SQL. Needs 20261124110000 (the MULTI-PARCEL enum value) committed first.
-- DOWN: supabase/rollback/20261124120000_classification_reference_down.sql
-- ════════════════════════════════════════════════════════════════════════
set local lock_timeout = '5s';

-- ── 1 · the closed sets ─────────────────────────────────────────────────────
create table if not exists public.classification_families (
  name       text primary key,
  sort_order smallint not null default 100
);
comment on table public.classification_families is 'The 11 commodity families of the classification contract (T5). A commodity has exactly one, independent of its regime.';
insert into public.classification_families (name, sort_order) values
  ('Grains & Oilseeds', 10), ('Fertilisers', 20), ('Salt & Minerals', 30), ('Cement & Clinker', 40),
  ('Coal & Carbon', 50), ('Steel Products', 60), ('Chemicals & Industrial', 70), ('Olive Products', 80),
  ('Wood & Forest Products', 90), ('General & Bagged Cargo', 100), ('Multi-parcel', 110)
on conflict (name) do nothing;

create table if not exists public.packing_forms (
  name       text primary key,
  sort_order smallint not null default 100,
  packaged   boolean not null default true
);
comment on table public.packing_forms is 'The 8 packing forms of the classification contract (T2). packaged = false for Bulk and for Unverified (the message did not say and the commodity has no default).';
insert into public.packing_forms (name, sort_order, packaged) values
  ('Bulk', 10, false), ('Big Bags', 20, true), ('Bags', 30, true), ('Pallets', 40, true),
  ('Boxes', 50, true), ('Coils', 60, true), ('Units', 70, true), ('Unverified', 80, false)
on conflict (name) do nothing;

create table if not exists public.packing_phrases (
  phrase  text primary key check (phrase = lower(btrim(phrase)) and phrase <> ''),
  packing text not null references public.packing_forms(name) on update cascade,
  note    text
);
comment on table public.packing_phrases is 'How a message states packing → the packing form (contract T2). Matched as whole words, longest phrase first. A phrase may map to Unverified on purpose ("break-bulk" says the cargo is packed, not how).';
insert into public.packing_phrases (phrase, packing, note) values
  -- the contract's own list
  ('in bulk', 'Bulk', null), ('blk', 'Bulk', null), ('bulk', 'Bulk', null),
  ('bb', 'Big Bags', null), ('big bags', 'Big Bags', null), ('big bag', 'Big Bags', null),
  ('jumbo bags', 'Big Bags', null), ('jumbo bag', 'Big Bags', null), ('fibc', 'Big Bags', null),
  ('50 kg bags', 'Bags', null), ('small bags', 'Bags', null), ('loose bags', 'Bags', null),
  ('bags', 'Bags', null), ('bagged', 'Bags', null), ('sacks', 'Bags', null),
  ('sling bags', 'Pallets', 'contract T2: sling bags are unit loads'),
  ('pallets', 'Pallets', null), ('palletised', 'Pallets', null), ('palletized', 'Pallets', null),
  ('coils', 'Coils', null), ('units', 'Units', null),
  -- labels the platform already stores in packaging_type (forms, earlier syncs)
  ('bundles', 'Units', 'platform label'), ('drums', 'Units', 'platform label'), ('barrels', 'Units', 'platform label'),
  ('rolls', 'Units', 'platform label'), ('cartons', 'Boxes', 'platform label'), ('crates', 'Boxes', 'platform label'),
  ('boxes', 'Boxes', null),
  ('break-bulk', 'Unverified', 'says packed, not how — must not be read as "bulk"'),
  ('break bulk', 'Unverified', 'says packed, not how — must not be read as "bulk"'),
  ('breakbulk', 'Unverified', 'says packed, not how — must not be read as "bulk"')
on conflict (phrase) do nothing;

create table if not exists public.classification_ref_versions (
  version     integer generated by default as identity primary key,
  label       text not null,
  source      text,
  source_sha1 text,
  name_count  integer,
  note        text,
  created_by  text,
  created_at  timestamptz not null default now()
);
comment on table public.classification_ref_versions is 'One row per change of the classification rules. Every listing stores the version it was resolved under (cargo_listings.ref_version), so a value that looks wrong can be traced to the table or to the code.';

create or replace function public.fn_classification_ref_version()
 returns integer language sql stable set search_path to ''
as $$ select coalesce(max(version), 0) from public.classification_ref_versions $$;
comment on function public.fn_classification_ref_version() is 'The current version of the classification reference.';
revoke all on function public.fn_classification_ref_version() from public, anon;
grant execute on function public.fn_classification_ref_version() to authenticated, service_role;

create table if not exists public.classification_sync_audit (
  id         bigint generated always as identity primary key,
  sync_label text not null,
  kind       text not null,
  key        text not null,
  before     jsonb,
  created_at timestamptz not null default now()
);
comment on table public.classification_sync_audit is 'Before-images kept by the classification migrations (commodity, market name, listing) so their DOWNs can restore exactly what was there. Service-role only.';
create index if not exists idx_classification_sync_audit_label on public.classification_sync_audit (sync_label, kind);

-- reference data is world-readable (like css_categories); the audit and the versions are not
alter table public.classification_families     enable row level security;
alter table public.packing_forms               enable row level security;
alter table public.packing_phrases             enable row level security;
alter table public.classification_ref_versions enable row level security;
alter table public.classification_sync_audit   enable row level security;
drop policy if exists "classification_families read" on public.classification_families;
drop policy if exists "packing_forms read"           on public.packing_forms;
drop policy if exists "packing_phrases read"         on public.packing_phrases;
create policy "classification_families read" on public.classification_families for select to anon, authenticated using (true);
create policy "packing_forms read"           on public.packing_forms           for select to anon, authenticated using (true);
create policy "packing_phrases read"         on public.packing_phrases         for select to anon, authenticated using (true);
revoke all on table public.classification_families, public.packing_forms, public.packing_phrases,
                    public.classification_ref_versions, public.classification_sync_audit from public, anon, authenticated;
grant select on table public.classification_families, public.packing_forms, public.packing_phrases to anon, authenticated;
grant all on table public.classification_families, public.packing_forms, public.packing_phrases,
                   public.classification_ref_versions, public.classification_sync_audit to service_role;

-- ── 2 · the resolver columns on the catalogue ───────────────────────────────
alter table public.commodities
  add column if not exists family          text references public.classification_families(name) on update cascade,
  add column if not exists hazard_group    text,
  add column if not exists default_packing text references public.packing_forms(name) on update cascade,
  add column if not exists dry_css         boolean not null default false,
  add column if not exists merged_into     uuid references public.commodities(id),
  add column if not exists ref_note        text;

comment on column public.commodities.family          is 'Commodity family (contract T5), one of classification_families. Independent of regime.';
comment on column public.commodities.hazard_group    is 'IMSBC group: A, B, C or "A and B". "-" for every regime other than IMSBC. One closed value — a doubt goes to ref_note.';
comment on column public.commodities.default_packing is 'The packing assumed when a message does not state one (contract T2). Unverified = no default; never assumed Bulk to look complete.';
comment on column public.commodities.dry_css         is 'Stowed under the CSS Code but traded as dry bulk (Scrap, Slag, GBFS): CARGO_TYPE stays Dry Bulk when carried in bulk (contract T4).';
comment on column public.commodities.merged_into     is 'This name was merged into another commodity; it is retired and resolves to that one.';
comment on column public.commodities.ref_note        is 'Why a reference value is what it is: a default, a VERIFY, a merge. Free text — the enum columns stay clean.';

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'commodities_hazard_group_check') then
    alter table public.commodities add constraint commodities_hazard_group_check
      check (hazard_group is null or hazard_group in ('A', 'B', 'C', 'A and B', '-'));
  end if;
  if not exists (select 1 from pg_constraint where conname = 'commodities_hazard_group_regime_check') then
    -- hazard group applies only under IMSBC (contract T3.3)
    alter table public.commodities add constraint commodities_hazard_group_regime_check
      check (hazard_group is null or (regime = 'IMSBC') = (hazard_group <> '-'));
  end if;
  if not exists (select 1 from pg_constraint where conname = 'commodities_not_merged_into_self') then
    alter table public.commodities add constraint commodities_not_merged_into_self check (merged_into is distinct from id);
  end if;
end $$;

-- ── 3 · the one-time sync from the vault ────────────────────────────────────
do $sync$
declare
  v_label constant text := 'vault-20261124';
  v_n integer;
begin
  if exists (select 1 from public.classification_ref_versions where label = v_label) then
    raise notice 'classification reference: % already synced — skipped', v_label;
    return;
  end if;

  create temporary table _ref (
    name text primary key, regime text not null, code text, hazard_group text not null, family text,
    default_packing text not null, dry_css boolean not null, cargo_type text not null, note text
  ) on commit drop;
  insert into _ref (name, regime, code, hazard_group, family, default_packing, dry_css, cargo_type, note) values
    ('Agri Products', 'GRAIN', 'GRAIN', '-', 'Grains & Oilseeds', 'Bulk', false, 'Dry Bulk', 'code: DEFAULT->GRAIN resolved to GRAIN'),
    ('Agri Straw', 'IMSBC', 'VEGETABLE PRODUCTS', 'C', 'Grains & Oilseeds', 'Bulk', false, 'Dry Bulk', null),
    ('Alfalfa Pellets', 'IMSBC', 'ALFALFA', 'C', 'Grains & Oilseeds', 'Bulk', false, 'Dry Bulk', null),
    ('Bagged Cargo', 'CSS', 'CSS-12', '-', 'General & Bagged Cargo', 'Unverified', false, 'Break Bulk', null),
    ('Barley', 'GRAIN', 'GRAIN', '-', 'Grains & Oilseeds', 'Bulk', false, 'Dry Bulk', null),
    ('Bauxite', 'IMSBC', 'BAUXITE', 'C', 'Salt & Minerals', 'Bulk', false, 'Dry Bulk', null),
    ('Bentonite', 'IMSBC', 'BENTONITE', 'C', 'Salt & Minerals', 'Bulk', false, 'Dry Bulk', null),
    ('Big Bags', 'CSS', 'CSS-10', '-', 'General & Bagged Cargo', 'Unverified', false, 'Break Bulk', null),
    ('Calcined Coke', 'IMSBC', 'PETROLEUM COKE (CALCINED)', 'B', 'Coal & Carbon', 'Bulk', false, 'Dry Bulk', null),
    ('Cement', 'IMSBC', 'CEMENT', 'C', 'Cement & Clinker', 'Unverified', false, 'Dry Bulk', null),
    ('Cement Bb', 'CSS', 'CSS-12', '-', 'Cement & Clinker', 'Unverified', false, 'Break Bulk', null),
    ('Cement Bb + Steel', 'MULTI-PARCEL', 'MULTI', '-', 'Multi-parcel', 'Unverified', false, 'Break Bulk', null),
    ('Cement Copper', 'IMSBC', 'CEMENT COPPER', 'A', 'Chemicals & Industrial', 'Bulk', false, 'Dry Bulk', null),
    ('China Clay', 'IMSBC', 'CLAY', 'C', 'Salt & Minerals', 'Bulk', false, 'Dry Bulk', null),
    ('Clinker', 'IMSBC', 'CEMENT CLINKERS', 'C', 'Cement & Clinker', 'Bulk', false, 'Dry Bulk', null),
    ('Coal', 'IMSBC', 'COAL', 'A and B', 'Coal & Carbon', 'Bulk', false, 'Dry Bulk', null),
    ('Copper Concentrates', 'IMSBC', 'COPPER CONCENTRATE', 'A', 'Chemicals & Industrial', 'Bulk', false, 'Dry Bulk', null),
    ('Corn', 'GRAIN', 'GRAIN', '-', 'Grains & Oilseeds', 'Bulk', false, 'Dry Bulk', null),
    ('Corn + Soybean Meal', 'MULTI-PARCEL', 'MULTI', '-', 'Multi-parcel', 'Unverified', false, 'Dry Bulk', null),
    ('Corn + Wheat', 'MULTI-PARCEL', 'MULTI', '-', 'Multi-parcel', 'Unverified', false, 'Dry Bulk', null),
    ('Corn Germ + Sunflower Seeds', 'MULTI-PARCEL', 'MULTI', '-', 'Multi-parcel', 'Unverified', false, 'Dry Bulk', null),
    ('Dap', 'IMSBC', 'AMMONIUM PHOSPHATE', 'C', 'Fertilisers', 'Bulk', false, 'Dry Bulk', null),
    ('Ddgs', 'IMSBC', 'DISTILLERS DRIED GRAINS WITH SOLUBLES', 'C', 'Grains & Oilseeds', 'Bulk', false, 'Dry Bulk', null),
    ('Dolomite', 'IMSBC', 'DOLOMITE', 'C', 'Salt & Minerals', 'Bulk', false, 'Dry Bulk', null),
    ('Fertilisers', 'IMSBC', 'FERTILIZERS WITHOUT NITRATES', 'C', 'Fertilisers', 'Bulk', false, 'Dry Bulk', 'code: DEFAULT->see note resolved to FERTILIZERS WITHOUT NITRATES (default; re-resolve when the grade is stated); group: default'),
    ('Fertilisers Npk', 'IMSBC', 'NPK FERTILIZER', 'B', 'Fertilisers', 'Bulk', false, 'Dry Bulk', 'group: more hazardous taken, VERIFY per grade'),
    ('Gbfs', 'CSS', 'CSS-10', '-', 'Steel Products', 'Bulk', true, 'Dry Bulk', null),
    ('Grain', 'GRAIN', 'GRAIN', '-', 'Grains & Oilseeds', 'Bulk', false, 'Dry Bulk', null),
    ('Grit', 'IMSBC', 'STONE CHIPPINGS', 'C', 'Salt & Minerals', 'Bulk', false, 'Dry Bulk', null),
    ('Hbi', 'IMSBC', 'DIRECT REDUCED IRON (B)', 'B', 'Steel Products', 'Bulk', false, 'Dry Bulk', null),
    ('Iron Ore', 'IMSBC', 'IRON ORE', 'C', 'Steel Products', 'Bulk', false, 'Dry Bulk', null),
    ('Iron Oxide', 'IMSBC', 'IRON OXIDE', 'C', 'Chemicals & Industrial', 'Bulk', false, 'Dry Bulk', null),
    ('Limestone', 'IMSBC', 'LIMESTONE', 'C', 'Salt & Minerals', 'Bulk', false, 'Dry Bulk', null),
    ('Linseed', 'GRAIN', 'GRAIN', '-', 'Grains & Oilseeds', 'Bulk', false, 'Dry Bulk', null),
    ('Linseeds', 'GRAIN', 'GRAIN', '-', 'Grains & Oilseeds', 'Bulk', false, 'Dry Bulk', null),
    ('Logs', 'CSS', 'CSS-11', '-', 'Wood & Forest Products', 'Units', false, 'Break Bulk', null),
    ('Maize', 'GRAIN', 'GRAIN', '-', 'Grains & Oilseeds', 'Bulk', false, 'Dry Bulk', null),
    ('Map', 'IMSBC', 'AMMONIUM PHOSPHATE', 'C', 'Fertilisers', 'Bulk', false, 'Dry Bulk', null),
    ('Marble Blocks', 'CSS', 'CSS-05', '-', 'Salt & Minerals', 'Units', false, 'Break Bulk', null),
    ('Metcoke', 'IMSBC', 'COKE', 'C', 'Coal & Carbon', 'Bulk', false, 'Dry Bulk', null),
    ('Minerals', 'IMSBC', 'MINERAL CONCENTRATES', 'C', 'Salt & Minerals', 'Unverified', false, 'Dry Bulk', 'group: default'),
    ('Oats', 'GRAIN', 'GRAIN', '-', 'Grains & Oilseeds', 'Bulk', false, 'Dry Bulk', null),
    ('Olive Cake', 'IMSBC', 'SEED CAKE', 'B', 'Olive Products', 'Bulk', false, 'Dry Bulk', null),
    ('Olive Pits', 'IMSBC', 'SEED CAKE', 'B', 'Olive Products', 'Unverified', false, 'Dry Bulk', null),
    ('Olive Pomace', 'IMSBC', 'SEED CAKE', 'B', 'Olive Products', 'Bulk', false, 'Dry Bulk', null),
    ('Olive Pulp', 'IMSBC', 'SEED CAKE', 'B', 'Olive Products', 'Bulk', false, 'Dry Bulk', null),
    ('Peas', 'GRAIN', 'GRAIN', '-', 'Grains & Oilseeds', 'Bulk', false, 'Dry Bulk', null),
    ('Perlite', 'IMSBC', 'PERLITE ROCK', 'C', 'Salt & Minerals', 'Bulk', false, 'Dry Bulk', null),
    ('Petcoke', 'IMSBC', 'PETROLEUM COKE', 'B', 'Coal & Carbon', 'Bulk', false, 'Dry Bulk', null),
    ('Pig Iron', 'IMSBC', 'PIG IRON', 'C', 'Steel Products', 'Bulk', false, 'Dry Bulk', null),
    ('Potash', 'IMSBC', 'POTASH', 'C', 'Fertilisers', 'Bulk', false, 'Dry Bulk', null),
    ('Rapeseed Meal', 'IMSBC', 'SEED CAKE', 'B', 'Grains & Oilseeds', 'Bulk', false, 'Dry Bulk', null),
    ('Rice', 'GRAIN', 'GRAIN', '-', 'Grains & Oilseeds', 'Unverified', false, 'Dry Bulk', null),
    ('Rock Phosphate', 'IMSBC', 'PHOSPHATE ROCK', 'C', 'Salt & Minerals', 'Bulk', false, 'Dry Bulk', null),
    ('Rye', 'GRAIN', 'GRAIN', '-', 'Grains & Oilseeds', 'Bulk', false, 'Dry Bulk', null),
    ('Salt', 'IMSBC', 'SALT', 'C', 'Salt & Minerals', 'Unverified', false, 'Dry Bulk', null),
    ('Salt + Rice', 'MULTI-PARCEL', 'MULTI', '-', 'Multi-parcel', 'Unverified', false, 'Break Bulk', null),
    ('Scrap', 'CSS', 'CSS-09', '-', 'Steel Products', 'Bulk', true, 'Dry Bulk', null),
    ('Silica Sand', 'IMSBC', 'SAND', 'C', 'Salt & Minerals', 'Bulk', false, 'Dry Bulk', null),
    ('Slag', 'CSS', 'CSS-10', '-', 'Steel Products', 'Bulk', true, 'Dry Bulk', null),
    ('Softwood Pulp', 'CSS', 'CSS-12', '-', 'Chemicals & Industrial', 'Units', false, 'Break Bulk', null),
    ('Sorghum', 'GRAIN', 'GRAIN', '-', 'Grains & Oilseeds', 'Bulk', false, 'Dry Bulk', null),
    ('Soybean Meal', 'IMSBC', 'SEED CAKE', 'B', 'Grains & Oilseeds', 'Bulk', false, 'Dry Bulk', null),
    ('Soybeans', 'GRAIN', 'GRAIN', '-', 'Grains & Oilseeds', 'Bulk', false, 'Dry Bulk', null),
    ('Steel Bars', 'CSS', 'CSS-07', '-', 'Steel Products', 'Units', false, 'Break Bulk', null),
    ('Steel Billets', 'CSS', 'CSS-07', '-', 'Steel Products', 'Units', false, 'Break Bulk', null),
    ('Steel Coils', 'CSS', 'CSS-06', '-', 'Steel Products', 'Coils', false, 'Break Bulk', null),
    ('Steel Products', 'CSS', 'CSS-07', '-', 'Steel Products', 'Units', false, 'Break Bulk', null),
    ('Steel Rebars', 'CSS', 'CSS-07', '-', 'Steel Products', 'Units', false, 'Break Bulk', null),
    ('Steel Wire Rod + Debars', 'MULTI-PARCEL', 'MULTI', '-', 'Multi-parcel', 'Unverified', false, 'Break Bulk', null),
    ('Sugar', 'CSS', 'CSS-12', '-', 'General & Bagged Cargo', 'Unverified', false, 'Break Bulk', null),
    ('Sugar + Rice', 'MULTI-PARCEL', 'MULTI', '-', 'Multi-parcel', 'Unverified', false, 'Break Bulk', null),
    ('Sulphate', 'IMSBC', 'AMMONIUM SULPHATE', 'C', 'Salt & Minerals', 'Bulk', false, 'Dry Bulk', null),
    ('Sunflower Bagasse Pellets', 'IMSBC', 'SEED CAKE', 'B', 'Grains & Oilseeds', 'Bulk', false, 'Dry Bulk', null),
    ('Sunflower Meal', 'IMSBC', 'SEED CAKE', 'B', 'Grains & Oilseeds', 'Bulk', false, 'Dry Bulk', null),
    ('Sunflower Meal Pellets', 'IMSBC', 'SEED CAKE', 'B', 'Grains & Oilseeds', 'Bulk', false, 'Dry Bulk', null),
    ('Sunflower Seeds', 'GRAIN', 'GRAIN', '-', 'Grains & Oilseeds', 'Bulk', false, 'Dry Bulk', null),
    ('Urea', 'IMSBC', 'UREA', 'C', 'Fertilisers', 'Bulk', false, 'Dry Bulk', null),
    ('Wheat', 'GRAIN', 'GRAIN', '-', 'Grains & Oilseeds', 'Bulk', false, 'Dry Bulk', null),
    ('Wheat Bran', 'IMSBC', 'SEED CAKE', 'B', 'Grains & Oilseeds', 'Bulk', false, 'Dry Bulk', null),
    ('Wheat Bran Pellets', 'IMSBC', 'SEED CAKE', 'B', 'Grains & Oilseeds', 'Bulk', false, 'Dry Bulk', null),
    ('Wheat Flour', 'CSS', 'CSS-12', '-', 'Grains & Oilseeds', 'Unverified', false, 'Break Bulk', null),
    ('White Cement', 'IMSBC', 'CEMENT', 'C', 'Cement & Clinker', 'Bulk', false, 'Dry Bulk', null),
    ('White Clinker', 'IMSBC', 'CEMENT CLINKERS', 'C', 'Cement & Clinker', 'Unverified', false, 'Dry Bulk', null),
    ('Wire Rod In Coils', 'CSS', 'CSS-06', '-', 'Steel Products', 'Coils', false, 'Break Bulk', null),
    ('Alumina', 'IMSBC', 'ALUMINA', 'C', 'Salt & Minerals', 'Bulk', false, 'Dry Bulk', null),
    ('Ammonium Nitrate', 'IMSBC', 'AMMONIUM NITRATE BASED FERTILIZER UN 2067', 'B', 'Fertilisers', 'Unverified', false, 'Dry Bulk', null),
    ('Anthracite', 'IMSBC', 'COAL', 'A and B', 'Coal & Carbon', 'Bulk', false, 'Dry Bulk', null),
    ('Bagged Cargo + Drums', 'MULTI-PARCEL', 'MULTI', '-', 'Multi-parcel', 'Unverified', false, 'Break Bulk', null),
    ('Barite', 'IMSBC', 'BARYTES', 'C', 'Salt & Minerals', 'Bulk', false, 'Dry Bulk', null),
    ('Bitumen', 'CSS', 'CSS-12', '-', 'Chemicals & Industrial', 'Unverified', false, 'Break Bulk', null),
    ('Boron Products', 'IMSBC', 'BORAX (PENTAHYDRATE CRUDE)', 'C', 'Salt & Minerals', 'Unverified', false, 'Dry Bulk', null),
    ('Brucite', 'IMSBC', 'MINERAL CONCENTRATES', 'C', 'Salt & Minerals', 'Bulk', false, 'Dry Bulk', 'group: default'),
    ('Calcite', 'IMSBC', 'LIMESTONE', 'C', 'Salt & Minerals', 'Unverified', false, 'Dry Bulk', null),
    ('Calcium Chloride', 'CSS', 'CSS-12', '-', 'Chemicals & Industrial', 'Unverified', false, 'Break Bulk', null),
    ('Calcium Phosphate', 'CSS', 'CSS-12', '-', 'Salt & Minerals', 'Unverified', false, 'Break Bulk', null),
    ('Carbonate', 'CSS', 'CSS-10', '-', 'Chemicals & Industrial', 'Unverified', false, 'Break Bulk', null),
    ('Clay', 'IMSBC', 'CLAY', 'C', 'Salt & Minerals', 'Bulk', false, 'Dry Bulk', null),
    ('Coal Tar Pitch', 'IMSBC', 'COAL TAR PITCH', 'B', 'Coal & Carbon', 'Unverified', false, 'Dry Bulk', null),
    ('Corn Germ', 'IMSBC', 'SEED CAKE', 'B', 'Grains & Oilseeds', 'Bulk', false, 'Dry Bulk', null),
    ('Feldspar', 'IMSBC', 'FELSPAR LUMP', 'C', 'Salt & Minerals', 'Bulk', false, 'Dry Bulk', null),
    ('Ferro Alloys', 'IMSBC', 'FERROSILICON', 'B', 'Steel Products', 'Unverified', false, 'Dry Bulk', null),
    ('Fly Ash', 'IMSBC', 'FLY ASH, DRY', 'C', 'Chemicals & Industrial', 'Unverified', false, 'Dry Bulk', null),
    ('Glass', 'IMSBC', 'GLASS CULLET', 'C', 'Chemicals & Industrial', 'Unverified', false, 'Dry Bulk', null),
    ('Gypsum', 'IMSBC', 'GYPSUM', 'C', 'Chemicals & Industrial', 'Unverified', false, 'Dry Bulk', null),
    ('Gypsum Board', 'CSS', 'CSS-12', '-', 'Wood & Forest Products', 'Units', false, 'Break Bulk', null),
    ('Iron Ore Pellets', 'IMSBC', 'IRON ORE PELLETS', 'C', 'Steel Products', 'Bulk', false, 'Dry Bulk', null),
    ('Kaolin', 'IMSBC', 'CLAY', 'C', 'Salt & Minerals', 'Unverified', false, 'Dry Bulk', null),
    ('Lentils', 'GRAIN', 'GRAIN', '-', 'Grains & Oilseeds', 'Bulk', false, 'Dry Bulk', null),
    ('Magnesite', 'CSS', 'CSS-10', '-', 'Salt & Minerals', 'Unverified', false, 'Break Bulk', null),
    ('Manganese Ore', 'IMSBC', 'MANGANESE ORE', 'C', 'Salt & Minerals', 'Bulk', false, 'Dry Bulk', null),
    ('Marble Blocks + Deck Cargo', 'MULTI-PARCEL', 'MULTI', '-', 'Multi-parcel', 'Unverified', false, 'Break Bulk', null),
    ('Marble Chips', 'IMSBC', 'STONE CHIPPINGS', 'C', 'Salt & Minerals', 'Unverified', false, 'Dry Bulk', null),
    ('Olive Biomass', 'IMSBC', 'SEED CAKE', 'B', 'Olive Products', 'Bulk', false, 'Dry Bulk', null),
    ('Phosphate', 'IMSBC', 'PHOSPHATE ROCK', 'C', 'Salt & Minerals', 'Unverified', false, 'Dry Bulk', null),
    ('Plywood', 'CSS', 'CSS-12', '-', 'Wood & Forest Products', 'Unverified', false, 'Break Bulk', null),
    ('Pumice', 'IMSBC', 'PUMICE', 'C', 'Salt & Minerals', 'Bulk', false, 'Dry Bulk', null),
    ('Rapeseeds', 'GRAIN', 'GRAIN', '-', 'Grains & Oilseeds', 'Bulk', false, 'Dry Bulk', null),
    ('Raw Materials', 'CSS', 'CSS-12', '-', 'Salt & Minerals', 'Unverified', false, 'Break Bulk', null),
    ('Salt + Gypsum', 'MULTI-PARCEL', 'MULTI', '-', 'Multi-parcel', 'Unverified', false, 'Break Bulk', null),
    ('Soda Ash', 'IMSBC', 'SODA ASH', 'C', 'Chemicals & Industrial', 'Bulk', false, 'Dry Bulk', null),
    ('Sodium Sulphate', 'CSS', 'CSS-10', '-', 'Fertilisers', 'Unverified', false, 'Break Bulk', null),
    ('Steel Pipes', 'CSS', 'CSS-07', '-', 'Steel Products', 'Units', false, 'Break Bulk', null),
    ('Sulphur', 'IMSBC', 'SULPHUR UN 1350 (CRUSHED LUMP AND COARSE GRAINED)', 'B', 'Fertilisers', 'Unverified', false, 'Dry Bulk', null),
    ('Vehicles', 'CSS', 'CSS-04', '-', 'General & Bagged Cargo', 'Units', false, 'Break Bulk', null),
    ('Wheat / Barley (chopt)', 'GRAIN', 'GRAIN', '-', 'Grains & Oilseeds', 'Bulk', false, 'Dry Bulk', null),
    ('Wheat / Corn (chopt)', 'GRAIN', 'GRAIN', '-', 'Grains & Oilseeds', 'Bulk', false, 'Dry Bulk', null),
    ('PET Resin', 'CSS', 'CSS-10', '-', 'Salt & Minerals', 'Unverified', false, 'Break Bulk', null),
    ('Ammonium Sulphate', 'IMSBC', 'AMMONIUM SULPHATE', 'C', 'Fertilisers', 'Bulk', false, 'Dry Bulk', null),
    ('Fluorspar', 'IMSBC', 'FLUORSPAR', 'C', 'Salt & Minerals', 'Bulk', false, 'Dry Bulk', null),
    ('Stone Boulders', 'IMSBC', 'STONE CHIPPINGS', 'C', 'Salt & Minerals', 'Bulk', false, 'Dry Bulk', null),
    ('Construction Materials', 'CSS', 'CSS-12', '-', 'General & Bagged Cargo', 'Units', false, 'Break Bulk', null),
    ('Construction Machinery', 'CSS', 'CSS-04', '-', 'General & Bagged Cargo', 'Units', false, 'Break Bulk', null),
    ('MDF Boards', 'CSS', 'CSS-12', '-', 'Wood & Forest Products', 'Unverified', false, 'Break Bulk', null),
    ('Project Cargo', 'CSS', 'CSS-05', '-', 'General & Bagged Cargo', 'Units', false, 'Break Bulk', null),
    ('Sugar + Cement', 'MULTI-PARCEL', 'MULTI', '-', 'Multi-parcel', 'Unverified', false, 'Dry Bulk', null),
    ('Lentils + Foodstuffs', 'MULTI-PARCEL', 'MULTI', '-', 'Multi-parcel', 'Unverified', false, 'Dry Bulk', null),
    ('Salt + Construction Materials', 'MULTI-PARCEL', 'MULTI', '-', 'Multi-parcel', 'Unverified', false, 'Dry Bulk', null),
    ('General Cargo', 'CSS', 'CSS-12', '-', 'General & Bagged Cargo', 'Units', false, 'Break Bulk', null),
    ('Steel Sheets', 'CSS', 'CSS-07', '-', 'Steel Products', 'Units', false, 'Break Bulk', null),
    ('Granite Blocks', 'CSS', 'CSS-05', '-', 'Salt & Minerals', 'Units', false, 'Break Bulk', null),
    ('Steel Slabs', 'CSS', 'CSS-07', '-', 'Steel Products', 'Units', false, 'Break Bulk', null),
    ('Steel Plates', 'CSS', 'CSS-07', '-', 'Steel Products', 'Units', false, 'Break Bulk', null),
    ('Chipboards', 'CSS', 'CSS-12', '-', 'Wood & Forest Products', 'Units', false, 'Break Bulk', null),
    ('Shredded Tyres', 'CSS', 'CSS-12', '-', 'Chemicals & Industrial', 'Units', false, 'Break Bulk', null),
    ('Mixed BB', 'CSS', 'CSS-12', '-', 'Salt & Minerals', 'Unverified', false, 'Break Bulk', null),
    ('Steel Debars', 'CSS', 'CSS-07', '-', 'Steel Products', 'Units', false, 'Break Bulk', null),
    ('DBIC', 'CSS', 'CSS-06', '-', 'Steel Products', 'Coils', false, 'Break Bulk', null)
  ;

  -- Where the two sides named one commodity differently, the PLATFORM's name survives (owner ruling, 24 Nov
  -- 2026: "the platform names are more expressive") and takes the vault's classification; the vault's name
  -- becomes an alias in step 2. "Maize" is the same commodity as "Corn (Maize)" and is folded into it.
  -- Two platform names do NOT survive, by the same ruling: "Ammonium Nitrate BB" (packing inside the name) and
  -- "Sunflower Meal (SFS)" (SFS means Sunflower Seeds) — the plain names do.
  delete from _ref where name = 'Maize';
  update _ref r set name = v.platform_name
    from (values ('Corn', 'Corn (Maize)'), ('Scrap', 'Steel Scrap'), ('Urea', 'Fertiliser (Urea)'),
                 ('Ddgs', 'DDGS'), ('Gbfs', 'GBFS'), ('Wire Rod In Coils', 'Wire Rod in Coils')) as v(vault_name, platform_name)
   where r.name = v.vault_name;

  -- 0 · before-images
  insert into public.classification_sync_audit (sync_label, kind, key, before)
    select v_label, 'commodity_before', c.id::text, to_jsonb(c) from public.commodities c;
  insert into public.classification_sync_audit (sync_label, kind, key, before)
    select v_label, 'market_name_before', m.market_name, to_jsonb(m) from public.market_names m;

  -- 1a · names both sides have
  update public.commodities c
     set regime          = r.regime::public.cargo_regime_enum,
         official_code   = r.code,
         hazard_group    = r.hazard_group,
         hazard_class    = case r.hazard_group when 'A' then 'A' when 'B' then 'B' when 'C' then 'C' when 'A and B' then 'A' else null end,
         imsbc_category  = (case r.hazard_group when 'A' then 'Cat_A' when 'A and B' then 'Cat_A' when 'B' then 'Cat_B' when 'C' then 'Cat_C' else 'Non_DG' end)::public.imsbc_category_enum,
         family          = r.family,
         category_label  = r.family,
         default_packing = r.default_packing,
         dry_css         = r.dry_css,
         cargo_type      = r.cargo_type::public.cargo_type_enum,
         is_grain        = (r.regime = 'GRAIN'),
         is_dg           = coalesce(c.is_dg, false) or coalesce(r.code ~ 'UN \d{4}', false),
         ref_note        = r.note,
         merged_into     = null,
         is_active       = true
    from _ref r
   where c.canonical_name = r.name;

  -- 1b · names the platform lacked
  with ins as (
    insert into public.commodities
      (canonical_name, cargo_type, imsbc_category, is_dg, is_grain, regime, official_code, hazard_group, hazard_class,
       family, category_label, default_packing, dry_css, ref_note, is_active)
    select r.name, r.cargo_type::public.cargo_type_enum,
           (case r.hazard_group when 'A' then 'Cat_A' when 'A and B' then 'Cat_A' when 'B' then 'Cat_B' when 'C' then 'Cat_C' else 'Non_DG' end)::public.imsbc_category_enum,
           coalesce(r.code ~ 'UN \d{4}', false), (r.regime = 'GRAIN'), r.regime::public.cargo_regime_enum, r.code, r.hazard_group,
           case r.hazard_group when 'A' then 'A' when 'B' then 'B' when 'C' then 'C' when 'A and B' then 'A' else null end,
           r.family, r.family, r.default_packing, r.dry_css, r.note, true
      from _ref r
     where not exists (select 1 from public.commodities c where c.canonical_name = r.name)
    returning id
  )
  insert into public.classification_sync_audit (sync_label, kind, key, before)
    select v_label, 'commodity_inserted', id::text, null from ins;

  -- 2 · two names for one commodity become one (rulings of 24 Nov 2026). The name on the right survives.
  create temporary table _merge (old_name text primary key, master_name text not null) on commit drop;
  insert into _merge (old_name, master_name) values
    ('Corn', 'Corn (Maize)'), ('Maize', 'Corn (Maize)'), ('Scrap', 'Steel Scrap'), ('Urea', 'Fertiliser (Urea)'),
    ('Ddgs', 'DDGS'), ('Gbfs', 'GBFS'), ('Wire Rod In Coils', 'Wire Rod in Coils'),
    ('Ammonium Nitrate BB', 'Ammonium Nitrate'), ('Sunflower Meal (SFS)', 'Sunflower Meal');

  update public.commodities o
     set merged_into = m.id, is_active = false,
         ref_note = 'merged into ' || m.canonical_name || ' (vault sync 24 Nov 2026)'
    from _merge g join public.commodities m on m.canonical_name = g.master_name
   where o.canonical_name = g.old_name and o.id <> m.id;

  -- the old name and its aliases become aliases of the master — except an alias that is itself a live name
  update public.commodities m
     set display_aliases = (
           select coalesce(array_agg(distinct a order by a), '{}')
             from unnest(coalesce(m.display_aliases, '{}') || array[o.canonical_name] || coalesce(o.display_aliases, '{}')) a
            where btrim(a) <> '' and lower(a) <> lower(m.canonical_name)
              and not exists (select 1 from public.commodities x
                               where x.id <> m.id and x.is_active and lower(x.canonical_name) = lower(a)))
    from _merge g join public.commodities o on o.canonical_name = g.old_name
   where m.canonical_name = g.master_name and o.merged_into = m.id;

  -- The name that did not survive is an alias of the one that did WHETHER OR NOT the platform had a row for
  -- it. A database that never held "Corn" or "Scrap" (a rebuild from the repository, an older restore) would
  -- otherwise not know the vault's own names at all — found on 25 Nov 2026 by running the resolver suite on a
  -- database with a different catalogue.
  update public.commodities m
     set display_aliases = (
           select coalesce(array_agg(distinct a order by a), '{}')
             from unnest(coalesce(m.display_aliases, '{}') || g.names) a
            where btrim(a) <> '' and lower(a) <> lower(m.canonical_name))
    from (select master_name, array_agg(old_name) as names from _merge group by master_name) g
   where m.canonical_name = g.master_name;

  -- 3 · platform-only names nothing uses are retired (kept as rows, so the DOWN can bring them back)
  update public.commodities c
     set is_active = false,
         ref_note = coalesce(c.ref_note, 'not in the vault sync of 24 Nov 2026 — retired, no listing used it')
   where c.is_active and c.merged_into is null
     and not exists (select 1 from _ref r where r.name = c.canonical_name)
     and not exists (select 1 from public.cargo_listings l where l.commodity_id = c.id);
  update public.commodities c
     set ref_note = coalesce(c.ref_note, 'not in the vault sync of 24 Nov 2026 — kept because listings use it; classify it in Admin → Commodities')
   where c.is_active and not exists (select 1 from _ref r where r.name = c.canonical_name);

  -- 4 · aliases the contract names. "sfs" is Sunflower Seeds (grain), not Sunflower Meal (seed cake): the old
  --     alias sent every "sfs" cargo to the wrong regime. A generic "fertilizer" is Fertilisers, not Urea.
  update public.commodities set display_aliases = array(select a from unnest(coalesce(display_aliases, '{}')) a where lower(a) not in ('sfs', 'sunflower'))
   where canonical_name = 'Sunflower Meal';
  update public.commodities set display_aliases = array(select a from unnest(coalesce(display_aliases, '{}')) a where lower(a) not in ('fertilizer', 'fertilizers', 'fertiliser'))
   where canonical_name = 'Fertiliser (Urea)';
  update public.commodities c
     set display_aliases = (select coalesce(array_agg(distinct a order by a), '{}') from unnest(coalesce(c.display_aliases, '{}') || v.aliases) a)
    from (values ('Sunflower Seeds', array['sfs', 'SFS']), ('Minerals', array['mins']),
                 ('Fertilisers', array['ferts', 'Fertilizer', 'Fertilizers', 'Fertiliser']),
                 ('Steel Debars', array['debars'])) as v(name, aliases)
   where c.canonical_name = v.name;

  -- 5 · market_names: the same names, cleaned (the DQ rules and the Ledger's classifier still read it). A
  --     merged name stays resolvable there: it gets the classification of the name it was merged into.
  create temporary table _mn on commit drop as
    select r.name, r.regime, r.code, r.hazard_group, r.note from _ref r
    union all
    select g.old_name, r.regime, r.code, r.hazard_group, 'alias of ' || g.master_name
      from _merge g join _ref r on r.name = g.master_name;
  insert into public.classification_sync_audit (sync_label, kind, key, before)
    select v_label, 'market_name_inserted', n.name, null from _mn n
     where not exists (select 1 from public.market_names m where m.market_name = n.name);
  insert into public.market_names as m (market_name, regime, code, group_or_cat, note)
    select n.name, n.regime::public.cargo_regime_enum, n.code, n.hazard_group, n.note from _mn n
  on conflict (market_name) do update
    set regime = excluded.regime, code = excluded.code, group_or_cat = excluded.group_or_cat,
        note = coalesce(excluded.note, m.note);

  select count(*) into v_n from _ref;
  insert into public.classification_ref_versions (label, source, source_sha1, name_count, note, created_by)
  values (v_label, 'ArabShipBroker_UNIFIED_CargoMap_24Nov2026.xlsx · 05_CLASS_MARKET_NAME', 'a99b99c664bc33e6907fc7ee4a6d2a8a26c4a188', v_n,
          'One-time sync from the vault. From this version on the platform is the source of the classification rules (owner ruling, 24 Nov 2026).', 'migration 20261124120000');
  raise notice 'classification reference: % names synced as version %', v_n, public.fn_classification_ref_version();
end
$sync$;

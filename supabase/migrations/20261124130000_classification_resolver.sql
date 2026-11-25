-- ════════════════════════════════════════════════════════════════════════
-- Classification contract · ONE resolver for every write of a cargo listing (24 Nov 2026)
--
-- Before this, three things classified a cargo and none applied the packing rule: the mail sync asked the model
-- for cargo type and regime; the Ledger form called fn_classify_commodity (name only, with a "nearest BCSN"
-- guess); the legacy form copied the catalogue. A listing stored a cargo type and a grain flag — no regime, no
-- code, no hazard group, and for 93 % of rows no packing.
--
--   fn_packing_from_evidence(text)      T2  how the message states packing → one of the 8 packing forms
--   fn_resolve_cargo_class(id, name, packing evidence, current cargo type) → jsonb
--        T1  the commodity: by id, else by name, else by alias; a merged name resolves to its master.
--            No match → UNMAPPED and NOTHING is guessed (no nearest name).
--        T2  packing: stated → the phrase table; silent → the commodity's default; else 'Unverified'.
--            Silent, but the source says Break Bulk for a bulk commodity → packed in an unknown form:
--            'Unverified' under CSS-12, the stated cargo type kept and flagged VERIFY_PACKING (owner ruling,
--            25 Nov 2026 — the vault files its own Unverified rows the same way).
--        T3  regime + code + hazard group from the commodity, then PACKING OVERRIDES THE BASE:
--              Big Bags      on a GRAIN/IMSBC base → CSS / CSS-10
--              Bags, Pallets on a GRAIN/IMSBC base → CSS / CSS-12
--              Coils                               → CSS / CSS-06
--            Hazard group only under IMSBC; '-' otherwise.
--        T4  cargo type is DERIVED: GRAIN, IMSBC → Dry Bulk; CSS → Break Bulk, except a dry_css commodity
--            (Steel Scrap, Slag, GBFS) carried in bulk → Dry Bulk; MULTI-PARCEL keeps the stored type (the
--            dominant parcel is not knowable from the name) and is flagged.
--        T5  family from the commodity; none → flagged, never a catch-all.
--   fn_resolve_cargo_class_batch(jsonb)  the same for a batch — Data Sync staging shows the resolved values in
--                                        Review before anything is committed.
--   trg_cl_q_classify on cargo_listings  BEFORE INSERT/UPDATE, after the port autofill and before the route and
--        data-quality gates. It ENFORCES (owner ruling 24 Nov 2026: switch at once): on a matched commodity it
--        sets commodity_id, the master name, cargo_type, is_grain_cargo, css_category and commodity_category,
--        and always fills packing, asb_regime, asb_code, hazard_group, resolve_flags and ref_version. An
--        unmatched name keeps what it had and carries the UNMAPPED flag.
--   One-time re-resolve of every stored listing, with a before-image per listing in
--        classification_sync_audit (label 'listings-20261124') so the DOWN restores them exactly. It also
--        relinks the listings of the names merged by 20261124120000. Matches are refreshed for the listings
--        whose cargo type or grain flag changed.
--
-- Needs 20261124110000 and 20261124120000. Idempotent. Plain SQL.
-- DOWN: supabase/rollback/20261124130000_classification_resolver_down.sql
-- ════════════════════════════════════════════════════════════════════════
set local lock_timeout = '5s';

-- ── 1 · what a listing now stores ───────────────────────────────────────────
alter table public.cargo_listings
  add column if not exists packing       text references public.packing_forms(name) on update cascade,
  add column if not exists asb_regime    public.cargo_regime_enum,
  add column if not exists asb_code      text,
  add column if not exists hazard_group  text,
  add column if not exists resolve_flags text[] not null default '{}',
  add column if not exists ref_version   integer;

comment on column public.cargo_listings.packing       is 'Packing form (contract T2): Bulk, Big Bags, Bags, Pallets, Boxes, Coils, Units or Unverified. Derived by fn_resolve_cargo_class from packaging_type (the evidence as written) or the commodity''s default.';
comment on column public.cargo_listings.asb_regime    is 'Carriage regime (contract T3): GRAIN, IMSBC, CSS or MULTI-PARCEL — after the packing override. Null = the commodity is not in the catalogue (UNMAPPED).';
comment on column public.cargo_listings.asb_code      is 'The code under the regime: GRAIN, an IMSBC shipping name, CSS-01…12, or MULTI.';
comment on column public.cargo_listings.hazard_group  is 'IMSBC group A / B / C / "A and B"; "-" for every other regime.';
comment on column public.cargo_listings.resolve_flags is 'What the resolver could not settle: UNMAPPED, PACKING_UNVERIFIED, VERIFY, NO_FAMILY, NO_GROUP, MULTI_PARCEL.';
comment on column public.cargo_listings.ref_version   is 'classification_ref_versions.version the listing was resolved under.';

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'cargo_listings_hazard_group_check') then
    alter table public.cargo_listings add constraint cargo_listings_hazard_group_check
      check (hazard_group is null or hazard_group in ('A', 'B', 'C', 'A and B', '-'));
  end if;
end $$;

-- ── 2 · T2: packing from the evidence ───────────────────────────────────────
-- Whole-word match after reducing both sides to letters and digits, longest phrase first: "in BB" → Big Bags,
-- "50 kg bags" → Bags, "Break-bulk" → Unverified (it must not match "bulk"). Null when nothing matches.
create or replace function public.fn_packing_from_evidence(p_evidence text)
 returns text language sql stable set search_path to ''
as $$
  with e as (
    select ' ' || btrim(regexp_replace(lower(coalesce(p_evidence, '')), '[^a-z0-9]+', ' ', 'g')) || ' ' as t
  )
  select p.packing
    from public.packing_phrases p, e
   where e.t <> '  '
     and position(' ' || btrim(regexp_replace(p.phrase, '[^a-z0-9]+', ' ', 'g')) || ' ' in e.t) > 0
   order by length(p.phrase) desc, p.phrase
   limit 1
$$;
comment on function public.fn_packing_from_evidence(text) is 'Contract T2: the packing form a piece of text states, by whole-word lookup in packing_phrases (longest phrase first). Null when it states none.';
revoke all on function public.fn_packing_from_evidence(text) from public, anon;
grant execute on function public.fn_packing_from_evidence(text) to authenticated, service_role;

-- ── 3 · the resolver ────────────────────────────────────────────────────────
create or replace function public.fn_resolve_cargo_class(
  p_commodity_id       uuid,
  p_commodity_name     text,
  p_packing_evidence   text,
  p_current_cargo_type text default null
)
 returns jsonb language plpgsql stable set search_path to ''
as $function$
declare
  c         public.commodities%rowtype;
  v_name    text := btrim(coalesce(p_commodity_name, ''));
  v_hops    integer := 0;
  v_packing text;
  v_packed  boolean := false;   -- packed in a form nothing states (see T2)
  v_regime  text;
  v_code    text;
  v_group   text;
  v_type    text;
  v_flags   text[] := '{}';
  v_version integer := public.fn_classification_ref_version();
begin
  -- T1 · commodity identity: id, else exact name, else alias. Never the nearest name.
  if p_commodity_id is not null then
    select * into c from public.commodities x where x.id = p_commodity_id;
  end if;
  if c.id is null and v_name <> '' then
    select * into c from public.commodities x
     where lower(x.canonical_name) = lower(v_name)
     order by x.is_active desc, (x.canonical_name = v_name) desc, x.canonical_name
     limit 1;
    if c.id is null then
      select * into c from public.commodities x
       where x.is_active
         and exists (select 1 from unnest(coalesce(x.display_aliases, '{}')) a where lower(btrim(a)) = lower(v_name))
       order by x.canonical_name
       limit 1;
    end if;
  end if;
  -- a merged name resolves to the commodity it was merged into
  while c.id is not null and c.merged_into is not null and v_hops < 5 loop
    select * into c from public.commodities x where x.id = c.merged_into;
    v_hops := v_hops + 1;
  end loop;

  -- T2 · packing: what the evidence states, else what the name itself states ("Cement Bb", "Steel Coils")
  v_packing := coalesce(public.fn_packing_from_evidence(p_packing_evidence), public.fn_packing_from_evidence(v_name));

  if c.id is null or c.regime is null or c.regime::text = 'UNMAPPED' then
    -- abstention beats a guess: nothing is classified, the row carries the flag
    return jsonb_build_object(
      'matched', false, 'commodity_id', c.id, 'master_name', c.canonical_name,
      'packing', coalesce(v_packing, 'Unverified'), 'regime', null, 'code', null, 'hazard_group', null,
      'cargo_type', null, 'family', null, 'is_grain', null, 'css_category', null,
      'flags', to_jsonb(array['UNMAPPED']), 'ref_version', v_version);
  end if;

  -- Nothing states the packing. If the source nevertheless says BREAK BULK for a commodity that is otherwise
  -- bulk, the cargo IS packed — only the form is unknown: it is 'Unverified', never the bulk default, and it
  -- keeps its stated cargo type under CSS-12 (unit load, form unverified), flagged for someone to confirm.
  -- That is how the vault files its own Unverified rows, and it is the owner's ruling of 25 Nov 2026 ("keep
  -- the stated cargo type"): the table lookup cannot decide here, so nothing is flipped on a guess.
  v_regime := c.regime::text;
  if v_packing is null and p_current_cargo_type = 'Break Bulk' and (v_regime in ('IMSBC', 'GRAIN') or c.dry_css) then
    v_packing := 'Unverified';
    v_packed  := true;
    v_flags   := array_append(v_flags, 'VERIFY_PACKING');
  end if;
  v_packing := coalesce(v_packing, c.default_packing, 'Unverified');
  if v_packing = 'Unverified' then v_flags := array_append(v_flags, 'PACKING_UNVERIFIED'); end if;

  -- T3 · regime and code: the commodity's base, then packing overrides it
  v_code   := c.official_code;
  v_group  := coalesce(c.hazard_group, '-');
  if v_regime in ('IMSBC', 'GRAIN') and v_packing = 'Big Bags' then
    v_regime := 'CSS'; v_code := 'CSS-10';
  elsif v_regime in ('IMSBC', 'GRAIN') and (v_packing in ('Bags', 'Pallets') or v_packed) then
    v_regime := 'CSS'; v_code := 'CSS-12';
  elsif v_packing = 'Coils' and v_regime <> 'MULTI-PARCEL' then
    v_regime := 'CSS'; v_code := 'CSS-06';
  end if;
  if v_regime <> 'IMSBC' then
    v_group := '-';
  elsif v_group = '-' then
    v_flags := array_append(v_flags, 'NO_GROUP');
  end if;
  if v_regime = 'IMSBC' and coalesce(c.ref_note, '') ~* 'verify' then v_flags := array_append(v_flags, 'VERIFY'); end if;

  -- T4 · cargo type is derived, never taken from the source
  if v_regime in ('GRAIN', 'IMSBC') then
    v_type := 'Dry Bulk';
  elsif v_regime = 'CSS' then
    v_type := case when c.dry_css and v_packing in ('Bulk', 'Unverified') and not v_packed then 'Dry Bulk' else 'Break Bulk' end;
  else
    v_type  := coalesce(nullif(btrim(coalesce(p_current_cargo_type, '')), ''), c.cargo_type::text);
    v_code  := coalesce(v_code, 'MULTI');
    v_flags := array_append(v_flags, 'MULTI_PARCEL');
  end if;

  -- T5 · family: membership, no catch-all
  if c.family is null then v_flags := array_append(v_flags, 'NO_FAMILY'); end if;

  return jsonb_build_object(
    'matched', true, 'commodity_id', c.id, 'master_name', c.canonical_name,
    'packing', v_packing, 'regime', v_regime, 'code', v_code, 'hazard_group', v_group,
    'cargo_type', v_type, 'family', c.family, 'is_grain', (v_regime = 'GRAIN'),
    'css_category', case when v_regime = 'CSS' then v_code end,
    'flags', to_jsonb(v_flags), 'ref_version', v_version);
end;
$function$;
comment on function public.fn_resolve_cargo_class(uuid, text, text, text) is 'The classification contract''s resolver (T1–T5): commodity + packing evidence → packing, regime, code, hazard group, cargo type, family. Table lookups only; an unknown commodity returns matched = false with the UNMAPPED flag.';
revoke all on function public.fn_resolve_cargo_class(uuid, text, text, text) from public, anon, authenticated;
grant execute on function public.fn_resolve_cargo_class(uuid, text, text, text) to service_role;

create or replace function public.fn_resolve_cargo_class_batch(p_rows jsonb)
 returns jsonb language sql stable set search_path to ''
as $$
  select coalesce(jsonb_agg(
           public.fn_resolve_cargo_class(nullif(t.r->>'commodity_id', '')::uuid, t.r->>'commodity_name',
                                         t.r->>'packing_evidence', t.r->>'cargo_type')
           order by t.ord), '[]'::jsonb)
    from jsonb_array_elements(coalesce(p_rows, '[]'::jsonb)) with ordinality as t(r, ord)
$$;
comment on function public.fn_resolve_cargo_class_batch(jsonb) is 'fn_resolve_cargo_class for an array of {commodity_id, commodity_name, packing_evidence, cargo_type}; results in the same order. Used by Data Sync staging.';
revoke all on function public.fn_resolve_cargo_class_batch(jsonb) from public, anon, authenticated;
grant execute on function public.fn_resolve_cargo_class_batch(jsonb) to service_role;

-- ── 4 · the trigger: derived beats stored, on every write path ──────────────
create or replace function public.fn_cl_classify()
 returns trigger language plpgsql security definer set search_path to ''
as $function$
declare
  r jsonb;
begin
  -- an update that touches neither an input nor an output of the classification is left alone
  if tg_op = 'UPDATE'
     and new.commodity_id       is not distinct from old.commodity_id
     and new.commodity_name     is not distinct from old.commodity_name
     and new.packaging_type     is not distinct from old.packaging_type
     and new.cargo_type         is not distinct from old.cargo_type
     and new.is_grain_cargo     is not distinct from old.is_grain_cargo
     and new.css_category       is not distinct from old.css_category
     and new.commodity_category is not distinct from old.commodity_category
     and new.packing            is not distinct from old.packing
     and new.asb_regime         is not distinct from old.asb_regime
     and new.asb_code           is not distinct from old.asb_code
     and new.hazard_group       is not distinct from old.hazard_group
  then
    return new;
  end if;

  r := public.fn_resolve_cargo_class(new.commodity_id, new.commodity_name, new.packaging_type, new.cargo_type::text);
  new.packing       := r->>'packing';
  new.asb_regime    := (r->>'regime')::public.cargo_regime_enum;
  new.asb_code      := r->>'code';
  new.hazard_group  := r->>'hazard_group';
  new.resolve_flags := coalesce(array(select jsonb_array_elements_text(r->'flags')), '{}');
  new.ref_version   := (r->>'ref_version')::integer;
  if (r->>'matched')::boolean then
    new.commodity_id       := (r->>'commodity_id')::uuid;
    new.commodity_name     := r->>'master_name';
    new.cargo_type         := (r->>'cargo_type')::public.cargo_type_enum;
    new.is_grain_cargo     := (r->>'is_grain')::boolean;
    new.css_category       := r->>'css_category';
    new.commodity_category := r->>'family';
  end if;
  return new;
end;
$function$;
comment on function public.fn_cl_classify() is 'cargo_listings BEFORE INSERT/UPDATE: runs the classification resolver and stores its result. On a commodity the catalogue knows, cargo type, grain flag, CSS category and family are overwritten by what is derived (contract rule 4: derived beats stored).';
revoke all on function public.fn_cl_classify() from public, anon, authenticated;

drop trigger if exists trg_cl_q_classify on public.cargo_listings;
create trigger trg_cl_q_classify
  before insert or update on public.cargo_listings
  for each row execute function public.fn_cl_classify();

-- ── 5 · one-time re-resolve of the stored listings ──────────────────────────
do $backfill$
declare
  v_label constant text := 'listings-20261124';
  v_total integer; v_changed integer; v_unmapped integer; v_relinked integer; v_packed_from_vault integer;
  l record;
begin
  if exists (select 1 from public.classification_sync_audit where sync_label = v_label) then
    raise notice 'classification: stored listings already re-resolved (%) — skipped', v_label;
    return;
  end if;

  insert into public.classification_sync_audit (sync_label, kind, key, before)
    select v_label, 'listing_before', x.id::text,
           jsonb_build_object('commodity_id', x.commodity_id, 'commodity_name', x.commodity_name,
                              'packaging_type', x.packaging_type, 'cargo_type', x.cargo_type,
                              'is_grain_cargo', x.is_grain_cargo, 'css_category', x.css_category,
                              'commodity_category', x.commodity_category)
      from public.cargo_listings x;

  -- This is a reclassification, not a commercial change: no updated_at bump, no per-row match refresh, no
  -- contact binding. The resolver is applied directly; the triggers come back before anything else can write.
  alter table public.cargo_listings disable trigger user;

  -- The vault recorded the packing of every cargo; the platform never stored it (93 % of listings had none).
  -- A listing that shares its reference with a vault cargo takes the vault's packing where it has none of its
  -- own (owner ruling, 25 Nov 2026; references of the 24 Nov 2026 vault, 'Unverified' rows carry no evidence
  -- and are left to the rule above). ADM- copies are not touched.
  create temporary table _vault_packing (ref text primary key, packing text not null) on commit drop;
  insert into _vault_packing (ref, packing) values
    ('CM-001', 'Bulk'), ('CM-002', 'Big Bags'), ('CM-003', 'Big Bags'), ('CM-004', 'Bulk'), ('CM-005', 'Big Bags'), ('CM-006', 'Bulk'),
    ('CM-007', 'Bulk'), ('CM-008', 'Bulk'), ('CM-009', 'Coils'), ('CM-010', 'Bulk'), ('CM-011', 'Bulk'), ('CM-012', 'Bulk'),
    ('CM-013', 'Bulk'), ('CM-014', 'Units'), ('CM-015', 'Bulk'), ('CM-016', 'Bulk'), ('CM-017', 'Bulk'), ('CM-018', 'Big Bags'),
    ('CM-019', 'Bulk'), ('CM-020', 'Bulk'), ('CM-021', 'Bulk'), ('CM-022', 'Units'), ('CM-023', 'Bulk'), ('CM-024', 'Bulk'),
    ('CM-025', 'Big Bags'), ('CM-026', 'Bulk'), ('P-001', 'Bulk'), ('P-004', 'Bulk'), ('P-005', 'Bulk'), ('P-006', 'Coils'),
    ('P-008', 'Bulk'), ('P-009', 'Big Bags'), ('P-010', 'Bulk'), ('P-011', 'Bulk'), ('OUT-001', 'Bulk'), ('OUT-002', 'Bulk'),
    ('OUT-003', 'Bulk'), ('OUT-004', 'Bulk'), ('OUT-005', 'Bulk'), ('OUT-006', 'Bulk'), ('OUT-007', 'Units'), ('OUT-008', 'Bulk'),
    ('OUT-010', 'Bulk'), ('OUT-011', 'Bulk'), ('OUT-012', 'Bulk'), ('OUT-013', 'Units'), ('OUT-014', 'Bulk'), ('OUT-015', 'Bulk'),
    ('OUT-016', 'Bulk'), ('OUT-017', 'Bulk'), ('OUT-018', 'Units'), ('OUT-019', 'Bulk'), ('OUT-021', 'Bulk'), ('OUT-022', 'Bulk'),
    ('OUT-023', 'Bulk'), ('CM-027', 'Big Bags'), ('CM-028', 'Big Bags'), ('CM-029', 'Big Bags'), ('CM-030', 'Bulk'), ('CM-031', 'Bulk'),
    ('CM-032', 'Bulk'), ('CM-033', 'Bulk'), ('CM-034', 'Bulk'), ('CM-035', 'Bulk'), ('CM-036', 'Bulk'), ('CM-037', 'Bulk'),
    ('CM-038', 'Bulk'), ('CM-039', 'Units'), ('CM-040', 'Units'), ('CM-041', 'Bulk'), ('CM-042', 'Bulk'), ('CM-043', 'Bulk'),
    ('CM-044', 'Bulk'), ('CM-045', 'Big Bags'), ('CM-046', 'Bulk'), ('CM-047', 'Big Bags'), ('CM-048', 'Bulk'), ('CM-049', 'Bulk'),
    ('CM-050', 'Bulk'), ('CM-051', 'Bulk'), ('CM-052', 'Bulk'), ('CM-053', 'Units'), ('CM-054', 'Bulk'), ('CM-055', 'Bulk'),
    ('CM-056', 'Units'), ('CM-057', 'Bulk'), ('CM-058', 'Bulk'), ('CM-059', 'Big Bags'), ('CM-060', 'Coils'), ('P-013', 'Bulk'),
    ('P-014', 'Bulk'), ('P-015', 'Bulk'), ('P-016', 'Bulk'), ('P-017', 'Bulk'), ('P-018', 'Bulk'), ('P-019', 'Units'),
    ('P-020', 'Bulk'), ('P-021', 'Units'), ('P-022', 'Bulk'), ('P-023', 'Bulk'), ('P-024', 'Bulk'), ('P-025', 'Bulk'),
    ('OUT-024', 'Big Bags'), ('OUT-025', 'Bulk'), ('OUT-026', 'Bulk'), ('OUT-027', 'Bulk'), ('OUT-028', 'Bulk'), ('OUT-029', 'Bulk'),
    ('OUT-030', 'Bulk'), ('OUT-031', 'Bulk'), ('OUT-032', 'Bulk'), ('OUT-033', 'Bulk'), ('OUT-034', 'Bulk'), ('OUT-035', 'Bulk'),
    ('OUT-036', 'Bulk'), ('OUT-037', 'Units'), ('OUT-038', 'Bulk'), ('OUT-039', 'Bulk'), ('OUT-040', 'Units'), ('OUT-041', 'Bulk'),
    ('CM-061', 'Big Bags'), ('CM-062', 'Bulk'), ('CM-063', 'Bulk'), ('P-026', 'Big Bags'), ('P-028', 'Bulk'), ('P-029', 'Units'),
    ('P-030', 'Bulk'), ('OUT-042', 'Bulk'), ('CM-064', 'Units'), ('CM-065', 'Bulk'), ('CM-066', 'Bulk'), ('CM-067', 'Bulk'),
    ('CM-068', 'Bulk'), ('CM-069', 'Bulk'), ('CM-070', 'Coils'), ('CM-071', 'Coils'), ('CM-072', 'Bulk'), ('CM-073', 'Bulk'),
    ('CM-074', 'Bulk'), ('CM-075', 'Bulk'), ('P-031', 'Bulk'), ('P-032', 'Bulk'), ('P-033', 'Units'), ('P-034', 'Units'),
    ('OUT-043', 'Bulk'), ('OUT-044', 'Big Bags'), ('OUT-045', 'Bulk'), ('CM-076', 'Big Bags'), ('P-035', 'Bulk'), ('CM-077', 'Bulk'),
    ('CM-078', 'Bulk'), ('CM-079', 'Bulk'), ('CM-080', 'Bulk'), ('P-036', 'Units'), ('CM-081', 'Units'), ('OUT-046', 'Units'),
    ('CM-082', 'Bulk'), ('CM-083', 'Bulk'), ('CM-084', 'Units'), ('CM-085', 'Bulk'), ('P-037', 'Big Bags'), ('CM-086', 'Bulk'),
    ('CM-087', 'Big Bags'), ('CM-088', 'Bulk'), ('OUT-047', 'Bags'), ('CM-089', 'Bulk'), ('CM-090', 'Bulk'), ('CM-091', 'Bulk'),
    ('CM-092', 'Bulk'), ('CM-093', 'Units'), ('P-038', 'Units'), ('P-039', 'Units'), ('CM-094', 'Bulk'), ('CM-095', 'Bulk'),
    ('CM-096', 'Bulk'), ('CM-097', 'Bulk'), ('P-040', 'Units'), ('CM-098', 'Units'), ('CM-099', 'Bulk'), ('P-041', 'Bulk'),
    ('P-042', 'Bulk'), ('P-043', 'Bulk'), ('P-044', 'Bulk'), ('P-045', 'Bulk'), ('CM-100', 'Bulk'), ('CM-101', 'Bulk'),
    ('P-046', 'Units'), ('P-047', 'Coils'), ('P-048', 'Bulk'), ('CM-102', 'Bulk'), ('CM-103', 'Bulk'), ('CM-104', 'Bulk'),
    ('P-049', 'Bulk'), ('CM-105', 'Bulk'), ('CM-106', 'Bulk'), ('CM-107', 'Units'), ('P-051', 'Bulk'), ('P-052', 'Big Bags'),
    ('P-053', 'Bulk'), ('CM-108', 'Bulk'), ('P-054', 'Bulk'), ('CM-109', 'Bulk'), ('CM-110', 'Big Bags'), ('P-055', 'Bulk'),
    ('CM-111', 'Bulk'), ('CM-112', 'Big Bags'), ('CM-113', 'Bulk'), ('P-056', 'Bulk'), ('P-057', 'Bulk'), ('P-058', 'Bulk'),
    ('CM-114', 'Units'), ('CM-115', 'Big Bags'), ('CM-116', 'Bulk'), ('CM-117', 'Pallets'), ('P-059', 'Big Bags'), ('CM-118', 'Bulk'),
    ('P-060', 'Units'), ('CM-119', 'Bulk'), ('OUT-048', 'Big Bags'), ('OUT-049', 'Bulk'), ('OUT-050', 'Units'), ('P-061', 'Big Bags'),
    ('CM-120', 'Bulk'), ('CM-121', 'Bulk'), ('P-063', 'Units'), ('OUT-051', 'Units'), ('CM-123', 'Bulk'), ('P-064', 'Bulk'),
    ('CM-124', 'Bulk'), ('P-065', 'Bulk'), ('P-066', 'Bulk'), ('CM-125', 'Bulk'), ('P-067', 'Bulk'), ('P-068', 'Bulk'),
    ('CM-126', 'Bulk'), ('P-069', 'Bulk'), ('CM-127', 'Bulk'), ('OUT-053', 'Units'), ('P-070', 'Units'), ('P-071', 'Bulk'),
    ('OUT-054', 'Bags'), ('OUT-055', 'Bulk'), ('CM-128', 'Bulk'), ('P-072', 'Units'), ('OUT-056', 'Units'), ('P-073', 'Bulk'),
    ('P-074', 'Bulk'), ('OUT-057', 'Bulk'), ('P-075', 'Bulk'), ('P-076', 'Bulk'), ('CM-129', 'Coils'), ('CM-130', 'Bulk'),
    ('CM-131', 'Bulk'), ('CM-132', 'Bulk'), ('CM-133', 'Bulk'), ('CM-134', 'Bulk'), ('CM-135', 'Coils'), ('CM-136', 'Units'),
    ('P-077', 'Big Bags'), ('P-078', 'Big Bags'), ('P-079', 'Bulk'), ('OUT-058', 'Bags'), ('CM-137', 'Bulk'), ('CM-138', 'Bulk'),
    ('CM-139', 'Bulk'), ('OUT-059', 'Bulk'), ('CM-140', 'Bulk'), ('CM-141', 'Bulk'), ('CM-142', 'Coils'), ('CM-143', 'Bulk'),
    ('P-080', 'Units'), ('P-081', 'Bulk'), ('P-082', 'Units'), ('P-083', 'Bulk'), ('P-084', 'Bulk'), ('OUT-060', 'Bulk'),
    ('CM-144', 'Bulk'), ('CM-145', 'Bulk'), ('CM-146', 'Bulk'), ('CM-147', 'Bulk'), ('CM-148', 'Big Bags'), ('CM-149', 'Bulk'),
    ('P-085', 'Bulk'), ('P-086', 'Bulk'), ('P-087', 'Big Bags'), ('P-089', 'Bulk'), ('CM-150', 'Bulk'), ('P-088', 'Bulk'),
    ('CM-151', 'Bulk'), ('CM-152', 'Pallets'), ('P-090', 'Bulk'), ('P-091', 'Bulk'), ('OUT-061', 'Big Bags'), ('OUT-062', 'Units'),
    ('P-092', 'Units'), ('CM-153', 'Units'), ('CM-154', 'Big Bags'), ('CM-155', 'Big Bags'), ('CM-156', 'Coils'), ('CM-157', 'Big Bags'),
    ('CM-159', 'Bulk'), ('P-093', 'Bulk'), ('OUT-063', 'Bulk'), ('OUT-064', 'Units'), ('CM-160', 'Units'), ('CM-161', 'Bulk'),
    ('CM-162', 'Bulk'), ('CM-163', 'Bulk'), ('CM-164', 'Bulk'), ('CM-165', 'Bulk'), ('P-094', 'Bulk'), ('P-096', 'Bulk'),
    ('P-097', 'Bulk'), ('P-098', 'Units'), ('P-099', 'Bulk'), ('P-100', 'Coils'), ('P-101', 'Coils'), ('CM-166', 'Bulk'),
    ('CM-167', 'Bulk'), ('CM-168', 'Bulk'), ('CM-169', 'Bulk'), ('CM-170', 'Big Bags'), ('CM-171', 'Bulk'), ('CM-172', 'Bulk'),
    ('CM-173', 'Bulk'), ('CM-174', 'Bulk'), ('CM-175', 'Bulk'), ('CM-176', 'Bulk'), ('CM-177', 'Big Bags'), ('CM-178', 'Big Bags'),
    ('P-102', 'Bulk'), ('CM-179', 'Bulk'), ('CM-180', 'Bulk'), ('CM-181', 'Bulk'), ('CM-182', 'Bulk'), ('CM-183', 'Bulk'),
    ('CM-184', 'Coils'), ('CM-185', 'Units'), ('CM-186', 'Bulk'), ('CM-187', 'Big Bags'), ('CM-188', 'Units'), ('P-103', 'Bulk'),
    ('CM-189', 'Units'), ('P-104', 'Bulk'), ('CM-190', 'Big Bags'), ('CM-191', 'Units'), ('P-105', 'Bulk'), ('P-106', 'Big Bags'),
    ('CM-192', 'Big Bags'), ('P-107', 'Units'), ('P-108', 'Bulk'), ('P-109', 'Big Bags'), ('CM-193', 'Bulk'), ('CM-194', 'Bulk'),
    ('CM-195', 'Units'), ('CM-196', 'Big Bags'), ('CM-197', 'Big Bags'), ('CM-198', 'Units'), ('CM-199', 'Coils'), ('CM-200', 'Bulk'),
    ('CM-201', 'Bulk'), ('CM-202', 'Bulk'), ('CM-203', 'Bulk'), ('CM-204', 'Units'), ('CM-205', 'Big Bags'), ('CM-206', 'Bulk'),
    ('CM-207', 'Units'), ('CM-208', 'Bulk'), ('CM-209', 'Units'), ('P-110', 'Coils'), ('P-111', 'Bulk'), ('CM-210', 'Bulk'),
    ('CM-211', 'Big Bags'), ('CM-212', 'Big Bags'), ('CM-213', 'Units'), ('CM-214', 'Big Bags'), ('CM-215', 'Bags'), ('CM-216', 'Bulk'),
    ('CM-217', 'Big Bags'), ('CM-218', 'Big Bags'), ('P-112', 'Bulk'), ('CM-219', 'Bulk'), ('P-113', 'Bulk'), ('P-114', 'Big Bags'),
    ('CM-220', 'Big Bags'), ('P-115', 'Bulk'), ('P-116', 'Bulk'), ('CM-221', 'Bulk'), ('CM-222', 'Bulk'), ('P-117', 'Bulk'),
    ('CM-223', 'Bulk'), ('P-118', 'Units'), ('P-119', 'Units'), ('CM-224', 'Bags'), ('P-120', 'Units'), ('OUT-065', 'Bulk'),
    ('OUT-066', 'Big Bags'), ('P-121', 'Bulk'), ('CM-225', 'Bulk'), ('CM-226', 'Bulk'), ('CM-227', 'Units'), ('P-122', 'Bulk'),
    ('P-123', 'Bulk'), ('P-124', 'Bulk'), ('P-125', 'Bulk'), ('P-126', 'Bulk'), ('P-127', 'Bulk'), ('P-128', 'Bulk'),
    ('OUT-067', 'Big Bags'), ('P-135', 'Units'), ('CM-228', 'Units'), ('CM-229', 'Big Bags'), ('CM-230', 'Big Bags'), ('CM-231', 'Bulk'),
    ('CM-232', 'Bulk'), ('CM-233', 'Bulk'), ('CM-234', 'Bags'), ('CM-235', 'Coils'), ('CM-236', 'Bulk'), ('CM-237', 'Bulk'),
    ('P-136', 'Bulk'), ('P-137', 'Units'), ('P-138', 'Coils'), ('P-139', 'Units'), ('P-140', 'Big Bags'), ('P-141', 'Bulk'),
    ('P-142', 'Big Bags'), ('OUT-068', 'Bulk'), ('OUT-069', 'Bulk'), ('OUT-070', 'Big Bags'), ('CM-238', 'Bulk'), ('CM-239', 'Units'),
    ('P-143', 'Units'), ('P-144', 'Bulk'), ('P-145', 'Bulk'), ('P-146', 'Bulk'), ('P-147', 'Big Bags'), ('OUT-071', 'Bulk'),
    ('OUT-072', 'Bulk'), ('OUT-073', 'Bulk'), ('OUT-074', 'Bulk'), ('OUT-075', 'Bulk'), ('CM-242', 'Bulk'), ('CM-243', 'Bulk'),
    ('CM-244', 'Bulk'), ('CM-245', 'Bulk'), ('CM-246', 'Big Bags'), ('CM-247', 'Bulk'), ('CM-248', 'Coils'), ('CM-249', 'Units'),
    ('CM-250', 'Bulk'), ('P-148', 'Bulk'), ('P-149', 'Units'), ('P-150', 'Bulk'), ('P-151', 'Bulk'), ('P-152', 'Bulk'),
    ('P-153', 'Bulk'), ('P-154', 'Units'), ('OUT-076', 'Bulk'), ('OUT-077', 'Big Bags'), ('OUT-078', 'Units'), ('OUT-079', 'Coils'),
    ('CM-251', 'Bulk'), ('CM-252', 'Bulk'), ('CM-253', 'Bulk'), ('P-155', 'Bulk'), ('OUT-080', 'Bulk'), ('OUT-081', 'Bulk'),
    ('CM-254', 'Bulk'), ('CM-255', 'Bulk'), ('CM-256', 'Units'), ('CM-257', 'Bulk'), ('CM-258', 'Units'), ('P-156', 'Bulk'),
    ('P-157', 'Bulk'), ('P-158', 'Bulk'), ('OUT-082', 'Bulk'), ('OUT-083', 'Bulk'), ('P-159', 'Bags'), ('OUT-084', 'Bulk'),
    ('OUT-085', 'Big Bags'), ('CM-259', 'Bulk'), ('CM-260', 'Units'), ('CM-261', 'Bulk'), ('P-161', 'Bulk'), ('P-162', 'Units'),
    ('P-163', 'Units'), ('P-164', 'Units'), ('P-165', 'Bulk'), ('OUT-086', 'Bulk'), ('OUT-087', 'Big Bags'), ('CM-262', 'Units'),
    ('CM-263', 'Units'), ('CM-264', 'Bulk'), ('CM-265', 'Bulk'), ('P-166', 'Bulk'), ('P-167', 'Big Bags'), ('P-168', 'Bulk'),
    ('P-169', 'Big Bags'), ('P-170', 'Units'), ('CM-266', 'Bulk'), ('CM-267', 'Big Bags'), ('CM-268', 'Bulk'), ('P-171', 'Big Bags'),
    ('OUT-088', 'Big Bags'), ('CM-269', 'Bulk'), ('CM-270', 'Units'), ('CM-271', 'Bulk'), ('P-172', 'Bulk'), ('P-173', 'Bulk'),
    ('P-174', 'Bulk'), ('P-175', 'Bulk'), ('P-176', 'Units'), ('OUT-089', 'Big Bags'), ('OUT-090', 'Bulk'), ('OUT-091', 'Units'),
    ('CM-272', 'Bulk'), ('CM-273', 'Big Bags'), ('CM-274', 'Bulk'), ('CM-275', 'Big Bags'), ('OUT-092', 'Big Bags'), ('CM-276', 'Bulk'),
    ('CM-277', 'Bulk'), ('CM-278', 'Bulk'), ('CM-279', 'Bulk'), ('CM-280', 'Units'), ('CM-281', 'Pallets'), ('CM-282', 'Bulk'),
    ('CM-283', 'Big Bags'), ('CM-284', 'Bulk'), ('CM-285', 'Units'), ('CM-286', 'Big Bags'), ('CM-287', 'Bags'), ('P-177', 'Bulk'),
    ('P-178', 'Bags'), ('CM-288', 'Bulk'), ('CM-289', 'Bulk'), ('CM-290', 'Big Bags'), ('P-179', 'Units'), ('P-180', 'Bulk'),
    ('P-181', 'Coils'), ('P-182', 'Big Bags'), ('CM-292', 'Bulk'), ('CM-293', 'Bulk'), ('CM-294', 'Bulk'), ('CM-295', 'Bulk'),
    ('CM-296', 'Bulk'), ('CM-297', 'Bulk'), ('CM-298', 'Bulk'), ('CM-299', 'Bulk'), ('P-183', 'Bulk'), ('P-184', 'Bulk'),
    ('P-185', 'Units'), ('P-186', 'Bulk'), ('P-187', 'Bulk'), ('P-188', 'Bulk'), ('OUT-094', 'Big Bags'), ('OUT-095', 'Bulk'),
    ('CM-300', 'Units'), ('CM-301', 'Bulk'), ('CM-302', 'Bulk'), ('CM-303', 'Bulk'), ('CM-304', 'Big Bags'), ('CM-305', 'Units'),
    ('CM-306', 'Bulk'), ('CM-307', 'Units'), ('CM-308', 'Bulk'), ('P-190', 'Bulk'), ('P-191', 'Bulk'), ('P-192', 'Bulk'),
    ('P-193', 'Big Bags'), ('P-194', 'Bulk'), ('OUT-096', 'Bulk'), ('CM-309', 'Units'), ('CM-310', 'Bulk'), ('CM-311', 'Bulk'),
    ('CM-312', 'Bulk'), ('P-195', 'Units'), ('P-196', 'Bulk'), ('P-197', 'Bulk'), ('P-198', 'Bulk'), ('P-199', 'Coils'),
    ('P-200', 'Bulk'), ('OUT-097', 'Bulk'), ('OUT-098', 'Bags'), ('OUT-099', 'Bulk'), ('OUT-100', 'Big Bags'), ('CM-313', 'Bulk'),
    ('CM-314', 'Units'), ('CM-315', 'Big Bags'), ('P-201', 'Bulk'), ('P-202', 'Bulk'), ('P-203', 'Bulk'), ('OUT-101', 'Bulk'),
    ('CM-316', 'Bulk'), ('CM-317', 'Bulk'), ('CM-318', 'Bulk'), ('P-204', 'Bulk'), ('P-205', 'Bulk'), ('P-206', 'Bulk'),
    ('P-207', 'Units'), ('OUT-102', 'Big Bags'), ('CM-319', 'Bulk'), ('CM-320', 'Bulk'), ('CM-321', 'Bags'), ('CM-322', 'Big Bags'),
    ('CM-323', 'Units'), ('P-209', 'Bulk'), ('P-210', 'Bulk'), ('OUT-103', 'Bulk'), ('OUT-104', 'Bulk'), ('CM-324', 'Big Bags'),
    ('CM-325', 'Bulk'), ('CM-326', 'Bulk'), ('CM-327', 'Bulk'), ('CM-328', 'Bulk'), ('P-211', 'Bags'), ('OUT-105', 'Bulk'),
    ('CM-329', 'Bulk'), ('CM-330', 'Bulk'), ('CM-331', 'Bulk'), ('CM-332', 'Bulk'), ('CM-333', 'Bulk'), ('CM-334', 'Bulk'),
    ('CM-335', 'Bulk'), ('CM-336', 'Bulk'), ('CM-337', 'Bulk'), ('CM-338', 'Bulk'), ('CM-339', 'Bulk'), ('CM-340', 'Bulk'),
    ('P-212', 'Bulk'), ('P-213', 'Units'), ('P-214', 'Units'), ('P-215', 'Bulk'), ('P-216', 'Bulk'), ('OUT-106', 'Big Bags'),
    ('OUT-107', 'Big Bags'), ('OUT-108', 'Big Bags'), ('OUT-109', 'Bulk'), ('OUT-110', 'Bulk'), ('OUT-111', 'Bags'), ('OUT-112', 'Bulk'),
    ('OUT-113', 'Bulk'), ('OUT-114', 'Bulk'), ('OUT-115', 'Bulk'), ('CM-341', 'Bulk'), ('CM-342', 'Bulk'), ('CM-343', 'Bulk'),
    ('CM-344', 'Bulk'), ('CM-345', 'Big Bags'), ('P-217', 'Units'), ('P-218', 'Bulk'), ('CM-346', 'Big Bags'), ('CM-347', 'Bulk'),
    ('CM-348', 'Bulk'), ('CM-349', 'Bulk'), ('CM-350', 'Units'), ('CM-351', 'Units'), ('CM-352', 'Big Bags'), ('CM-353', 'Bulk'),
    ('CM-354', 'Big Bags'), ('CM-355', 'Big Bags'), ('P-219', 'Bulk'), ('P-220', 'Big Bags'), ('P-221', 'Bulk'), ('P-223', 'Bulk'),
    ('OUT-116', 'Bulk'), ('CM-357', 'Bulk'), ('CM-358', 'Big Bags'), ('CM-359', 'Big Bags'), ('CM-360', 'Big Bags'), ('CM-361', 'Bulk'),
    ('CM-362', 'Coils'), ('CM-363', 'Big Bags'), ('CM-364', 'Bulk'), ('P-224', 'Bulk'), ('P-225', 'Units'), ('P-226', 'Bulk'),
    ('P-227', 'Bulk'), ('P-228', 'Bulk'), ('OUT-117', 'Units'), ('CM-365', 'Big Bags'), ('CM-366', 'Big Bags'), ('CM-367', 'Bulk'),
    ('CM-368', 'Bulk'), ('CM-369', 'Bulk'), ('CM-370', 'Units'), ('CM-371', 'Bulk'), ('CM-372', 'Bulk'), ('CM-373', 'Units'),
    ('P-229', 'Bulk'), ('P-230', 'Bulk'), ('P-231', 'Bulk'), ('CM-374', 'Units'), ('CM-375', 'Big Bags'), ('CM-376', 'Units'),
    ('CM-377', 'Units'), ('CM-378', 'Big Bags'), ('CM-380', 'Big Bags'), ('CM-381', 'Big Bags'), ('CM-382', 'Big Bags'), ('CM-383', 'Bulk'),
    ('CM-384', 'Bulk'), ('CM-385', 'Bulk'), ('CM-386', 'Big Bags'), ('CM-387', 'Bulk'), ('CM-388', 'Bulk'), ('P-232', 'Units'),
    ('P-233', 'Bulk'), ('P-234', 'Bulk'), ('P-235', 'Bulk'), ('P-236', 'Bulk'), ('P-237', 'Bulk'), ('P-238', 'Bulk'),
    ('CM-389', 'Bulk'), ('CM-390', 'Bulk'), ('OUT-118', 'Bulk'), ('CM-391', 'Big Bags'), ('CM-392', 'Big Bags'), ('CM-393', 'Bulk'),
    ('CM-394', 'Bulk'), ('CM-395', 'Bulk'), ('CM-396', 'Bulk'), ('CM-397', 'Bulk'), ('CM-398', 'Bulk'), ('CM-399', 'Bulk'),
    ('P-239', 'Bulk'), ('P-240', 'Units'), ('P-241', 'Bulk'), ('P-242', 'Bulk'), ('OUT-119', 'Bulk'), ('OUT-120', 'Bulk'),
    ('OUT-121', 'Bulk'), ('OUT-122', 'Big Bags'), ('OUT-123', 'Big Bags'), ('OUT-124', 'Bulk'), ('OUT-125', 'Bulk'), ('CM-400', 'Bulk'),
    ('CM-401', 'Bulk'), ('CM-402', 'Bulk'), ('CM-403', 'Bulk'), ('CM-404', 'Big Bags'), ('CM-405', 'Big Bags'), ('CM-406', 'Bulk'),
    ('CM-407', 'Bulk'), ('CM-408', 'Bulk'), ('CM-409', 'Bulk'), ('CM-410', 'Bulk'), ('CM-411', 'Bulk'), ('CM-412', 'Bulk'),
    ('CM-413', 'Bulk'), ('CM-414', 'Bulk'), ('CM-415', 'Bulk'), ('P-243', 'Bulk'), ('P-244', 'Units'), ('P-245', 'Units'),
    ('P-247', 'Bulk'), ('P-248', 'Units'), ('P-249', 'Bulk'), ('OUT-126', 'Pallets'), ('OUT-127', 'Units'), ('CM-416', 'Units'),
    ('CM-417', 'Bulk'), ('CM-418', 'Big Bags'), ('CM-419', 'Big Bags'), ('CM-420', 'Bulk'), ('CM-421', 'Big Bags'), ('P-250', 'Bulk'),
    ('P-251', 'Bulk'), ('CM-422', 'Bulk'), ('CM-423', 'Bulk'), ('CM-424', 'Bags'), ('CM-425', 'Bulk'), ('CM-426', 'Bulk'),
    ('CM-427', 'Bulk'), ('CM-428', 'Bulk'), ('CM-429', 'Bulk'), ('CM-430', 'Bulk'), ('CM-431', 'Bulk'), ('CM-432', 'Bulk'),
    ('CM-433', 'Units'), ('CM-434', 'Bulk'), ('CM-435', 'Big Bags'), ('CM-436', 'Big Bags'), ('CM-437', 'Bulk'), ('CM-438', 'Big Bags'),
    ('CM-439', 'Bulk'), ('CM-440', 'Big Bags'), ('CM-441', 'Big Bags'), ('CM-442', 'Bulk'), ('CM-443', 'Bulk'), ('P-252', 'Bulk'),
    ('P-253', 'Bulk'), ('P-254', 'Bulk'), ('P-255', 'Bags'), ('P-256', 'Bags'), ('P-257', 'Units'), ('P-258', 'Bulk'),
    ('P-259', 'Bulk'), ('P-260', 'Bulk'), ('P-261', 'Bulk'), ('P-262', 'Bags'), ('P-263', 'Bulk'), ('P-264', 'Bulk'),
    ('P-265', 'Bulk'), ('P-266', 'Bulk'), ('OUT-128', 'Bulk'), ('OUT-129', 'Bulk'), ('OUT-130', 'Bulk'), ('OUT-131', 'Bulk'),
    ('CM-444', 'Bulk'), ('CM-445', 'Bulk'), ('CM-446', 'Bulk'), ('CM-447', 'Bulk'), ('CM-448', 'Bulk'), ('CM-449', 'Big Bags'),
    ('CM-450', 'Bulk'), ('CM-451', 'Bulk'), ('CM-452', 'Bulk'), ('P-267', 'Bulk'), ('P-268', 'Units'), ('P-269', 'Bulk'),
    ('P-270', 'Bulk'), ('P-271', 'Bulk'), ('P-272', 'Bulk'), ('P-273', 'Units'), ('P-274', 'Bulk'), ('P-275', 'Bulk'),
    ('P-276', 'Bulk'), ('P-277', 'Big Bags'), ('P-278', 'Units'), ('OUT-132', 'Bulk'), ('OUT-133', 'Bulk'), ('OUT-134', 'Bulk'),
    ('P-279', 'Units'), ('CM-453', 'Bulk'), ('CM-454', 'Bulk'), ('CM-455', 'Units'), ('CM-456', 'Bulk'), ('CM-457', 'Bulk'),
    ('P-280', 'Bulk'), ('P-281', 'Big Bags'), ('P-282', 'Bulk'), ('OUT-135', 'Bulk'), ('CM-458', 'Bulk'), ('CM-459', 'Bulk'),
    ('OUT-136', 'Bulk'), ('OUT-137', 'Units'), ('CM-460', 'Coils'), ('CM-461', 'Bulk'), ('CM-462', 'Bulk'), ('CM-463', 'Bulk'),
    ('CM-464', 'Big Bags'), ('CM-465', 'Bulk'), ('CM-466', 'Coils'), ('CM-467', 'Bulk'), ('CM-468', 'Bulk'), ('CM-469', 'Units'),
    ('CM-470', 'Bulk'), ('CM-471', 'Bulk'), ('CM-472', 'Bulk'), ('CM-473', 'Bulk'), ('CM-474', 'Bulk'), ('CM-475', 'Bulk'),
    ('CM-476', 'Bulk'), ('CM-477', 'Bulk'), ('CM-478', 'Bulk'), ('CM-479', 'Bulk'), ('CM-480', 'Bulk'), ('CM-481', 'Bulk'),
    ('CM-482', 'Bulk'), ('CM-483', 'Bulk'), ('CM-484', 'Bulk'), ('CM-485', 'Bulk'), ('P-283', 'Bulk'), ('P-284', 'Bulk'),
    ('P-285', 'Bulk'), ('P-286', 'Bulk'), ('P-287', 'Bulk'), ('P-288', 'Bulk'), ('P-289', 'Bulk'), ('P-290', 'Big Bags'),
    ('P-291', 'Bulk'), ('P-292', 'Bulk'), ('P-293', 'Bulk'), ('CM-486', 'Bulk'), ('P-294', 'Bulk'), ('P-295', 'Bulk'),
    ('P-296', 'Bulk'), ('P-297', 'Units'), ('P-298', 'Bulk'), ('P-299', 'Bulk'), ('P-300', 'Bulk'), ('P-301', 'Bulk'),
    ('P-302', 'Bulk'), ('P-303', 'Bulk'), ('OUT-138', 'Bulk'), ('OUT-139', 'Bulk'), ('OUT-140', 'Bulk'), ('OUT-141', 'Units'),
    ('OUT-142', 'Bulk'), ('OUT-143', 'Bulk'), ('P-304', 'Bulk'), ('CM-487', 'Bulk'), ('CM-488', 'Bulk'), ('CM-489', 'Bulk'),
    ('CM-490', 'Pallets'), ('CM-491', 'Bulk'), ('CM-492', 'Coils'), ('CM-493', 'Bulk'), ('CM-494', 'Bulk'), ('CM-495', 'Bulk'),
    ('CM-496', 'Bulk'), ('CM-497', 'Bulk'), ('CM-498', 'Bulk'), ('CM-499', 'Bulk'), ('CM-500', 'Units'), ('P-305', 'Bulk'),
    ('P-306', 'Bulk'), ('P-307', 'Bulk'), ('P-308', 'Big Bags'), ('P-309', 'Bags'), ('P-310', 'Big Bags'), ('P-311', 'Bulk'),
    ('P-312', 'Bulk'), ('P-313', 'Bulk'), ('P-314', 'Bulk'), ('P-315', 'Big Bags'), ('OUT-144', 'Bulk'), ('CM-501', 'Bulk'),
    ('CM-502', 'Bulk'), ('CM-503', 'Big Bags'), ('CM-504', 'Bulk'), ('CM-505', 'Bulk'), ('CM-506', 'Bulk'), ('CM-507', 'Units'),
    ('CM-508', 'Bulk'), ('CM-509', 'Units'), ('CM-510', 'Bulk'), ('CM-511', 'Bulk'), ('CM-512', 'Bulk'), ('CM-513', 'Big Bags'),
    ('CM-514', 'Bulk'), ('CM-515', 'Units'), ('CM-516', 'Bulk'), ('CM-517', 'Bulk'), ('CM-518', 'Bulk'), ('CM-519', 'Bulk'),
    ('CM-520', 'Bulk'), ('P-316', 'Bulk'), ('P-317', 'Bulk'), ('P-318', 'Bulk'), ('P-319', 'Bulk'), ('P-320', 'Bulk'),
    ('P-321', 'Bulk'), ('P-322', 'Big Bags'), ('P-323', 'Bulk'), ('P-324', 'Bulk'), ('OUT-145', 'Bags'), ('OUT-146', 'Bulk'),
    ('P-325', 'Bulk'), ('CM-521', 'Bulk'), ('CM-522', 'Bulk'), ('CM-523', 'Big Bags'), ('CM-524', 'Bulk'), ('CM-525', 'Bulk'),
    ('CM-526', 'Bulk'), ('CM-527', 'Units'), ('CM-528', 'Bulk'), ('CM-529', 'Bulk'), ('CM-530', 'Bulk'), ('CM-531', 'Bulk'),
    ('CM-532', 'Bulk'), ('CM-533', 'Coils'), ('CM-534', 'Bulk'), ('CM-535', 'Bulk'), ('CM-536', 'Bulk'), ('P-326', 'Bulk'),
    ('P-327', 'Bulk'), ('P-328', 'Bulk'), ('P-329', 'Bulk'), ('P-330', 'Bulk'), ('P-331', 'Bulk'), ('P-332', 'Big Bags'),
    ('P-333', 'Bulk'), ('P-334', 'Bulk'), ('P-335', 'Bulk'), ('P-336', 'Bulk'), ('OUT-147', 'Bags'), ('OUT-148', 'Units'),
    ('OUT-149', 'Bulk'), ('OUT-150', 'Bulk'), ('OUT-151', 'Units'), ('OUT-152', 'Units'), ('OUT-153', 'Bulk'), ('CM-537', 'Bulk'),
    ('CM-538', 'Bulk'), ('CM-539', 'Bulk'), ('CM-540', 'Bulk'), ('CM-541', 'Bulk'), ('CM-542', 'Bulk'), ('CM-543', 'Bulk'),
    ('CM-544', 'Bulk'), ('CM-545', 'Bulk'), ('CM-546', 'Bulk'), ('CM-547', 'Bulk'), ('CM-548', 'Bulk'), ('CM-549', 'Bulk'),
    ('CM-550', 'Bulk'), ('CM-551', 'Bulk'), ('CM-552', 'Bulk'), ('CM-553', 'Bulk'), ('CM-554', 'Units'), ('CM-555', 'Bulk'),
    ('CM-556', 'Bulk'), ('CM-557', 'Bulk'), ('P-337', 'Bulk'), ('P-338', 'Bulk'), ('P-339', 'Bulk'), ('P-340', 'Bulk'),
    ('P-341', 'Bulk'), ('P-342', 'Bulk'), ('P-343', 'Big Bags'), ('P-344', 'Bulk'), ('OUT-154', 'Units'), ('OUT-155', 'Bulk'),
    ('OUT-156', 'Units'), ('OUT-157', 'Bulk'), ('OUT-158', 'Bulk'), ('CM-558', 'Units'), ('CM-559', 'Bulk'), ('CM-560', 'Big Bags'),
    ('CM-561', 'Bulk'), ('CM-562', 'Bulk'), ('CM-563', 'Bulk'), ('CM-564', 'Units'), ('CM-565', 'Bulk'), ('CM-566', 'Bulk'),
    ('CM-567', 'Bulk'), ('CM-568', 'Bulk'), ('CM-569', 'Big Bags'), ('CM-570', 'Bulk'), ('CM-571', 'Bulk'), ('CM-572', 'Bulk'),
    ('CM-573', 'Bulk'), ('CM-574', 'Bulk'), ('CM-575', 'Bulk'), ('CM-576', 'Bulk'), ('CM-577', 'Bulk'), ('CM-578', 'Bulk'),
    ('CM-579', 'Bulk'), ('CM-580', 'Bulk'), ('CM-581', 'Bulk'), ('CM-582', 'Bulk'), ('CM-583', 'Bulk'), ('P-345', 'Bulk'),
    ('P-346', 'Bulk'), ('P-347', 'Big Bags'), ('P-348', 'Units'), ('P-349', 'Bulk'), ('P-350', 'Bulk'), ('P-351', 'Boxes'),
    ('P-352', 'Big Bags'), ('P-353', 'Bulk'), ('OUT-159', 'Bulk'), ('OUT-160', 'Bulk'), ('CM-584', 'Bulk'), ('CM-585', 'Big Bags'),
    ('CM-586', 'Bulk'), ('CM-587', 'Bulk'), ('P-354', 'Bulk'), ('CM-588', 'Bulk'), ('P-355', 'Units'), ('CM-589', 'Big Bags'),
    ('CM-590', 'Bulk'), ('CM-591', 'Bulk'), ('CM-592', 'Units'), ('CM-593', 'Bulk'), ('CM-594', 'Bulk'), ('CM-595', 'Units'),
    ('CM-596', 'Bulk'), ('P-356', 'Bags'), ('CM-597', 'Bulk'), ('CM-598', 'Big Bags'), ('P-357', 'Units'), ('P-358', 'Units'),
    ('P-359', 'Bulk'), ('P-360', 'Bulk'), ('OUT-161', 'Pallets'), ('P-361', 'Units'), ('CM-599', 'Bulk'), ('CM-600', 'Bags'),
    ('OUT-162', 'Units'), ('P-362', 'Bulk'), ('CM-601', 'Bulk'), ('P-363', 'Big Bags'), ('CM-602', 'Bulk'), ('P-364', 'Bulk'),
    ('CM-603', 'Bulk'), ('OUT-163', 'Bulk'), ('CM-604', 'Bulk'), ('P-365', 'Bulk'), ('P-366', 'Bulk'), ('P-367', 'Bulk'),
    ('OUT-164', 'Bulk'), ('OUT-165', 'Bulk'), ('CM-605', 'Bulk'), ('CM-606', 'Big Bags'), ('P-368', 'Big Bags'), ('CM-607', 'Bulk'),
    ('CM-608', 'Bulk'), ('OUT-166', 'Bulk'), ('P-369', 'Units'), ('CM-609', 'Bulk'), ('P-370', 'Bags'), ('CM-610', 'Bulk'),
    ('P-371', 'Bulk'), ('CM-611', 'Bulk'), ('CM-612', 'Big Bags'), ('OUT-167', 'Bulk'), ('P-372', 'Bulk'), ('P-373', 'Units'),
    ('CM-613', 'Bulk'), ('CM-614', 'Bulk'), ('CM-615', 'Big Bags'), ('CM-616', 'Pallets'), ('CM-617', 'Units'), ('CM-618', 'Bulk'),
    ('OUT-168', 'Bulk'), ('P-374', 'Bulk'), ('CM-619', 'Bulk'), ('CM-620', 'Big Bags'), ('CM-621', 'Bulk'), ('CM-622', 'Bulk'),
    ('P-375', 'Big Bags'), ('P-376', 'Bulk'), ('CM-623', 'Big Bags'), ('CM-624', 'Bulk'), ('P-377', 'Bulk'), ('P-378', 'Bulk'),
    ('CM-625', 'Bulk'), ('CM-626', 'Bulk'), ('P-379', 'Bags'), ('CM-627', 'Bulk'), ('P-380', 'Bulk'), ('CM-628', 'Bulk'),
    ('CM-629', 'Bulk'), ('OUT-169', 'Bulk'), ('P-381', 'Units'), ('CM-630', 'Units'), ('CM-631', 'Bulk'), ('CM-632', 'Bulk'),
    ('CM-633', 'Bulk'), ('P-382', 'Bulk'), ('P-383', 'Bulk'), ('CM-634', 'Big Bags'), ('OUT-170', 'Bulk'), ('P-384', 'Units'),
    ('OUT-171', 'Big Bags'), ('P-385', 'Bulk'), ('P-386', 'Bulk'), ('P-387', 'Bulk'), ('CM-635', 'Bulk'), ('CM-636', 'Bulk'),
    ('CM-637', 'Bulk'), ('CM-638', 'Bulk'), ('CM-639', 'Bulk'), ('CM-640', 'Big Bags'), ('CM-641', 'Bulk'), ('P-388', 'Big Bags'),
    ('CM-642', 'Bulk'), ('OUT-172', 'Bulk'), ('OUT-173', 'Bulk'), ('P-389', 'Bulk'), ('OUT-174', 'Big Bags'), ('CM-643', 'Bulk'),
    ('CM-644', 'Bulk'), ('CM-645', 'Bulk'), ('CM-646', 'Pallets'), ('CM-647', 'Bulk'), ('P-390', 'Bulk'), ('CM-648', 'Big Bags'),
    ('CM-649', 'Bulk'), ('P-391', 'Bulk'), ('OUT-175', 'Bulk'), ('OUT-176', 'Bulk'), ('P-392', 'Big Bags'), ('P-393', 'Units'),
    ('OUT-177', 'Bulk'), ('CM-650', 'Bulk'), ('P-394', 'Bulk'), ('CM-651', 'Units'), ('CM-652', 'Bulk'), ('OUT-178', 'Bulk'),
    ('CM-653', 'Bulk'), ('OUT-179', 'Units'), ('P-395', 'Bulk'), ('CM-654', 'Bulk'), ('P-396', 'Bulk'), ('P-397', 'Bulk'),
    ('CM-655', 'Bulk'), ('CM-656', 'Bulk'), ('P-398', 'Units'), ('CM-657', 'Bulk'), ('P-399', 'Bulk'), ('P-400', 'Big Bags'),
    ('CM-658', 'Bulk'), ('CM-659', 'Bulk'), ('CM-660', 'Bulk'), ('CM-661', 'Bulk'), ('CM-662', 'Bulk'), ('P-401', 'Bulk'),
    ('CM-663', 'Bulk'), ('CM-664', 'Bulk'), ('CM-665', 'Bulk'), ('P-402', 'Bulk'), ('P-403', 'Bulk'), ('CM-666', 'Bulk'),
    ('CM-667', 'Bulk'), ('P-404', 'Bulk'), ('CM-668', 'Bulk'), ('CM-669', 'Bulk'), ('CM-670', 'Big Bags'), ('OUT-180', 'Bulk'),
    ('P-405', 'Bulk'), ('CM-671', 'Bulk'), ('P-406', 'Bulk'), ('P-407', 'Bulk'), ('CM-672', 'Bulk'), ('OUT-181', 'Units'),
    ('CM-673', 'Bulk'), ('CM-674', 'Bulk'), ('OUT-182', 'Bulk'), ('CM-675', 'Bulk'), ('CM-676', 'Bulk'), ('CM-677', 'Bulk'),
    ('P-408', 'Bulk'), ('CM-678', 'Coils'), ('P-409', 'Units'), ('CM-679', 'Bulk'), ('P-410', 'Big Bags'), ('P-411', 'Bulk'),
    ('P-412', 'Bulk'), ('CM-680', 'Bulk'), ('P-413', 'Bulk'), ('CM-681', 'Bulk'), ('CM-682', 'Bulk'), ('P-414', 'Units'),
    ('CM-683', 'Units'), ('P-415', 'Units'), ('P-416', 'Units'), ('CM-684', 'Bulk'), ('CM-685', 'Bulk'), ('CM-686', 'Bulk'),
    ('CM-687', 'Bulk'), ('P-417', 'Units'), ('CM-688', 'Bulk'), ('CM-689', 'Bulk'), ('CM-690', 'Bulk'), ('CM-691', 'Units'),
    ('P-418', 'Bulk'), ('P-419', 'Bulk'), ('CM-692', 'Bulk'), ('CM-693', 'Bulk'), ('CM-694', 'Bulk'), ('CM-695', 'Bulk'),
    ('CM-696', 'Bulk'), ('P-420', 'Bulk'), ('P-421', 'Bulk'), ('CM-697', 'Bulk'), ('CM-698', 'Units'), ('P-422', 'Bulk'),
    ('CM-699', 'Bulk'), ('CM-700', 'Bulk'), ('CM-701', 'Bulk'), ('CM-702', 'Bulk'), ('P-423', 'Bulk'), ('P-424', 'Bulk'),
    ('CM-703', 'Bags'), ('CM-704', 'Bulk'), ('OUT-183', 'Bags'), ('CM-705', 'Bulk'), ('CM-706', 'Bulk'), ('CM-707', 'Bulk'),
    ('OUT-184', 'Bulk'), ('P-425', 'Bulk'), ('CM-708', 'Units'), ('OUT-185', 'Bulk'), ('CM-709', 'Bulk'), ('CM-710', 'Bulk'),
    ('CM-711', 'Bulk'), ('CM-712', 'Units'), ('CM-713', 'Big Bags'), ('CM-714', 'Bulk'), ('CM-715', 'Bulk'), ('CM-716', 'Bulk'),
    ('CM-717', 'Bulk'), ('CM-718', 'Bulk'), ('P-426', 'Units'), ('CM-719', 'Units'), ('CM-720', 'Bulk'), ('OUT-186', 'Bulk'),
    ('P-427', 'Big Bags'), ('OUT-187', 'Bulk'), ('P-428', 'Bags'), ('OUT-188', 'Units'), ('P-429', 'Bulk'), ('P-430', 'Units'),
    ('P-431', 'Bulk'), ('CM-721', 'Bulk'), ('P-432', 'Bulk'), ('CM-722', 'Bulk'), ('CM-723', 'Bulk'), ('P-433', 'Bulk'),
    ('CM-724', 'Bulk'), ('CM-725', 'Bulk'), ('CM-726', 'Bulk'), ('CM-727', 'Bulk'), ('P-434', 'Big Bags'), ('CM-728', 'Bulk'),
    ('P-435', 'Bulk'), ('P-436', 'Bulk'), ('P-437', 'Bulk'), ('CM-729', 'Units'), ('CM-730', 'Bulk'), ('CM-731', 'Bulk'),
    ('CM-732', 'Bags'), ('CM-733', 'Bulk'), ('CM-734', 'Bulk'), ('CM-735', 'Bulk'), ('CM-736', 'Bulk'), ('OUT-189', 'Bulk'),
    ('CM-737', 'Big Bags'), ('CM-738', 'Bulk'), ('CM-739', 'Units'), ('P-438', 'Pallets'), ('P-439', 'Units'), ('P-440', 'Big Bags'),
    ('P-441', 'Bulk'), ('CM-740', 'Bulk'), ('CM-741', 'Units'), ('CM-742', 'Units'), ('CM-743', 'Units'), ('CM-744', 'Bulk'),
    ('P-442', 'Bulk'), ('CM-745', 'Bulk'), ('CM-746', 'Bulk'), ('CM-747', 'Coils'), ('CM-748', 'Big Bags'), ('CM-749', 'Bags'),
    ('CM-750', 'Units'), ('P-443', 'Big Bags'), ('P-444', 'Bulk'), ('CM-751', 'Big Bags'), ('CM-752', 'Bulk'), ('CM-753', 'Bulk'),
    ('P-445', 'Bulk'), ('CM-754', 'Big Bags'), ('CM-755', 'Big Bags'), ('CM-756', 'Bulk'), ('CM-757', 'Units'), ('CM-758', 'Bulk'),
    ('CM-759', 'Bulk'), ('CM-760', 'Bulk'), ('CM-761', 'Bulk'), ('P-446', 'Units'), ('OUT-190', 'Bulk'), ('CM-762', 'Bulk'),
    ('CM-763', 'Bulk'), ('CM-764', 'Big Bags'), ('CM-765', 'Bulk'), ('CM-766', 'Units'), ('OUT-191', 'Bags'), ('CM-767', 'Units'),
    ('CM-768', 'Bulk'), ('P-447', 'Bulk'), ('CM-769', 'Bulk'), ('CM-770', 'Bulk'), ('CM-771', 'Bulk'), ('P-448', 'Bulk'),
    ('P-449', 'Bulk'), ('P-450', 'Bulk'), ('OUT-192', 'Bulk'), ('CM-772', 'Bulk'), ('CM-773', 'Big Bags'), ('OUT-193', 'Bulk'),
    ('CM-774', 'Bulk'), ('P-451', 'Bulk'), ('CM-775', 'Bulk'), ('CM-776', 'Bulk'), ('CM-777', 'Bags'), ('P-452', 'Big Bags'),
    ('CM-778', 'Bulk'), ('P-453', 'Units'), ('P-454', 'Bulk'), ('OUT-194', 'Bulk'), ('P-455', 'Bulk'), ('P-456', 'Bulk'),
    ('P-457', 'Bulk'), ('CM-779', 'Bulk'), ('CM-780', 'Bulk'), ('CM-781', 'Bulk'), ('CM-782', 'Bulk'), ('CM-783', 'Bulk'),
    ('OUT-195', 'Units'), ('CM-784', 'Bulk'), ('OUT-196', 'Bulk'), ('OUT-197', 'Bulk'), ('P-458', 'Bulk'), ('CM-785', 'Units'),
    ('CM-786', 'Bulk'), ('P-459', 'Bulk'), ('CM-787', 'Bulk'), ('CM-788', 'Bulk'), ('OUT-198', 'Bulk'), ('CM-789', 'Units'),
    ('CM-790', 'Bulk'), ('CM-791', 'Big Bags'), ('CM-792', 'Bulk'), ('CM-793', 'Bulk'), ('CM-794', 'Bulk'), ('CM-795', 'Bulk'),
    ('CM-796', 'Bulk'), ('P-460', 'Bulk'), ('CM-797', 'Bulk'), ('CM-798', 'Bulk'), ('CM-799', 'Bulk'), ('OUT-199', 'Bags'),
    ('CM-800', 'Bulk'), ('CM-801', 'Bags'), ('CM-802', 'Bulk'), ('P-461', 'Units'), ('OUT-200', 'Units'), ('CM-803', 'Bulk'),
    ('OUT-201', 'Bulk'), ('P-462', 'Units'), ('OUT-202', 'Bulk'), ('CM-804', 'Bulk'), ('CM-805', 'Units'), ('CM-806', 'Bulk'),
    ('CM-807', 'Units'), ('CM-808', 'Units'), ('CM-809', 'Bulk'), ('CM-810', 'Units'), ('P-463', 'Units'), ('CM-811', 'Bulk'),
    ('P-464', 'Bulk'), ('OUT-203', 'Units'), ('CM-812', 'Bulk'), ('CM-813', 'Bulk'), ('OUT-204', 'Units'), ('P-465', 'Bulk'),
    ('P-466', 'Coils'), ('CM-814', 'Bulk'), ('CM-815', 'Bulk'), ('P-467', 'Bulk'), ('CM-816', 'Bulk'), ('P-468', 'Bulk'),
    ('CM-817', 'Bulk'), ('CM-818', 'Bulk'), ('CM-819', 'Bulk'), ('CM-820', 'Bulk'), ('CM-821', 'Bulk'), ('CM-822', 'Bulk'),
    ('CM-823', 'Bulk'), ('CM-824', 'Bulk'), ('CM-825', 'Bulk'), ('CM-826', 'Bulk'), ('OUT-205', 'Bulk'), ('CM-827', 'Bulk'),
    ('OUT-206', 'Bulk'), ('CM-828', 'Bulk'), ('CM-829', 'Bulk'), ('CM-830', 'Bulk'), ('CM-831', 'Units'), ('CM-832', 'Bulk'),
    ('CM-833', 'Bulk'), ('P-469', 'Units'), ('P-470', 'Bulk'), ('CM-834', 'Bulk'), ('CM-835', 'Bulk'), ('P-471', 'Bulk'),
    ('CM-836', 'Bulk'), ('OUT-207', 'Bulk'), ('CM-837', 'Bulk'), ('OUT-208', 'Bulk'), ('CM-838', 'Bulk'), ('OUT-209', 'Units'),
    ('CM-839', 'Bulk'), ('P-472', 'Bulk'), ('OUT-210', 'Units'), ('OUT-211', 'Units'), ('CM-840', 'Big Bags'), ('CM-841', 'Bulk'),
    ('CM-842', 'Units'), ('CM-843', 'Big Bags')
  ;
  update public.cargo_listings x
     set packaging_type = lower(v.packing)
    from _vault_packing v
   where v.ref = x.ref and coalesce(btrim(x.packaging_type), '') = '';
  get diagnostics v_packed_from_vault = row_count;

  -- the packing that lived in a commodity's NAME moves to the packing field (Ammonium Nitrate BB → Big Bags)
  update public.cargo_listings x
     set packaging_type = 'big bags'
    from public.commodities o
   where o.id = x.commodity_id and o.canonical_name = 'Ammonium Nitrate BB' and coalesce(btrim(x.packaging_type), '') = '';

  with resolved as (
    select x.id, public.fn_resolve_cargo_class(x.commodity_id, x.commodity_name, x.packaging_type, x.cargo_type::text) as r
      from public.cargo_listings x
  )
  update public.cargo_listings x
     set packing            = s.r->>'packing',
         asb_regime         = (s.r->>'regime')::public.cargo_regime_enum,
         asb_code           = s.r->>'code',
         hazard_group       = s.r->>'hazard_group',
         resolve_flags      = coalesce(array(select jsonb_array_elements_text(s.r->'flags')), '{}'),
         ref_version        = (s.r->>'ref_version')::integer,
         commodity_id       = case when (s.r->>'matched')::boolean then (s.r->>'commodity_id')::uuid else x.commodity_id end,
         commodity_name     = case when (s.r->>'matched')::boolean then s.r->>'master_name' else x.commodity_name end,
         cargo_type         = case when (s.r->>'matched')::boolean then (s.r->>'cargo_type')::public.cargo_type_enum else x.cargo_type end,
         is_grain_cargo     = case when (s.r->>'matched')::boolean then (s.r->>'is_grain')::boolean else x.is_grain_cargo end,
         css_category       = case when (s.r->>'matched')::boolean then s.r->>'css_category' else x.css_category end,
         commodity_category = case when (s.r->>'matched')::boolean then s.r->>'family' else x.commodity_category end
    from resolved s
   where s.id = x.id;

  alter table public.cargo_listings enable trigger user;

  -- the matcher reads cargo type and the grain flag: refresh the listings where either changed
  v_changed := 0;
  for l in
    select x.id
      from public.cargo_listings x
      join public.classification_sync_audit a on a.sync_label = v_label and a.kind = 'listing_before' and a.key = x.id::text
     where (a.before->>'cargo_type') is distinct from x.cargo_type::text
        or (a.before->>'is_grain_cargo')::boolean is distinct from x.is_grain_cargo
  loop
    perform public.fn_refresh_matches_for_cargo(l.id);
    v_changed := v_changed + 1;
  end loop;

  select count(*), count(*) filter (where 'UNMAPPED' = any (x.resolve_flags)) into v_total, v_unmapped from public.cargo_listings x;
  select count(*) into v_relinked
    from public.cargo_listings x
    join public.classification_sync_audit a on a.sync_label = v_label and a.kind = 'listing_before' and a.key = x.id::text
   where (a.before->>'commodity_id') is distinct from x.commodity_id::text;
  raise notice 'classification: % listings re-resolved · % took their packing from the vault · % relinked to another commodity · % with a changed cargo type or grain flag (matches refreshed) · % UNMAPPED',
    v_total, v_packed_from_vault, v_relinked, v_changed, v_unmapped;
end
$backfill$;

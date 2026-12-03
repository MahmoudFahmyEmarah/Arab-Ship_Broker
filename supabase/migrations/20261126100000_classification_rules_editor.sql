-- ════════════════════════════════════════════════════════════════════════
-- Commodities rules editor (owner rulings, 25 Nov 2026) — STAGE A: two defects of this branch, fixed first
--
-- The one-time vault sync (20261124120000) cleaned public.market_names, and two readers of that table were
-- written for the values it held before:
--
--   1 · the member's commodity picker. Combined cargoes ("Corn + Wheat", "Sugar + Rice") are not commodities —
--       parcels are posted one by one (owner decision, 26 Jul 2026) — and the picker hid them by their regime,
--       UNMAPPED. They are MULTI-PARCEL now, so the picker offered them again, labelled "dry bulk".
--       search_commodity_names hides MULTI-PARCEL as it hides UNMAPPED. Nothing else in it changes.
--   2 · the Ledger's classification readout. For every regime other than IMSBC the sync stores the hazard
--       group as "-" (the contract's closed value). fn_classify_commodity took that as a group and showed "-"
--       where it used to show the Grain Code / the CSS category. It now reads "-" as "no group", which is what
--       it means. Nothing else in it changes.
--
-- Both functions are re-created from their current definitions (20260726100000, 20260724101000) with that one
-- change each; signature, security and grants are untouched. Idempotent. Plain SQL.
-- DOWN: supabase/rollback/20261126100000_classification_rules_editor_down.sql
-- ════════════════════════════════════════════════════════════════════════
set local lock_timeout = '5s';

-- ── A1 · the picker offers single commodities only ──────────────────────────
CREATE OR REPLACE FUNCTION public.search_commodity_names(p_q text, p_limit int DEFAULT 25)
RETURNS TABLE(display_name text, source text, regime text, group_or_cat text, form text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
  WITH q AS (SELECT lower(btrim(coalesce(p_q, ''))) AS s),
  hits AS (
    SELECT mn.market_name AS display_name, 'market'::text AS source, mn.regime::text AS regime,
           mn.group_or_cat,
           CASE WHEN mn.regime = 'CSS' THEN 'break-bulk' ELSE 'dry-bulk' END AS form
    FROM public.market_names mn, q
    WHERE q.s <> '' AND mn.regime::text NOT IN ('UNMAPPED', 'MULTI-PARCEL')
      AND lower(mn.market_name) LIKE '%' || q.s || '%'
    UNION ALL
    SELECT g.market_name, 'grain', 'GRAIN', 'GRAIN', 'dry-bulk'
    FROM public.grain_list g, q WHERE q.s <> '' AND g.is_active AND lower(g.market_name) LIKE '%' || q.s || '%'
    UNION ALL
    SELECT i.bcsn, 'imsbc', 'IMSBC', i.imsbc_group, 'dry-bulk'
    FROM public.imsbc_codes i, q WHERE q.s <> '' AND i.is_active AND lower(i.bcsn) LIKE '%' || q.s || '%'
    UNION ALL
    SELECT c.name, 'css', 'CSS', c.code, 'break-bulk'
    FROM public.css_categories c, q
    WHERE q.s <> '' AND c.is_active
      AND lower(c.name) LIKE '%' || q.s || '%'
  )
  SELECT t.display_name, t.source, t.regime, t.group_or_cat, t.form
  FROM (
    SELECT DISTINCT ON (lower(h.display_name))
           h.display_name, h.source, h.regime, h.group_or_cat, h.form,
           (CASE WHEN lower(h.display_name) = q.s THEN 0
                 WHEN lower(h.display_name) LIKE q.s || '%' THEN 1 ELSE 2 END) AS rank
    FROM hits h, q
    ORDER BY lower(h.display_name),
             (CASE WHEN lower(h.display_name) = q.s THEN 0
                   WHEN lower(h.display_name) LIKE q.s || '%' THEN 1 ELSE 2 END)
  ) t
  ORDER BY t.rank, lower(t.display_name)
  LIMIT greatest(1, least(coalesce(p_limit, 25), 60));
$$;

-- ── A2 · "-" is not a group ─────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.fn_classify_commodity(p_name text)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_q        text := lower(btrim(coalesce(p_name, '')));
  v_regime   text := NULL;
  v_official text := NULL;
  v_market   text := NULL;
  v_group    text := NULL;
  v_un       text := NULL;
  v_css_code text := NULL;
  v_note     text := NULL;
  r          record;
BEGIN
  IF v_q = '' THEN
    RETURN jsonb_build_object('matched', false);
  END IF;

  -- 1) market-name resolver layer (exact, case-insensitive)
  SELECT * INTO r FROM public.market_names mn WHERE lower(mn.market_name) = v_q LIMIT 1;
  IF FOUND THEN
    v_market := r.market_name; v_regime := r.regime::text;
    v_official := r.code; v_group := nullif(btrim(r.group_or_cat), '-'); v_note := r.note;
  END IF;

  -- 2) direct hit in the regime tables (also enriches a resolver hit)
  IF v_regime IS NULL OR v_regime = 'GRAIN' THEN
    SELECT * INTO r FROM public.grain_list g
    WHERE lower(g.market_name) = lower(coalesce(v_official, p_name)) AND g.is_active LIMIT 1;
    IF FOUND THEN
      v_regime := 'GRAIN'; v_official := r.market_name;
      v_group := coalesce(v_group, 'GRAIN'); v_note := coalesce(v_note, r.requirement);
    END IF;
  END IF;

  IF v_regime IS NULL OR v_regime = 'IMSBC' THEN
    SELECT * INTO r FROM public.imsbc_codes i
    WHERE lower(i.bcsn) = lower(coalesce(v_official, p_name)) AND i.is_active LIMIT 1;
    IF NOT FOUND AND v_regime IS NULL THEN
      SELECT * INTO r FROM public.imsbc_codes i
      WHERE lower(i.bcsn) LIKE lower(p_name) || '%' AND i.is_active
      ORDER BY length(i.bcsn) LIMIT 1;
    END IF;
    IF r.bcsn IS NOT NULL THEN
      v_regime := 'IMSBC'; v_official := r.bcsn;
      v_group := r.imsbc_group; v_un := r.un_number; v_note := coalesce(v_note, r.notes);
    END IF;
  END IF;

  IF v_regime IS NULL OR v_regime = 'CSS' THEN
    SELECT * INTO r FROM public.css_categories c
    WHERE (c.code = coalesce(v_official, '') OR lower(c.name) = v_q
           OR v_q = ANY (SELECT lower(a) FROM unnest(coalesce(c.market_aliases, '{}')) a))
      AND c.is_active
    ORDER BY c.sort_order LIMIT 1;
    IF FOUND THEN
      v_regime := 'CSS'; v_css_code := r.code;
      v_official := coalesce(v_official, r.name); v_group := coalesce(v_group, r.code);
      v_note := coalesce(v_note, r.definition);
    END IF;
  END IF;

  IF v_regime IS NULL THEN
    RETURN jsonb_build_object('matched', false, 'regime', 'UNMAPPED');
  END IF;

  -- UN number may also be embedded in the shipping name ("… UN 1395")
  IF v_un IS NULL THEN
    v_un := (SELECT (regexp_match(coalesce(v_official, p_name), 'UN\s?(\d{4})', 'i'))[1]);
  END IF;

  RETURN jsonb_build_object(
    'matched', true,
    'regime', v_regime,
    'official_name', v_official,
    'market_name', v_market,
    'group_or_cat', v_group,
    'css_category', v_css_code,
    'un_number', v_un,
    'is_dg', v_un IS NOT NULL,
    -- MHB: flagged in the shipping name, or group B without a UN listing
    'is_mhb', (coalesce(v_official, p_name) ~* '\mMHB\M')
              OR (v_regime = 'IMSBC' AND coalesce(v_group,'') ~ 'B' AND v_un IS NULL),
    -- Group A solid bulk may liquefy (TML/moisture certificate at load)
    'liquefaction', v_regime = 'IMSBC' AND coalesce(v_group,'') ~ 'A',
    'is_grain', v_regime = 'GRAIN',
    'is_break_bulk', v_regime = 'CSS',
    'note', v_note
  );
END;
$$;

-- ═══ STAGE B BEGINS (composed by gen_rules_migration.py) ═══

-- ════════════════════════════════════════════════════════════════════════
-- STAGE B · the engine: a rule change is previewed, applied as a version, re-classifies its listings, and can
-- be reverted (owner rulings, 25 Nov 2026)
--
-- Why an engine is needed at all: editing public.commodities re-classifies nothing. The listing trigger
-- (fn_cl_classify) leaves an UPDATE alone unless one of the listing's own classification columns changed, and
-- the resolver reads the listing's STORED cargo type as "what the source stated" — true the first time, false
-- ever after, because staging and the trigger store the DERIVED type. A naive re-run therefore keeps the old
-- answer (Sugar moved from CSS to IMSBC would leave every Sugar listing Break Bulk under CSS-12).
--
--   fn_cl_stated_cargo_type       the stored type counts as "stated" only where the resolver itself kept a
--                                 stated type (VERIFY_PACKING, MULTI_PARCEL, UNMAPPED) or never ran
--   fn_resolve_cargo_class_core   T2–T5 of the resolver, taking the commodity ROW — so a patched commodity can
--                                 be simulated without writing. fn_resolve_cargo_class keeps its signature and
--                                 its T1 lookup and calls the core: behaviour is unchanged
--   fn_commodity_rule_normalise   one validation of a patch: closed sets, alias uniqueness, the legacy columns
--                                 derived in ONE place
--   fn_commodity_rule_preview     what a patch would do to the commodity's listings. Writes nothing
--   fn_commodity_rule_apply       create / edit / rename / aliases / retire / reactivate, as one version
--   fn_commodity_reresolve        the listings of a commodity brought to what the rule now says
--   fn_market_names_rebuild_for   public.market_names kept equal to the catalogue (the Ledger still reads it)
--
-- Every function that writes a rule field raises asb.classification_writer (a depth, see fn_classification_writer)
-- when it starts and lowers it before it returns; the guard trigger of section B3 refuses such a write while
-- the depth is zero — that is, from anywhere else.
-- ════════════════════════════════════════════════════════════════════════

-- ── B1 · groundwork ─────────────────────────────────────────────────────────
alter table public.commodities add column if not exists rule_rev integer not null default 0;
comment on column public.commodities.rule_rev is 'Counts the versioned changes of this commodity''s RULE (not of its sort order or notes). The editor sends the value it read; a different value means someone else changed the rule meanwhile and the save is refused.';

alter table public.classification_sync_audit add column if not exists after jsonb;
comment on column public.classification_sync_audit.after is 'What the change wrote (rule changes only). A revert restores a listing only while it still equals this.';

create or replace function public.fn_commodity_name_key(p_name text)
 returns text language sql immutable set search_path to ''
as $$ select btrim(regexp_replace(lower(coalesce(p_name, '')), '[^a-z0-9]+', ' ', 'g')) $$;
comment on function public.fn_commodity_name_key(text) is 'The catalogue-matching key of a commodity name: lower case, letters and digits, single spaces. The SQL mirror of commodityKey in lib/sync/commodity.ts.';
revoke all on function public.fn_commodity_name_key(text) from public, anon, authenticated;
grant execute on function public.fn_commodity_name_key(text) to service_role;

create or replace function public.fn_cl_stated_cargo_type(p_flags text[], p_cargo_type text, p_ref_version integer)
 returns text language sql immutable set search_path to ''
as $$
  select case when p_ref_version is null
                or coalesce(p_flags, '{}') && array['VERIFY_PACKING', 'MULTI_PARCEL', 'UNMAPPED']
              then p_cargo_type end
$$;
comment on function public.fn_cl_stated_cargo_type(text[], text, integer) is 'The cargo type a listing''s SOURCE stated, as far as the listing still knows it: its stored type when the resolver kept a stated type (VERIFY_PACKING, MULTI_PARCEL, UNMAPPED) or never resolved it; otherwise null — the stored type was derived and must not be fed back as evidence.';
revoke all on function public.fn_cl_stated_cargo_type(text[], text, integer) from public, anon, authenticated;
grant execute on function public.fn_cl_stated_cargo_type(text[], text, integer) to service_role;

-- The marker a versioned writer raises for the guard (B3). A depth, not a flag: a versioned function may call
-- another (a revert calls apply, apply calls the market-names rebuild), and the marker must stay up until the
-- outermost one returns. A function SET clause would scope it more simply, but the database owner role may not
-- set a custom parameter that way. An exception that leaves a function rolls the setting back with its
-- (sub)transaction.
create or replace function public.fn_classification_writer(p_delta integer)
 returns void language plpgsql volatile set search_path to ''
as $$
begin
  perform set_config('asb.classification_writer',
                     greatest(coalesce(nullif(current_setting('asb.classification_writer', true), '')::integer, 0) + p_delta, 0)::text, true);
end;
$$;
comment on function public.fn_classification_writer(integer) is 'Raises (+1) or lowers (-1) the transaction-local depth asb.classification_writer. While it is above zero the classification guard lets a write of a rule field through. Called only by the versioned rule functions.';
revoke all on function public.fn_classification_writer(integer) from public, anon, authenticated, service_role;

create or replace function public.fn_commodity_family_ids(p_id uuid)
 returns uuid[] language sql stable set search_path to ''
as $$
  with recursive f(id) as (
    select p_id
    union
    select m.id from public.commodities m join f on m.merged_into = f.id
  )
  select coalesce(array_agg(id), '{}') from f
$$;
comment on function public.fn_commodity_family_ids(uuid) is 'A commodity and every commodity merged into it, however deep — the ids a listing of that commodity can carry.';
revoke all on function public.fn_commodity_family_ids(uuid) from public, anon, authenticated;
grant execute on function public.fn_commodity_family_ids(uuid) to service_role;

create or replace function public.fn_classification_assert_super_actor(p_actor uuid)
 returns void language plpgsql stable security definer set search_path to ''
as $function$
begin
  if p_actor is null or not exists (
    select 1 from public.users u
     where u.id = p_actor and u.is_active
       and lower(coalesce(u.role, '')) = 'admin'
       and coalesce(u.admin_tier::text, 'super') = 'super'
  ) then
    raise exception 'CLASSIFICATION_AUTH: only the owner or a super admin can change a classification rule' using errcode = '42501';
  end if;
end;
$function$;
comment on function public.fn_classification_assert_super_actor(uuid) is 'Owner ruling of 25 Nov 2026: a classification rule is changed only by an active super admin (admin_tier super, or none — the owner). The same test as fn_matching_assert_super_actor.';
revoke all on function public.fn_classification_assert_super_actor(uuid) from public, anon, authenticated;
grant execute on function public.fn_classification_assert_super_actor(uuid) to service_role;

-- ── B1 · the resolver: lookup (T1) and core (T2–T5) ─────────────────────────
-- The core is the body of fn_resolve_cargo_class from "T2" to its last line, moved as it is; the only thing
-- that changes is where the commodity row comes from — a parameter instead of the lookup. The public function
-- keeps its signature, does the same lookup and calls the core: resolver_contract_smoke passes unchanged.
create or replace function public.fn_resolve_cargo_class_core(
  c                    public.commodities,
  p_commodity_name     text,
  p_packing_evidence   text,
  p_current_cargo_type text default null
)
 returns jsonb language plpgsql stable set search_path to ''
as $function$
declare
  v_name    text := btrim(coalesce(p_commodity_name, ''));
  v_packing text;
  v_packed  boolean := false;   -- packed in a form nothing states (see T2)
  v_regime  text;
  v_code    text;
  v_group   text;
  v_type    text;
  v_flags   text[] := '{}';
  v_version integer := public.fn_classification_ref_version();
begin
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
  if v_packing is null and p_current_cargo_type = 'Break Bulk' and (v_regime in ('IMSBC', 'GRAIN') or c.dry_css)
     and coalesce(c.default_packing, 'Unverified') in ('Bulk', 'Unverified') then   -- a packed default answers by itself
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
comment on function public.fn_resolve_cargo_class_core(public.commodities, text, text, text) is 'T2–T5 of the classification resolver for a commodity ROW (which may be a simulated one): packing, regime and code with the packing override, hazard group, derived cargo type, family. fn_resolve_cargo_class finds the row and calls this.';
revoke all on function public.fn_resolve_cargo_class_core(public.commodities, text, text, text) from public, anon, authenticated;
grant execute on function public.fn_resolve_cargo_class_core(public.commodities, text, text, text) to service_role;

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

  return public.fn_resolve_cargo_class_core(c, p_commodity_name, p_packing_evidence, p_current_cargo_type);
end;
$function$;

-- ── B1 · the history a reviewer reads ───────────────────────────────────────
create table if not exists public.classification_changes (
  id                    uuid primary key default gen_random_uuid(),
  seq                   bigint generated always as identity,
  commodity_id          uuid not null references public.commodities(id) on delete restrict,
  kind                  text not null check (kind in ('create', 'edit', 'rename', 'aliases', 'retire', 'reactivate', 'merge', 'revert', 'review')),
  fields                text[] not null default '{}',
  before                jsonb,
  after                 jsonb,
  note                  text,
  source                text not null default 'editor' check (source in ('editor', 'proposal', 'manual-review', 'revert')),
  ref_version           integer,
  other_commodity_id    uuid references public.commodities(id) on delete set null,
  listings_changed      integer not null default 0,
  listings_skipped      integer not null default 0,
  detail                jsonb not null default '{}'::jsonb,
  reverts_change_id     uuid references public.classification_changes(id),
  reverted_by_change_id uuid references public.classification_changes(id),
  actor                 uuid,
  created_at            timestamptz not null default clock_timestamp()
);
create index if not exists idx_classification_changes_commodity on public.classification_changes (commodity_id, seq desc);
comment on column public.classification_changes.seq is 'The order of the changes. Not the clock: several changes can share one transaction, and an id is random.';
comment on table public.classification_changes is 'One row per versioned change of a classification rule: what changed (fields, before, after), why (note), under which reference version, how many listings it re-classified. The History tab of Admin → Commodities. Listing before/after images are in classification_sync_audit under ''rule:<id>''. Service-role only.';
alter table public.classification_changes enable row level security;
revoke all on table public.classification_changes from public, anon, authenticated;
grant all on table public.classification_changes to service_role;

-- ── B1 · market_names equals the catalogue ──────────────────────────────────
-- The member Ledger still reads market_names (picker, classifier, multi-parcel posting). One function writes it
-- for a commodity: its name, its aliases, and the names of the commodities merged into it, all with the
-- commodity's regime / code / group. A name nothing claims any more is removed.
create or replace function public.fn_commodity_market_rows(p_ids uuid[])
 returns table (market_name text, regime public.cargo_regime_enum, code text, group_or_cat text, note text)
 language sql stable set search_path to ''
as $$
  with m as (
    select c.* from public.commodities c
     where c.id = any (p_ids) and c.is_active and c.merged_into is null and c.regime is not null
  ), names as (
    select m.id, m.canonical_name as name, m.ref_note as note, 0 as ord from m
    union all
    select m.id, btrim(a), 'alias of ' || m.canonical_name, 1 from m, unnest(coalesce(m.display_aliases, '{}')) a where btrim(a) <> ''
    union all
    select m.id, k.canonical_name, 'alias of ' || m.canonical_name, 2
      from m join public.commodities k on k.id <> m.id and k.id = any (public.fn_commodity_family_ids(m.id))
  )
  select distinct on (lower(n.name)) n.name, m.regime, m.official_code, coalesce(m.hazard_group, '-'), n.note
    from names n join m on m.id = n.id
   order by lower(n.name), n.ord
$$;
revoke all on function public.fn_commodity_market_rows(uuid[]) from public, anon, authenticated;
grant execute on function public.fn_commodity_market_rows(uuid[]) to service_role;

create or replace function public.fn_market_names_rebuild_for(p_ids uuid[], p_dropped text[] default null)
 returns integer language plpgsql volatile security definer set search_path to ''
as $$
declare n integer;
begin
  perform public.fn_classification_writer(1);    -- a versioned writer, for the guard: on while this runs
  -- a name that was dropped (an alias removed, a commodity retired) and that no active commodity claims now
  delete from public.market_names x
   where lower(x.market_name) in (select lower(btrim(d)) from unnest(coalesce(p_dropped, '{}')) d where btrim(d) <> '')
     and not exists (
       select 1 from public.commodities c
        where c.is_active and c.merged_into is null
          and exists (select 1 from public.fn_commodity_market_rows(array[c.id]) r where lower(r.market_name) = lower(x.market_name)));
  -- the same name under another spelling of its case would become a second row
  delete from public.market_names x
   using public.fn_commodity_market_rows(p_ids) r
   where lower(x.market_name) = lower(r.market_name) and x.market_name <> r.market_name;
  insert into public.market_names as x (market_name, regime, code, group_or_cat, note)
  select r.market_name, r.regime, r.code, r.group_or_cat, r.note from public.fn_commodity_market_rows(p_ids) r
  on conflict (market_name) do update
    set regime = excluded.regime, code = excluded.code, group_or_cat = excluded.group_or_cat, note = excluded.note
  where (x.regime, x.code, x.group_or_cat, x.note) is distinct from (excluded.regime, excluded.code, excluded.group_or_cat, excluded.note);
  get diagnostics n = row_count;
  perform public.fn_classification_writer(-1);
  return n;
end;
$$;
comment on function public.fn_market_names_rebuild_for(uuid[], text[]) is 'Brings public.market_names in step with the given commodities: one row per name, alias and merged name, with the commodity''s regime, code and group; names in p_dropped that nothing claims any more are removed. The only writer of market_names for a rule change.';
revoke all on function public.fn_market_names_rebuild_for(uuid[], text[]) from public, anon, authenticated;
grant execute on function public.fn_market_names_rebuild_for(uuid[], text[]) to service_role;

-- ── B1 · one validation of a patch ──────────────────────────────────────────
-- p_patch keys: canonical_name, regime, official_code, hazard_group, family, default_packing, dry_css, ref_note,
-- display_aliases (the WHOLE new list), is_active, cargo_type (MULTI-PARCEL only: its dominant type).
-- Returns { errors: [text], row: the commodity as it would be (every column), fields: [changed rule fields],
--           aliases_added: [text], aliases_removed: [text] }. Reads only.
create or replace function public.fn_commodity_rule_normalise(p_old public.commodities, p_patch jsonb, p_create boolean, p_exact boolean default false)
 returns jsonb language plpgsql stable set search_path to ''
as $function$
declare
  ALLOWED constant text[] := array['canonical_name', 'regime', 'official_code', 'hazard_group', 'family', 'default_packing', 'dry_css', 'ref_note', 'display_aliases', 'is_active', 'cargo_type'];
  v_errors  text[] := '{}';
  v_key     text;
  v_name    text;
  v_regime  text;
  v_code    text;
  v_group   text;
  v_family  text;
  v_packing text;
  v_dry     boolean;
  v_active  boolean;
  v_note    text;
  v_type    text;
  v_aliases text[];
  v_old_al  text[] := coalesce(p_old.display_aliases, '{}');
  v_row     jsonb;
  v_fields  text[] := '{}';
  v_clash   text;
  a         text;
  v_need    boolean := false;
begin
  for v_key in select jsonb_object_keys(coalesce(p_patch, '{}'::jsonb)) loop
    if not (v_key = any (ALLOWED)) then v_errors := array_append(v_errors, format('"%s" is not a rule field', v_key)); end if;
  end loop;

  v_name    := btrim(coalesce(p_patch->>'canonical_name', p_old.canonical_name, ''));
  v_regime  := upper(btrim(coalesce(p_patch->>'regime', p_old.regime::text, '')));
  v_code    := btrim(coalesce(p_patch->>'official_code', p_old.official_code, ''));
  v_group   := btrim(coalesce(p_patch->>'hazard_group', p_old.hazard_group, ''));
  v_family  := btrim(coalesce(p_patch->>'family', p_old.family, ''));
  v_packing := btrim(coalesce(p_patch->>'default_packing', p_old.default_packing, 'Unverified'));
  if p_patch ? 'dry_css' and lower(coalesce(p_patch->>'dry_css', '')) not in ('true', 'false', '') then
    v_errors := array_append(v_errors, '"traded as dry bulk" is yes or no');
  end if;
  if p_patch ? 'is_active' and lower(coalesce(p_patch->>'is_active', '')) not in ('true', 'false', '') then
    v_errors := array_append(v_errors, '"active" is yes or no');
  end if;
  v_dry     := coalesce(case lower(coalesce(p_patch->>'dry_css', '')) when 'true' then true when 'false' then false end, p_old.dry_css, false);
  v_active  := coalesce(case lower(coalesce(p_patch->>'is_active', '')) when 'true' then true when 'false' then false end, p_old.is_active, true);
  v_note    := case when p_patch ? 'ref_note' then nullif(btrim(coalesce(p_patch->>'ref_note', '')), '') else p_old.ref_note end;

  if v_name = '' then v_errors := array_append(v_errors, 'the commodity needs a name'); end if;
  if v_regime not in ('GRAIN', 'IMSBC', 'CSS', 'MULTI-PARCEL') then
    v_errors := array_append(v_errors, 'the regime is GRAIN, IMSBC, CSS or MULTI-PARCEL');
  end if;
  -- the code belongs to the regime: when the regime changes and no code comes with it, GRAIN and MULTI-PARCEL have
  -- only one, and any other regime must be given its own (an IMSBC commodity moved to CSS must not keep "CEMENT")
  if not p_create and p_old.regime is not null and v_regime is distinct from p_old.regime::text and not (p_patch ? 'official_code') then
    v_code := case v_regime when 'GRAIN' then 'GRAIN' when 'MULTI-PARCEL' then 'MULTI' else '' end;
    if v_code = '' then v_errors := array_append(v_errors, 'the regime changes — give the code that goes with it'); v_need := true; end if;
  end if;
  if v_regime = 'MULTI-PARCEL' and v_code = '' then v_code := 'MULTI'; end if;
  if v_code = '' and not v_need then v_errors := array_append(v_errors, 'the code is required (GRAIN, a CSS category, or the IMSBC schedule name)'); end if;
  if v_code <> '' and (p_create or p_patch ? 'official_code' or v_regime is distinct from p_old.regime::text) then
    if v_regime = 'GRAIN' and v_code <> 'GRAIN' then v_errors := array_append(v_errors, 'the code of a GRAIN commodity is GRAIN'); end if;
    if v_regime = 'CSS' and v_code !~ '^CSS-[0-9]{2}$' then v_errors := array_append(v_errors, 'the code of a CSS commodity is its CSS category (CSS-01 … CSS-12)'); end if;
  end if;
  if v_regime = 'IMSBC' then
    if v_group not in ('A', 'B', 'C', 'A and B') then v_errors := array_append(v_errors, 'an IMSBC commodity needs its group: A, B, C or A and B'); end if;
  else
    v_group := '-';                       -- a hazard group exists only under IMSBC
  end if;
  if not exists (select 1 from public.classification_families f where f.name = v_family) then
    v_errors := array_append(v_errors, 'choose one of the families');
  end if;
  if not exists (select 1 from public.packing_forms p where p.name = v_packing) then
    v_errors := array_append(v_errors, 'choose the default packing (Unverified when there is none)');
  end if;
  if v_regime <> 'CSS' then v_dry := false; end if;

  -- the dominant cargo type is a rule only for a combined cargo; everywhere else it is derived
  v_type := case
    when v_regime = 'MULTI-PARCEL' then coalesce(nullif(btrim(coalesce(p_patch->>'cargo_type', '')), ''), p_old.cargo_type::text, 'Dry Bulk')
    when v_regime in ('GRAIN', 'IMSBC') or v_dry then 'Dry Bulk'
    else 'Break Bulk' end;
  if v_type not in ('Dry Bulk', 'Break Bulk') then v_errors := array_append(v_errors, 'the cargo type is Dry Bulk or Break Bulk'); v_type := 'Dry Bulk'; end if;

  -- aliases: trimmed, no blanks, no repeats (whatever the case), never the commodity's own name
  if p_patch ? 'display_aliases' and jsonb_typeof(p_patch->'display_aliases') not in ('array', 'null') then
    v_errors := array_append(v_errors, 'the aliases must be a list');
    v_aliases := v_old_al;
  elsif p_patch ? 'display_aliases' and jsonb_typeof(p_patch->'display_aliases') = 'null' then
    v_aliases := '{}';                    -- "no aliases", as a commodity that never had any stores it
  elsif p_patch ? 'display_aliases' then
    select coalesce(array_agg(x.a order by x.ord), '{}') into v_aliases
      from (select distinct on (lower(btrim(e.a))) btrim(e.a) as a, e.ord
              from jsonb_array_elements_text(p_patch->'display_aliases') with ordinality as e(a, ord)
             where btrim(e.a) <> '' and lower(btrim(e.a)) <> lower(v_name)
             order by lower(btrim(e.a)), e.ord) x;
  else
    v_aliases := array(select x from unnest(v_old_al) x where lower(btrim(x)) <> lower(v_name));
  end if;
  -- a rename keeps the old name findable (a revert restores the list exactly as it was instead)
  if not p_create and not coalesce(p_exact, false) and p_old.canonical_name is not null and lower(p_old.canonical_name) <> lower(v_name)
     and not exists (select 1 from unnest(v_aliases) x where lower(x) = lower(p_old.canonical_name)) then
    v_aliases := v_aliases || p_old.canonical_name;
  end if;

  -- one name, one commodity: against every other commodity's name (retired ones included — the resolver finds
  -- a retired name by its name) and every other ACTIVE commodity's aliases; the plural of a name is the same name
  if v_active then
    for a in
      select x from unnest(
        case when p_create or not coalesce(p_old.is_active, false)
             then array[v_name] || v_aliases                                   -- new, or back in use: everything it answers to
             else (case when lower(coalesce(p_old.canonical_name, '')) <> lower(v_name) then array[v_name] else '{}'::text[] end)
                  || array(select n from unnest(v_aliases) n where not exists (select 1 from unnest(v_old_al) o where lower(btrim(o)) = lower(n)))
        end) x
    loop
      select o.canonical_name into v_clash
        from public.commodities o
       where o.id is distinct from p_old.id
         and not (o.id = any (public.fn_commodity_family_ids(coalesce(p_old.id, '00000000-0000-0000-0000-000000000000'::uuid))))
         and (   regexp_replace(public.fn_commodity_name_key(o.canonical_name), 's$', '') = regexp_replace(public.fn_commodity_name_key(a), 's$', '')
              or (o.is_active and exists (select 1 from unnest(coalesce(o.display_aliases, '{}')) oa
                                           where regexp_replace(public.fn_commodity_name_key(oa), 's$', '') = regexp_replace(public.fn_commodity_name_key(a), 's$', ''))))
       order by o.is_active desc, o.canonical_name
       limit 1;
      if v_clash is not null then
        v_errors := array_append(v_errors, format('"%s" is already a name of %s', a, v_clash));
        v_clash := null;
      end if;
    end loop;
  end if;

  v_row := coalesce(to_jsonb(p_old), '{}'::jsonb) || jsonb_build_object(
    'canonical_name', v_name, 'regime', v_regime, 'official_code', v_code, 'hazard_group', v_group, 'family', v_family,
    'default_packing', v_packing, 'dry_css', v_dry, 'ref_note', v_note, 'display_aliases', to_jsonb(v_aliases), 'is_active', v_active,
    -- the legacy columns, derived here and nowhere else
    'cargo_type', v_type,
    'imsbc_category', case v_group when 'A' then 'Cat_A' when 'A and B' then 'Cat_A' when 'B' then 'Cat_B' when 'C' then 'Cat_C' else 'Non_DG' end,
    'hazard_class', case v_group when 'A' then 'A' when 'A and B' then 'A' when 'B' then 'B' when 'C' then 'C' else null end,
    'is_grain', (v_regime = 'GRAIN'),
    'is_dg', (coalesce(p_old.is_dg, false) or v_code ~ 'UN \d{4}'),     -- never cleared by a rule change
    'category_label', v_family);

  for v_key in select unnest(array['canonical_name', 'regime', 'official_code', 'hazard_group', 'family', 'default_packing', 'dry_css', 'ref_note', 'display_aliases', 'is_active', 'cargo_type']) loop
    if p_create
       or (case when v_key = 'display_aliases'
                then coalesce(nullif(coalesce(to_jsonb(p_old), '{}'::jsonb)->v_key, 'null'::jsonb), '[]'::jsonb)
                else coalesce(to_jsonb(p_old), '{}'::jsonb)->v_key end) is distinct from (v_row->v_key) then
      v_fields := array_append(v_fields, v_key);
    end if;
  end loop;

  return jsonb_build_object(
    'errors', to_jsonb(v_errors), 'row', v_row, 'fields', to_jsonb(v_fields),
    'aliases_added', to_jsonb(array(select x from unnest(v_aliases) x where not exists (select 1 from unnest(v_old_al) o where lower(btrim(o)) = lower(x)))),
    'aliases_removed', to_jsonb(array(select btrim(o) from unnest(v_old_al) o where btrim(o) <> '' and not exists (select 1 from unnest(v_aliases) x where lower(x) = lower(btrim(o))))));
end;
$function$;
comment on function public.fn_commodity_rule_normalise(public.commodities, jsonb, boolean, boolean) is 'Validates a patch of a commodity''s classification rule and returns the commodity as it would be, with the legacy columns derived (the ONE derivation), the fields that change and the aliases added / removed. Reads only.';
revoke all on function public.fn_commodity_rule_normalise(public.commodities, jsonb, boolean, boolean) from public, anon, authenticated;
grant execute on function public.fn_commodity_rule_normalise(public.commodities, jsonb, boolean, boolean) to service_role;

-- ── B1 · what a listing would be under a given commodity row ────────────────
create or replace function public.fn_commodity_rule_outcome(p_c public.commodities, p_listing public.cargo_listings)
 returns jsonb language sql stable set search_path to ''
as $$
  select public.fn_resolve_cargo_class_core(
           p_c, (p_c).canonical_name, (p_listing).packaging_type,
           public.fn_cl_stated_cargo_type((p_listing).resolve_flags, (p_listing).cargo_type::text, (p_listing).ref_version))
$$;
revoke all on function public.fn_commodity_rule_outcome(public.commodities, public.cargo_listings) from public, anon, authenticated;
grant execute on function public.fn_commodity_rule_outcome(public.commodities, public.cargo_listings) to service_role;

create or replace function public.fn_cl_outcome_differs(p_listing public.cargo_listings, r jsonb)
 returns boolean language sql immutable set search_path to ''
as $$
  select (p_listing).commodity_name is distinct from r->>'master_name'
      or (p_listing).cargo_type::text is distinct from r->>'cargo_type'
      or coalesce((p_listing).is_grain_cargo, false) is distinct from coalesce((r->>'is_grain')::boolean, false)
      or (p_listing).css_category is distinct from r->>'css_category'
      or (p_listing).commodity_category is distinct from r->>'family'
      or (p_listing).packing is distinct from r->>'packing'
      or (p_listing).asb_regime::text is distinct from r->>'regime'
      or (p_listing).asb_code is distinct from r->>'code'
      or (p_listing).hazard_group is distinct from r->>'hazard_group'
      or coalesce((p_listing).resolve_flags, '{}') is distinct from coalesce(array(select jsonb_array_elements_text(r->'flags')), '{}')
$$;
revoke all on function public.fn_cl_outcome_differs(public.cargo_listings, jsonb) from public, anon, authenticated;
grant execute on function public.fn_cl_outcome_differs(public.cargo_listings, jsonb) to service_role;

-- ── B1 · preview: writes nothing ────────────────────────────────────────────
create or replace function public.fn_commodity_rule_preview(p_id uuid, p_patch jsonb)
 returns jsonb language plpgsql stable security definer set search_path to ''
as $function$
declare
  c_old public.commodities%rowtype;
  c_new public.commodities%rowtype;
  v     jsonb;
  v_ids uuid[];
  o     jsonb;
  -- the same two tests fn_commodity_rule_apply makes: does this change re-classify the commodity's listings,
  -- and which names does the commodity start answering to (the listings that carry them unmapped are linked)
  RULE_FIELDS constant text[] := array['regime', 'official_code', 'hazard_group', 'default_packing', 'dry_css', 'cargo_type', 'canonical_name', 'family', 'ref_note'];
  v_re    boolean;
  v_names text[];
begin
  if p_id is not null then
    select * into c_old from public.commodities where id = p_id;
    if not found then raise exception 'RULE: that commodity does not exist' using errcode = 'P0002'; end if;
  end if;
  v := public.fn_commodity_rule_normalise(c_old, p_patch, p_id is null);
  if jsonb_array_length(v->'errors') > 0 then
    -- nothing to simulate: an invalid rule (a regime outside the closed set, …) cannot even be read as a commodity
    return jsonb_build_object('errors', v->'errors', 'fields', v->'fields', 'aliases_added', v->'aliases_added', 'aliases_removed', v->'aliases_removed',
                              'rule_rev', coalesce(c_old.rule_rev, 0), 'listings', null, 'newly_matching', 0, 'staged_rows', 0);
  end if;
  c_new := jsonb_populate_record(c_old, v->'row');
  v_ids := case when p_id is null then '{}'::uuid[] else public.fn_commodity_family_ids(p_id) end;
  v_re  := p_id is not null and array(select jsonb_array_elements_text(v->'fields')) && RULE_FIELDS;
  v_names := case
    when p_id is null or not coalesce(c_old.is_active, false) then array[c_new.canonical_name] || coalesce(c_new.display_aliases, '{}')   -- new, or back in use
    when lower(c_old.canonical_name) <> lower(c_new.canonical_name) then array[c_new.canonical_name] || array(select jsonb_array_elements_text(v->'aliases_added'))   -- renamed
    else array(select jsonb_array_elements_text(v->'aliases_added')) end;

  select jsonb_build_object(
           'listings', count(*),
           'open', count(*) filter (where s.status in ('IN', 'PARTIAL')),
           -- would_change: what THIS change re-classifies — nothing when it touches no field a listing is classified by
           -- (an alias, a retirement). differs: every listing not at what the rule would say, whatever the change —
           -- what a revert, which always re-classifies, brings into line.
           'would_change', count(*) filter (where v_re and s.differs),
           'differs', count(*) filter (where s.differs),
           'cargo_type', count(*) filter (where v_re and s.cargo_type is distinct from s.r->>'cargo_type'),
           'grain', count(*) filter (where v_re and s.is_grain is distinct from coalesce((s.r->>'is_grain')::boolean, false)),
           'regime', count(*) filter (where v_re and (s.regime is distinct from s.r->>'regime' or s.code is distinct from s.r->>'code')),
           'packing', count(*) filter (where v_re and s.packing is distinct from s.r->>'packing'),
           'sample_refs', coalesce((jsonb_agg(s.ref order by s.created_at desc) filter (where v_re and s.differs and s.ref is not null)), '[]'::jsonb))
    into o
    from (select l.ref, l.status::text as status, l.created_at, l.cargo_type::text as cargo_type, coalesce(l.is_grain_cargo, false) as is_grain,
                 l.asb_regime::text as regime, l.asb_code as code, l.packing,
                 public.fn_commodity_rule_outcome(c_new, l) as r,
                 public.fn_cl_outcome_differs(l, public.fn_commodity_rule_outcome(c_new, l)) as differs
            from public.cargo_listings l
           where l.commodity_id = any (v_ids)) s;

  return jsonb_build_object(
    'errors', v->'errors', 'fields', v->'fields', 'aliases_added', v->'aliases_added', 'aliases_removed', v->'aliases_removed',
    'rule_rev', coalesce(c_old.rule_rev, 0),
    'row', (v->'row') - 'created_at' - 'updated_at',
    'listings', o || jsonb_build_object('sample_refs', coalesce((select jsonb_agg(x) from (select x from jsonb_array_elements(o->'sample_refs') x limit 5) q), '[]'::jsonb)),
    -- the names the commodity starts answering to (an added alias; the new name of a rename; every name of a new
    -- commodity or of one brought back into use): the listings that carry one and no commodity yet would be linked
    'newly_matching', (select count(*) from public.cargo_listings l
                        where l.commodity_id is null and c_new.is_active
                          and exists (select 1 from unnest(v_names) a
                                       where lower(btrim(l.commodity_name)) = lower(a) or split_part(l.identity_key, '|', 4) = 'N:' || public.fn_commodity_name_key(a))),
    'staged_rows', (select count(*) from public.sync_staged_row s join public.sync_batch b on b.id = s.batch_id
                     where s.sheet = 'cargo' and s.committed = false and b.status in ('draft', 'gated', 'gate_failed', 'partial', 'failed')
                       and s.payload->>'commodity_id' = any (select x::text from unnest(v_ids) x)));
end;
$function$;
comment on function public.fn_commodity_rule_preview(uuid, jsonb) is 'What a patch of a commodity''s rule would do: validation errors, the fields that change, and how many of its listings would change (cargo type, grain flag, regime/code, packing), with sample references. Simulates the patched commodity through the resolver core. Writes nothing.';
revoke all on function public.fn_commodity_rule_preview(uuid, jsonb) from public, anon, authenticated;
grant execute on function public.fn_commodity_rule_preview(uuid, jsonb) to service_role;

-- ── B1 · the listings of a commodity brought to what its rule says ──────────
-- One listing at a time, every trigger on (matches refresh through trg_matches_on_cargo; the classification
-- trigger recomputes the same values — the write is a fixed point of it). A listing whose result already equals
-- the rule is not touched. A listing some gate refuses is recorded as skipped, never forced.
create or replace function public.fn_commodity_reresolve(p_id uuid, p_label text, p_version integer)
 returns jsonb language plpgsql volatile security definer set search_path to '' set lock_timeout to '5s'
as $function$
declare
  c         public.commodities%rowtype;
  x         public.cargo_listings%rowtype;
  r         jsonb;
  v_before  jsonb;
  v_after   jsonb;
  v_changed integer := 0;
  v_type    integer := 0;
  v_grain   integer := 0;
  v_skipped jsonb := '[]'::jsonb;
begin
  select * into c from public.commodities where id = p_id;
  if not found then return jsonb_build_object('changed', 0, 'cargo_type', 0, 'grain', 0, 'skipped', v_skipped); end if;
  for x in
    select l.* from public.cargo_listings l
     where l.commodity_id = any (public.fn_commodity_family_ids(p_id))
     order by l.created_at, l.id
       for update of l
  loop
    r := public.fn_commodity_rule_outcome(c, x);
    continue when not coalesce((r->>'matched')::boolean, false);
    continue when not public.fn_cl_outcome_differs(x, r);
    begin
      v_before := jsonb_build_object(
        'commodity_id', x.commodity_id, 'commodity_name', x.commodity_name, 'cargo_type', x.cargo_type, 'is_grain_cargo', x.is_grain_cargo,
        'css_category', x.css_category, 'commodity_category', x.commodity_category, 'packaging_type', x.packaging_type, 'packing', x.packing,
        'asb_regime', x.asb_regime, 'asb_code', x.asb_code, 'hazard_group', x.hazard_group, 'resolve_flags', to_jsonb(x.resolve_flags),
        'ref_version', x.ref_version, 'identity_key', x.identity_key, 'identity_near', x.identity_near);
      update public.cargo_listings l
         set commodity_name = r->>'master_name', cargo_type = (r->>'cargo_type')::public.cargo_type_enum,
             is_grain_cargo = (r->>'is_grain')::boolean, css_category = r->>'css_category', commodity_category = r->>'family',
             packing = r->>'packing', asb_regime = (r->>'regime')::public.cargo_regime_enum, asb_code = r->>'code',
             hazard_group = r->>'hazard_group', resolve_flags = coalesce(array(select jsonb_array_elements_text(r->'flags')), '{}'),
             ref_version = p_version
       where l.id = x.id;
      select jsonb_build_object(
        'commodity_id', l.commodity_id, 'commodity_name', l.commodity_name, 'cargo_type', l.cargo_type, 'is_grain_cargo', l.is_grain_cargo,
        'css_category', l.css_category, 'commodity_category', l.commodity_category, 'packaging_type', l.packaging_type, 'packing', l.packing,
        'asb_regime', l.asb_regime, 'asb_code', l.asb_code, 'hazard_group', l.hazard_group, 'resolve_flags', to_jsonb(l.resolve_flags),
        'ref_version', l.ref_version, 'identity_key', l.identity_key, 'identity_near', l.identity_near)
        into v_after from public.cargo_listings l where l.id = x.id;
      insert into public.classification_sync_audit (sync_label, kind, key, before, after) values (p_label, 'listing', x.id::text, v_before, v_after);
      v_changed := v_changed + 1;
      if (v_before->>'cargo_type') is distinct from (v_after->>'cargo_type') then v_type := v_type + 1; end if;
      if coalesce((v_before->>'is_grain_cargo')::boolean, false) is distinct from coalesce((v_after->>'is_grain_cargo')::boolean, false) then v_grain := v_grain + 1; end if;
    exception when others then
      if sqlstate like '40%' or sqlstate = '55P03' then raise; end if;   -- a deadlock or a lock wait is not a refusal: the whole change fails and is tried again
      insert into public.classification_sync_audit (sync_label, kind, key, before) values (p_label, 'listing_skipped', x.id::text, jsonb_build_object('ref', x.ref, 'error', sqlerrm));
      v_skipped := v_skipped || jsonb_build_object('ref', x.ref, 'error', sqlerrm);
    end;
  end loop;
  return jsonb_build_object('changed', v_changed, 'cargo_type', v_type, 'grain', v_grain, 'skipped', v_skipped);
end;
$function$;
comment on function public.fn_commodity_reresolve(uuid, text, integer) is 'Re-classifies the listings of a commodity (and of the commodities merged into it) under its current rule. Only listings whose result differs are written, each with a before and an after image under p_label; a listing a gate refuses is recorded as listing_skipped. Internal to the rule functions.';
revoke all on function public.fn_commodity_reresolve(uuid, text, integer) from public, anon, authenticated;
grant execute on function public.fn_commodity_reresolve(uuid, text, integer) to service_role;

-- ── B1 · apply: one change, one version ─────────────────────────────────────
-- p_id null = a new commodity. p_expected_rev = the rule_rev the editor read (null = do not compare).
create or replace function public.fn_commodity_rule_apply(
  p_id uuid, p_patch jsonb, p_note text, p_expected_rev integer, p_actor uuid, p_source text default 'editor', p_reverts uuid default null
) returns jsonb language plpgsql volatile security definer set search_path to '' set lock_timeout to '5s'
as $function$
declare
  RULE_FIELDS constant text[] := array['regime', 'official_code', 'hazard_group', 'default_packing', 'dry_css', 'cargo_type', 'canonical_name', 'family', 'ref_note'];
  c_old     public.commodities%rowtype;
  c_new     public.commodities%rowtype;
  v         jsonb;
  v_fields  text[];
  v_added   text[];
  v_removed text[];
  v_change  uuid := gen_random_uuid();
  v_label   text;
  v_version integer;
  v_kind    text;
  v_res     jsonb := jsonb_build_object('changed', 0, 'cargo_type', 0, 'grain', 0, 'skipped', '[]'::jsonb);
  v_relink  integer := 0;
  v_queue   uuid[] := '{}';
  v_names   text[];
  l         record;
  v_before  jsonb;
  au        record;   -- an audit row of the change being reverted
  v_cur     jsonb;
  v_back    integer := 0;
  v_left    integer := 0;
  v_reheld  integer := 0;
  v_reopen  integer := 0;
  v_was     text[] := '{}';   -- the market names the commodity answered to before this change
  v_skip    jsonb;
begin
  perform public.fn_classification_writer(1);    -- a versioned writer, for the guard: on while this runs
  perform public.fn_classification_assert_super_actor(p_actor);
  if btrim(coalesce(p_note, '')) = '' then
    raise exception 'RULE: say why in the note — it is what the history shows' using errcode = '22023';
  end if;
  if length(p_note) > 1000 then raise exception 'RULE: the note is at most 1,000 characters' using errcode = '22023'; end if;
  -- one rule change at a time: alias uniqueness is a property of the whole catalogue
  perform pg_advisory_xact_lock(hashtext('asb.classification.rules'));

  if p_id is not null then
    select * into c_old from public.commodities where id = p_id for update;
    if not found then raise exception 'RULE: that commodity does not exist' using errcode = 'P0002'; end if;
    if c_old.merged_into is not null then
      raise exception 'RULE: "%" was merged into another commodity — undo the merge to edit it', c_old.canonical_name using errcode = '55000';
    end if;
    if p_expected_rev is not null and c_old.rule_rev <> p_expected_rev then
      raise exception 'RULE_STALE: this commodity''s rule was changed since you opened it — reload and look again' using errcode = '40001';
    end if;
  end if;

  v := public.fn_commodity_rule_normalise(c_old, p_patch, p_id is null, p_reverts is not null);
  if jsonb_array_length(v->'errors') > 0 then
    raise exception 'RULE_INVALID: %', (select string_agg(e, ' · ') from jsonb_array_elements_text(v->'errors') e) using errcode = '22023';
  end if;
  v_fields  := array(select jsonb_array_elements_text(v->'fields'));
  v_added   := array(select jsonb_array_elements_text(v->'aliases_added'));
  v_removed := array(select jsonb_array_elements_text(v->'aliases_removed'));
  if p_id is not null and cardinality(v_fields) = 0 then
    raise exception 'RULE: nothing changes' using errcode = '22023';
  end if;
  if p_id is not null and exists (
       select 1 from public.commodity_review_queue q
        where q.status = 'mapped' and q.resolution is not null and q.mapped_commodity_id = p_id
          and exists (select 1 from unnest(v_removed) rm where lower(rm) = lower(btrim(q.raw_name)))) then
    raise exception 'RULE: an alias that was mapped in Manual Review is taken back there — undo the mapping in Manual Review' using errcode = '55000';
  end if;

  v_label := 'rule:' || v_change::text;
  if p_id is not null then
    select coalesce(array_agg(w.market_name), '{}') into v_was from public.fn_commodity_market_rows(array[p_id]) w;
  end if;
  if p_id is null then
    insert into public.commodities
      (canonical_name, cargo_type, imsbc_category, is_dg, is_grain, regime, official_code, hazard_group, hazard_class,
       family, category_label, default_packing, dry_css, ref_note, display_aliases, is_active, rule_rev)
    select n.canonical_name, n.cargo_type, n.imsbc_category, n.is_dg, n.is_grain, n.regime, n.official_code, n.hazard_group, n.hazard_class,
           n.family, n.category_label, n.default_packing, n.dry_css, n.ref_note, n.display_aliases, n.is_active, 1
      from jsonb_populate_record(null::public.commodities, v->'row') n
    returning * into c_new;
    v_kind := 'create';
  else
    update public.commodities m
       set canonical_name = n.canonical_name, cargo_type = n.cargo_type, imsbc_category = n.imsbc_category, is_dg = n.is_dg,
           is_grain = n.is_grain, regime = n.regime, official_code = n.official_code, hazard_group = n.hazard_group,
           hazard_class = n.hazard_class, family = n.family, category_label = n.category_label, default_packing = n.default_packing,
           dry_css = n.dry_css, ref_note = n.ref_note, display_aliases = n.display_aliases, is_active = n.is_active,
           rule_rev = m.rule_rev + 1
      from jsonb_populate_record(c_old, v->'row') n
     where m.id = p_id
    returning m.* into c_new;
    v_kind := case
      when 'is_active' = any (v_fields) and not c_new.is_active then 'retire'
      when 'is_active' = any (v_fields) and c_new.is_active then 'reactivate'
      when 'canonical_name' = any (v_fields) then 'rename'
      when v_fields <@ array['display_aliases'] then 'aliases'
      else 'edit' end;
  end if;
  if p_reverts is not null then v_kind := 'revert'; end if;

  insert into public.classification_ref_versions (label, source, name_count, note, created_by)
  values ('rule-' || to_char(clock_timestamp(), 'YYYYMMDD-HH24MISS') || '-' || left(v_change::text, 8), p_source,
          (select count(*) from public.commodities where is_active),
          format('%s: %s — %s', v_kind, c_new.canonical_name, left(btrim(p_note), 200)), p_actor::text)
  returning version into v_version;

  insert into public.classification_changes (id, commodity_id, kind, fields, before, after, note, source, ref_version, actor, reverts_change_id)
  values (v_change, c_new.id, v_kind, v_fields,
          case when p_id is null then null else (select jsonb_object_agg(f, to_jsonb(c_old)->f) from unnest(v_fields) f) end,
          (select jsonb_object_agg(f, to_jsonb(c_new)->f) from unnest(v_fields) f),
          btrim(p_note), case when p_reverts is not null then 'revert' else p_source end, v_version, p_actor, p_reverts);

  -- market_names: the commodity's names as they are now. Every name it answered to before — its own, its aliases,
  -- the names of commodities merged into it — is offered for removal; one that it (or another active commodity)
  -- still answers to stays. So a rename that is reverted, an alias taken off, a retirement leave nothing behind.
  perform public.fn_market_names_rebuild_for(array[c_new.id], v_was || v_removed);

  -- A REVERT first puts back, exactly, the listings the reverted change wrote — while they still are as that
  -- change left them (identity and version aside: a sender linked since, or a later version, is not a conflict).
  -- The rule is already back, so the classification trigger agrees with what is restored. A listing that changed
  -- since is left to the re-classification below, which brings it to what the restored rule says.
  if p_reverts is not null then
    for au in
      select s.kind, s.key, s.before, s.after from public.classification_sync_audit s
       where s.sync_label = 'rule:' || p_reverts::text and s.kind in ('listing', 'listing_linked')
       order by s.id
    loop
      begin
        select to_jsonb(t) into v_cur
          from (select commodity_id, commodity_name, cargo_type, is_grain_cargo, css_category, commodity_category, packaging_type,
                       packing, asb_regime, asb_code, hazard_group, resolve_flags, ref_version, identity_key, identity_near
                  from public.cargo_listings where id = au.key::uuid) t;
        -- a listing the change LINKED goes back while it is still linked here, whatever a later edit made of its
        -- classification (it returns to its own name and its own stated type); a listing the change RE-CLASSIFIED
        -- goes back only while it still is as the change left it — otherwise the re-classification below decides
        if v_cur is null
           or (au.kind = 'listing_linked' and (v_cur->>'commodity_id') is distinct from c_new.id::text)
           or (au.kind = 'listing' and (v_cur - 'identity_key' - 'identity_near' - 'ref_version') is distinct from (au.after - 'identity_key' - 'identity_near' - 'ref_version')) then
          v_left := v_left + 1;
          continue;
        end if;
        update public.cargo_listings x
           set commodity_id = b.commodity_id, commodity_name = b.commodity_name, cargo_type = b.cargo_type,
               is_grain_cargo = b.is_grain_cargo, css_category = b.css_category, commodity_category = b.commodity_category,
               packaging_type = b.packaging_type, packing = b.packing, asb_regime = b.asb_regime, asb_code = b.asb_code,
               hazard_group = b.hazard_group, resolve_flags = b.resolve_flags, ref_version = v_version,
               -- only the commodity part of the identity goes back, and only where the change put it there
               identity_key  = case when au.kind = 'listing_linked'
                                    then public.fn_identity_swap(x.identity_key, 4, 'C:' || c_new.id::text, nullif(split_part(b.identity_key, '|', 4), ''))
                                    else x.identity_key end,
               identity_near = case when au.kind = 'listing_linked'
                                    then public.fn_identity_swap(x.identity_near, 2, 'C:' || c_new.id::text, nullif(split_part(b.identity_near, '|', 2), ''))
                                    else x.identity_near end
          from jsonb_populate_record(null::public.cargo_listings, au.before) b
         where x.id = au.key::uuid;
        insert into public.classification_sync_audit (sync_label, kind, key, before, after)
        select v_label, 'listing_restored', au.key, v_cur, to_jsonb(t)
          from (select commodity_id, commodity_name, cargo_type, is_grain_cargo, css_category, commodity_category, packaging_type,
                       packing, asb_regime, asb_code, hazard_group, resolve_flags, ref_version, identity_key, identity_near
                  from public.cargo_listings where id = au.key::uuid) t;
        v_back := v_back + 1;
      exception when others then
        if sqlstate like '40%' or sqlstate = '55P03' then raise; end if;   -- a deadlock or a lock wait is not a refusal: the whole change fails and is tried again
        insert into public.classification_sync_audit (sync_label, kind, key, before) values (v_label, 'listing_skipped', au.key, jsonb_build_object('error', sqlerrm));
        v_res := jsonb_set(v_res, '{skipped}', (v_res->'skipped') || jsonb_build_object('ref', au.key, 'error', sqlerrm));
      end;
    end loop;
    -- names the reverted change closed in Manual Review wait there again; rows it released are held again
    update public.commodity_review_queue q
       set status = 'pending', mapped_commodity_id = null, resolution = null, resolved_by = p_actor, resolved_at = now()
      from public.classification_changes ch
     where ch.id = p_reverts and q.id::text in (select jsonb_array_elements_text(coalesce(ch.detail->'queue_closed', '[]'::jsonb)))
       and q.status = 'mapped' and q.mapped_commodity_id = c_new.id;
    get diagnostics v_reopen = row_count;
    update public.sync_staged_row s
       set payload = s.raw->'_HELD_BEFORE'->'payload',
           raw = nullif(s.raw->'_HELD_BEFORE'->'raw', 'null'::jsonb),
           flags = coalesce(nullif(s.raw->'_HELD_BEFORE'->'flags', 'null'::jsonb), '[]'::jsonb),
           diff = nullif(s.raw->'_HELD_BEFORE'->'diff', 'null'::jsonb),
           classification = s.raw->'_HELD_BEFORE'->>'classification'
      from public.sync_batch b
     where b.id = s.batch_id and b.status in ('draft', 'gated', 'gate_failed', 'partial', 'failed')
       and s.sheet = 'cargo' and s.committed = false
       and s.raw->>'_RELEASED_BY' = p_reverts::text
       and jsonb_typeof(s.raw->'_HELD_BEFORE'->'payload') = 'object'
       and s.raw->'_HELD_BEFORE'->>'classification' is not null;
    get diagnostics v_reheld = row_count;
    update public.classification_changes set reverted_by_change_id = v_change where id = p_reverts;
    update public.classification_proposals set status = 'reverted', decided_at = clock_timestamp()
     where change_id = p_reverts and status = 'applied';
  end if;

  -- the listings already on this commodity follow the rule (a retired commodity keeps its links and its rule)
  if p_id is not null and (v_fields && RULE_FIELDS or p_reverts is not null) then
    v_skip := v_res->'skipped';
    v_res  := public.fn_commodity_reresolve(c_new.id, v_label, v_version);
    v_res  := jsonb_set(v_res, '{skipped}', v_skip || (v_res->'skipped'));
  end if;

  -- a name the editor had closed in Manual Review and that the commodity no longer answers to (an alias taken
  -- off, a retirement) waits there again — staging never queues a name twice, so nothing else would bring it back
  update public.commodity_review_queue q
     set status = 'pending', mapped_commodity_id = null, resolved_by = p_actor, resolved_at = now()
   where q.status = 'mapped' and q.resolution is null and q.mapped_commodity_id = c_new.id
     and (not c_new.is_active or exists (select 1 from unnest(v_removed) rm where lower(rm) = lower(btrim(q.raw_name))));

  -- names the commodity answers to from now on: listings that carried them unmapped are linked (the listing
  -- trigger classifies them), and a name waiting in Manual Review is closed
  v_names := case
    when p_id is null or not coalesce(c_old.is_active, false) then array[c_new.canonical_name] || coalesce(c_new.display_aliases, '{}')   -- new, or back in use
    when lower(c_old.canonical_name) <> lower(c_new.canonical_name) then array[c_new.canonical_name] || v_added                          -- renamed
    else v_added end;
  if c_new.is_active and cardinality(v_names) > 0 then
    for l in
      select x.id, x.ref from public.cargo_listings x
       where x.commodity_id is null
         and exists (select 1 from unnest(v_names) a
                      where lower(btrim(x.commodity_name)) = lower(a) or split_part(x.identity_key, '|', 4) = 'N:' || public.fn_commodity_name_key(a))
       order by x.created_at, x.id
         for update of x
    loop
      begin
        select to_jsonb(t) into v_before
          from (select commodity_id, commodity_name, cargo_type, is_grain_cargo, css_category, commodity_category, packaging_type,
                       packing, asb_regime, asb_code, hazard_group, resolve_flags, ref_version, identity_key, identity_near
                  from public.cargo_listings where id = l.id) t;
        update public.cargo_listings x
           set commodity_id   = c_new.id,
               packaging_type = case when coalesce(btrim(x.packaging_type), '') = '' and public.fn_packing_from_evidence(x.commodity_name) is not null
                                     then x.commodity_name else x.packaging_type end,
               identity_key   = case when split_part(x.identity_key, '|', 4) like 'N:%'
                                     then public.fn_identity_swap(x.identity_key, 4, split_part(x.identity_key, '|', 4), 'C:' || c_new.id::text)
                                     else x.identity_key end,
               identity_near  = case when split_part(x.identity_near, '|', 2) like 'N:%'
                                     then public.fn_identity_swap(x.identity_near, 2, split_part(x.identity_near, '|', 2), 'C:' || c_new.id::text)
                                     else x.identity_near end
         where x.id = l.id;
        insert into public.classification_sync_audit (sync_label, kind, key, before, after)
        select v_label, 'listing_linked', l.id::text, v_before, to_jsonb(t)
          from (select commodity_id, commodity_name, cargo_type, is_grain_cargo, css_category, commodity_category, packaging_type,
                       packing, asb_regime, asb_code, hazard_group, resolve_flags, ref_version, identity_key, identity_near
                  from public.cargo_listings where id = l.id) t;
        v_relink := v_relink + 1;
      exception when others then
        if sqlstate like '40%' or sqlstate = '55P03' then raise; end if;   -- a deadlock or a lock wait is not a refusal: the whole change fails and is tried again
        insert into public.classification_sync_audit (sync_label, kind, key, before) values (v_label, 'listing_skipped', l.id::text, jsonb_build_object('ref', l.ref, 'error', sqlerrm));
        v_res := jsonb_set(v_res, '{skipped}', (v_res->'skipped') || jsonb_build_object('ref', l.ref, 'error', sqlerrm));
      end;
    end loop;
    with closed as (
      update public.commodity_review_queue q
         set status = 'mapped', mapped_commodity_id = c_new.id, resolution = null, resolved_by = p_actor, resolved_at = now()
       where q.status = 'pending' and exists (select 1 from unnest(v_names) a where lower(btrim(q.raw_name)) = lower(a))
      returning q.id)
    select coalesce(array_agg(id), '{}') into v_queue from closed;
  end if;

  update public.classification_changes
     set listings_changed = (v_res->>'changed')::integer + v_relink + v_back,
         listings_skipped = jsonb_array_length(v_res->'skipped'),
         detail = jsonb_build_object('aliases_added', to_jsonb(v_added), 'aliases_removed', to_jsonb(v_removed), 'queue_closed', to_jsonb(v_queue),
                                     'listings_linked', v_relink, 'cargo_type_changed', (v_res->>'cargo_type')::integer, 'grain_changed', (v_res->>'grain')::integer,
                                     'listings_restored', v_back, 'listings_left', v_left, 'queue_reopened', v_reopen, 'rows_held_again', v_reheld)
   where id = v_change;

  perform public.fn_classification_writer(-1);
  return jsonb_build_object(
    'change_id', v_change, 'commodity_id', c_new.id, 'name', c_new.canonical_name, 'kind', v_kind, 'fields', to_jsonb(v_fields),
    'ref_version', v_version, 'rule_rev', c_new.rule_rev,
    'listings_changed', (v_res->>'changed')::integer, 'cargo_type_changed', (v_res->>'cargo_type')::integer, 'grain_changed', (v_res->>'grain')::integer,
    'listings_linked', v_relink, 'skipped', v_res->'skipped', 'names_added', to_jsonb(v_names), 'queue_closed', to_jsonb(v_queue),
    'listings_restored', v_back, 'listings_left', v_left, 'queue_reopened', v_reopen, 'rows_held_again', v_reheld,
    'staged', (select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'batch_id', s.batch_id, 'source', b.source)), '[]'::jsonb)
                 from public.sync_staged_row s join public.sync_batch b on b.id = s.batch_id
                where s.sheet = 'cargo' and s.committed = false and b.status in ('draft', 'gated', 'gate_failed', 'partial', 'failed')
                  and s.payload->>'commodity_id' = any (select x::text from unnest(public.fn_commodity_family_ids(c_new.id)) x)));
end;
$function$;
comment on function public.fn_commodity_rule_apply(uuid, jsonb, text, integer, uuid, text, uuid) is 'Admin → Commodities: one versioned change of a classification rule (create, edit, rename, aliases, retire, reactivate). Super admins only; a note is required; a stale edit is refused. Opens a reference version, records the change, keeps market_names in step, re-classifies the commodity''s listings that differ (before and after images under rule:<change id>) and links listings that carried a newly added name. Returns the staged rows of open batches that the application must re-classify and re-gate.';
revoke all on function public.fn_commodity_rule_apply(uuid, jsonb, text, integer, uuid, text, uuid) from public, anon, authenticated;
grant execute on function public.fn_commodity_rule_apply(uuid, jsonb, text, integer, uuid, text, uuid) to service_role;

-- ── B2 · revert ─────────────────────────────────────────────────────────────
-- A revert is a rule change like any other: the fields the change touched go back to what they were (only
-- those — a later edit of the sort order, or of another field, is not undone), as one more version with its own
-- history row. The listings that change wrote are restored exactly while they still are as it left them; every
-- other listing of the commodity — one that arrived since, one that changed since — is brought to what the
-- restored rule says, so none is left classified under a rule that no longer exists.
--   · blocked by a LATER change of the same fields that is still in force (revert that one first)
--   · a revert is not reverted: make the change again in the editor
--   · a commodity that was created is retired, not un-created; a Manual Review mapping is undone there
create or replace function public.fn_commodity_rule_revert(p_change_id uuid, p_note text, p_actor uuid)
 returns jsonb language plpgsql volatile security definer set search_path to '' set lock_timeout to '5s'
as $function$
declare
  ch      public.classification_changes%rowtype;
  v_block record;
begin
  perform public.fn_classification_assert_super_actor(p_actor);
  perform pg_advisory_xact_lock(hashtext('asb.classification.rules'));
  select * into ch from public.classification_changes where id = p_change_id for update;
  if not found then raise exception 'RULE_REVERT: that change does not exist' using errcode = 'P0002'; end if;
  if ch.reverted_by_change_id is not null then
    raise exception 'RULE_REVERT: this change was already reverted' using errcode = '55000';
  end if;
  if ch.kind = 'revert' then
    raise exception 'RULE_REVERT: a revert is not reverted — make the change again in the editor' using errcode = '55000';
  elsif ch.kind = 'create' then
    raise exception 'RULE_REVERT: a commodity that was created is retired, not un-created — retire it instead' using errcode = '55000';
  elsif ch.kind = 'review' then
    raise exception 'RULE_REVERT: this change was made in Manual Review — undo the mapping there' using errcode = '55000';
  elsif ch.kind = 'merge' then
    return public.fn_commodity_unmerge(p_change_id, p_note, p_actor);
  end if;

  if exists (select 1 from jsonb_each(coalesce(ch.before, '{}'::jsonb)) k
              where k.key in ('regime', 'official_code', 'family', 'default_packing', 'canonical_name') and k.value = 'null'::jsonb) then
    raise exception 'RULE_REVERT: before this change the commodity had no regime, code, family or packing — a rule cannot go back to having none; retire the commodity instead' using errcode = '55000';
  end if;

  select x.kind, x.created_at into v_block
    from public.classification_changes x
   where x.commodity_id = ch.commodity_id and x.id <> ch.id
     and x.seq > ch.seq
     and x.reverted_by_change_id is null and x.kind <> 'revert'
     and (x.fields && ch.fields or x.kind = 'merge')
   order by x.seq desc
   limit 1;
  if found then
    raise exception 'RULE_REVERT: a later change (% of %) touched the same fields and is still in force — revert that one first',
      v_block.kind, to_char(v_block.created_at, 'DD Mon YYYY HH24:MI') using errcode = '55000';
  end if;

  return public.fn_commodity_rule_apply(ch.commodity_id, ch.before, p_note, null, p_actor, 'revert', p_change_id);
end;
$function$;
comment on function public.fn_commodity_rule_revert(uuid, text, uuid) is 'Admin → Commodities → History → Revert: puts the fields a change touched back (as one more version), restores the listings it wrote while they still are as it left them, re-classifies every other listing of the commodity under the restored rule, reopens the Manual Review names it closed and holds again the rows it released. A merge is reverted by fn_commodity_unmerge.';
revoke all on function public.fn_commodity_rule_revert(uuid, text, uuid) from public, anon, authenticated;
grant execute on function public.fn_commodity_rule_revert(uuid, text, uuid) to service_role;

-- ── B2 · merge: two commodities for one thing become one ────────────────────
-- The one that goes is retired and points at the one that stays (merged_into); commodities merged into it
-- earlier follow it, so no chain is left; its aliases become aliases of the one that stays (the resolver only
-- reads the aliases of active commodities). Its listings move — commodity, the commodity part of their
-- identity, and their classification under the rule of the one that stays — each with a before and an after
-- image. Listings that end up sharing an identity are REPORTED, never merged.
create or replace function public.fn_commodity_merge(p_from uuid, p_into uuid, p_note text, p_actor uuid)
 returns jsonb language plpgsql volatile security definer set search_path to '' set lock_timeout to '5s'
as $function$
declare
  f          public.commodities%rowtype;
  t          public.commodities%rowtype;
  x          public.cargo_listings%rowtype;
  r          jsonb;
  v_change   uuid := gen_random_uuid();
  v_label    text := 'rule:' || v_change::text;
  v_version  integer;
  v_from_ids uuid[];
  v_children uuid[];
  v_moved    text[];
  v_before   jsonb;
  v_after    jsonb;
  v_changed  integer := 0;
  v_type     integer := 0;
  v_skipped  jsonb := '[]'::jsonb;
  v_keys     text[] := '{}';
  v_queue    jsonb;
  v_staged   jsonb;
  v_clash    text;
begin
  perform public.fn_classification_writer(1);    -- a versioned writer, for the guard: on while this runs
  perform public.fn_classification_assert_super_actor(p_actor);
  if btrim(coalesce(p_note, '')) = '' then raise exception 'RULE: say why in the note — it is what the history shows' using errcode = '22023'; end if;
  if p_from is null or p_into is null or p_from = p_into then
    raise exception 'RULE_MERGE: choose two different commodities' using errcode = '22023';
  end if;
  perform pg_advisory_xact_lock(hashtext('asb.classification.rules'));
  select * into f from public.commodities where id = p_from for update;
  if not found then raise exception 'RULE_MERGE: the commodity to merge does not exist' using errcode = 'P0002'; end if;
  select * into t from public.commodities where id = p_into for update;
  if not found then raise exception 'RULE_MERGE: the commodity that stays does not exist' using errcode = 'P0002'; end if;
  if f.merged_into is not null then raise exception 'RULE_MERGE: "%" is already merged into another commodity', f.canonical_name using errcode = '55000'; end if;
  if t.merged_into is not null or not t.is_active or t.regime is null or t.regime::text = 'UNMAPPED' then
    raise exception 'RULE_MERGE: the commodity that stays must be active, classified and not itself merged' using errcode = '55000';
  end if;

  v_from_ids := public.fn_commodity_family_ids(p_from);
  select coalesce(array_agg(k.id), '{}') into v_children from public.commodities k where k.merged_into = p_from;
  select coalesce(array_agg(a.x), '{}') into v_moved
    from (select distinct on (lower(btrim(al))) btrim(al) as x
            from unnest(coalesce(f.display_aliases, '{}')) al
           where btrim(al) <> '' and lower(btrim(al)) <> lower(t.canonical_name)
             and not exists (select 1 from unnest(coalesce(t.display_aliases, '{}')) ta where lower(btrim(ta)) = lower(btrim(al)))
           order by lower(btrim(al))) a;

  select o.canonical_name || ' ("' || mv || '")' into v_clash
    from unnest(v_moved) mv
    join public.commodities o on o.id <> p_into and not (o.id = any (v_from_ids)) and o.is_active
     and (lower(o.canonical_name) = lower(mv) or exists (select 1 from unnest(coalesce(o.display_aliases, '{}')) oa where lower(btrim(oa)) = lower(mv)))
   limit 1;
  if v_clash is not null then
    raise exception 'RULE_MERGE: an alias of "%" is by now a name of % — take it off one of them first', f.canonical_name, v_clash using errcode = '55000';
  end if;

  update public.commodities set merged_into = p_into where merged_into = p_from;
  update public.commodities set merged_into = p_into, is_active = false, rule_rev = rule_rev + 1 where id = p_from;
  update public.commodities set display_aliases = coalesce(display_aliases, '{}') || v_moved, rule_rev = rule_rev + 1 where id = p_into returning * into t;

  insert into public.classification_ref_versions (label, source, name_count, note, created_by)
  values ('rule-' || to_char(clock_timestamp(), 'YYYYMMDD-HH24MISS') || '-' || left(v_change::text, 8), 'editor',
          (select count(*) from public.commodities where is_active),
          format('merge: %s into %s — %s', f.canonical_name, t.canonical_name, left(btrim(p_note), 200)), p_actor::text)
  returning version into v_version;
  insert into public.classification_changes (id, commodity_id, kind, fields, before, after, note, source, ref_version, other_commodity_id, actor)
  values (v_change, p_into, 'merge', array['merged_into', 'display_aliases'],
          jsonb_build_object('from', jsonb_build_object('canonical_name', f.canonical_name, 'is_active', f.is_active)),
          jsonb_build_object('from', jsonb_build_object('merged_into', p_into, 'is_active', false), 'aliases_moved', to_jsonb(v_moved)),
          btrim(p_note), 'editor', v_version, p_from, p_actor);
  perform public.fn_market_names_rebuild_for(array[p_into], null);

  for x in
    select l.* from public.cargo_listings l where l.commodity_id = any (v_from_ids) order by l.created_at, l.id for update of l
  loop
    r := public.fn_commodity_rule_outcome(t, x);
    begin
      v_before := jsonb_build_object(
        'commodity_id', x.commodity_id, 'commodity_name', x.commodity_name, 'cargo_type', x.cargo_type, 'is_grain_cargo', x.is_grain_cargo,
        'css_category', x.css_category, 'commodity_category', x.commodity_category, 'packaging_type', x.packaging_type, 'packing', x.packing,
        'asb_regime', x.asb_regime, 'asb_code', x.asb_code, 'hazard_group', x.hazard_group, 'resolve_flags', to_jsonb(x.resolve_flags),
        'ref_version', x.ref_version, 'identity_key', x.identity_key, 'identity_near', x.identity_near);
      update public.cargo_listings l
         set commodity_id = p_into,
             identity_key  = public.fn_identity_swap(l.identity_key, 4, 'C:' || x.commodity_id::text, 'C:' || p_into::text),
             identity_near = public.fn_identity_swap(l.identity_near, 2, 'C:' || x.commodity_id::text, 'C:' || p_into::text),
             commodity_name = r->>'master_name', cargo_type = (r->>'cargo_type')::public.cargo_type_enum,
             is_grain_cargo = (r->>'is_grain')::boolean, css_category = r->>'css_category', commodity_category = r->>'family',
             packing = r->>'packing', asb_regime = (r->>'regime')::public.cargo_regime_enum, asb_code = r->>'code',
             hazard_group = r->>'hazard_group', resolve_flags = coalesce(array(select jsonb_array_elements_text(r->'flags')), '{}'),
             ref_version = v_version
       where l.id = x.id;
      select jsonb_build_object(
        'commodity_id', l.commodity_id, 'commodity_name', l.commodity_name, 'cargo_type', l.cargo_type, 'is_grain_cargo', l.is_grain_cargo,
        'css_category', l.css_category, 'commodity_category', l.commodity_category, 'packaging_type', l.packaging_type, 'packing', l.packing,
        'asb_regime', l.asb_regime, 'asb_code', l.asb_code, 'hazard_group', l.hazard_group, 'resolve_flags', to_jsonb(l.resolve_flags),
        'ref_version', l.ref_version, 'identity_key', l.identity_key, 'identity_near', l.identity_near)
        into v_after from public.cargo_listings l where l.id = x.id;
      insert into public.classification_sync_audit (sync_label, kind, key, before, after) values (v_label, 'listing', x.id::text, v_before, v_after);
      v_changed := v_changed + 1;
      if (v_before->>'cargo_type') is distinct from (v_after->>'cargo_type') then v_type := v_type + 1; end if;
      if v_after->>'identity_key' is not null then v_keys := array_append(v_keys, v_after->>'identity_key'); end if;
    exception when others then
      if sqlstate like '40%' or sqlstate = '55P03' then raise; end if;   -- a deadlock or a lock wait is not a refusal: the whole change fails and is tried again
      insert into public.classification_sync_audit (sync_label, kind, key, before) values (v_label, 'listing_skipped', x.id::text, jsonb_build_object('ref', x.ref, 'error', sqlerrm));
      v_skipped := v_skipped || jsonb_build_object('ref', x.ref, 'error', sqlerrm);
    end;
  end loop;

  -- rows of open batches that carry the commodity that goes: they follow, marked so an unmerge can find them;
  -- the application re-classifies and re-gates them (their payload changed)
  with hit as (
    update public.sync_staged_row s
       set payload = s.payload || jsonb_build_object(
             'commodity_id', p_into,
             'identity_key', public.fn_identity_swap(s.payload->>'identity_key', 4, 'C:' || (s.payload->>'commodity_id'), 'C:' || p_into::text),
             'identity_near', public.fn_identity_swap(s.payload->>'identity_near', 2, 'C:' || (s.payload->>'commodity_id'), 'C:' || p_into::text)),
           raw = coalesce(s.raw, '{}'::jsonb) || jsonb_build_object(
                   'COMMODITY_ID', p_into::text,
                   '_MERGED', coalesce(s.raw->'_MERGED', '[]'::jsonb) || jsonb_build_object('by', v_change::text, 'from', s.payload->>'commodity_id'))
      from public.sync_batch b
     where b.id = s.batch_id and b.status in ('draft', 'gated', 'gate_failed', 'partial', 'failed')
       and s.sheet = 'cargo' and s.committed = false
       and s.payload->>'commodity_id' = any (select i::text from unnest(v_from_ids) i)
    returning s.id, s.batch_id, b.source)
  select coalesce(jsonb_agg(jsonb_build_object('id', h.id, 'batch_id', h.batch_id, 'source', h.source)), '[]'::jsonb) into v_staged from hit h;

  with moved as (
    update public.commodity_review_queue q set mapped_commodity_id = p_into
      from (select id, mapped_commodity_id as was from public.commodity_review_queue where mapped_commodity_id = any (v_from_ids) for update) o
     where q.id = o.id
    returning q.id, o.was)
  select coalesce(jsonb_agg(jsonb_build_object('id', m.id, 'was', m.was)), '[]'::jsonb) into v_queue from moved m;

  update public.classification_changes
     set listings_changed = v_changed, listings_skipped = jsonb_array_length(v_skipped),
         detail = jsonb_build_object('children', to_jsonb(v_children), 'aliases_moved', to_jsonb(v_moved), 'queue_repointed', v_queue,
                                     'cargo_type_changed', v_type, 'staged_moved', jsonb_array_length(v_staged))
   where id = v_change;

  perform public.fn_classification_writer(-1);
  return jsonb_build_object(
    'change_id', v_change, 'commodity_id', p_into, 'name', t.canonical_name, 'merged', f.canonical_name, 'kind', 'merge', 'ref_version', v_version,
    'aliases_moved', to_jsonb(v_moved), 'listings_changed', v_changed, 'cargo_type_changed', v_type, 'skipped', v_skipped,
    'staged', v_staged, 'twins', public.fn_cargo_identity_twins(v_keys, 50));
end;
$function$;
comment on function public.fn_commodity_merge(uuid, uuid, text, uuid) is 'Admin → Commodities → Merge: one commodity is retired into another (merged_into), its aliases and its listings move to the one that stays — listings are re-classified under that rule, each with a before and after image — rows of open batches and Manual Review entries follow. Returns the listings that now share an identity (nothing is merged) and the staged rows to re-gate.';
revoke all on function public.fn_commodity_merge(uuid, uuid, text, uuid) from public, anon, authenticated;
grant execute on function public.fn_commodity_merge(uuid, uuid, text, uuid) to service_role;

-- What an unmerge gives back is what the merge moved: the commodity, the commodities that had been merged into
-- it, its aliases, the listings the merge moved (while they are still on the commodity that stayed — exactly as
-- they were if nothing touched them since, otherwise classified by the rule of the commodity they return to),
-- the staged rows it marked, the Manual Review entries it repointed. A listing that arrived on the commodity that stays AFTER the
-- merge cannot be told apart from that commodity's own listings and stays there — the count is returned.
create or replace function public.fn_commodity_unmerge(p_change_id uuid, p_note text, p_actor uuid)
 returns jsonb language plpgsql volatile security definer set search_path to '' set lock_timeout to '5s'
as $function$
declare
  ch         public.classification_changes%rowtype;
  f          public.commodities%rowtype;
  t          public.commodities%rowtype;
  a          record;
  v_change   uuid := gen_random_uuid();
  v_label    text := 'rule:' || v_change::text;
  v_version  integer;
  v_moved    text[];
  v_children uuid[];
  v_cur      jsonb;
  v_back     integer := 0;
  v_left     integer := 0;
  v_skipped  jsonb := '[]'::jsonb;
  v_staged   jsonb;
  v_since    integer;
  x          public.cargo_listings%rowtype;
  r          jsonb;
  v_rederived integer := 0;
  v_was      text[];
begin
  perform public.fn_classification_writer(1);    -- a versioned writer, for the guard: on while this runs
  perform public.fn_classification_assert_super_actor(p_actor);
  if btrim(coalesce(p_note, '')) = '' then raise exception 'RULE: say why in the note — it is what the history shows' using errcode = '22023'; end if;
  perform pg_advisory_xact_lock(hashtext('asb.classification.rules'));
  select * into ch from public.classification_changes where id = p_change_id for update;
  if not found or ch.kind <> 'merge' then raise exception 'RULE_UNMERGE: that change is not a merge' using errcode = 'P0002'; end if;
  if ch.reverted_by_change_id is not null then raise exception 'RULE_UNMERGE: this merge was already undone' using errcode = '55000'; end if;
  select * into f from public.commodities where id = ch.other_commodity_id for update;
  select * into t from public.commodities where id = ch.commodity_id for update;
  if f.id is null or t.id is null or f.merged_into is distinct from t.id then
    raise exception 'RULE_UNMERGE: the commodity is no longer merged into that one (it was merged on from there) — undo the later merge first' using errcode = '55000';
  end if;

  select coalesce(array_agg(w.market_name), '{}') into v_was from public.fn_commodity_market_rows(array[t.id]) w;
  v_moved    := array(select jsonb_array_elements_text(coalesce(ch.detail->'aliases_moved', '[]'::jsonb)));
  v_children := array(select (jsonb_array_elements_text(coalesce(ch.detail->'children', '[]'::jsonb)))::uuid);
  update public.commodities set merged_into = null, is_active = coalesce((ch.before->'from'->>'is_active')::boolean, true), rule_rev = rule_rev + 1
   where id = f.id returning * into f;
  update public.commodities set merged_into = f.id where id = any (v_children) and merged_into = t.id;
  update public.commodities m
     set display_aliases = array(select al from unnest(coalesce(m.display_aliases, '{}')) al where not exists (select 1 from unnest(v_moved) mv where lower(mv) = lower(btrim(al)))),
         rule_rev = m.rule_rev + 1
   where m.id = t.id returning m.* into t;

  insert into public.classification_ref_versions (label, source, name_count, note, created_by)
  values ('rule-' || to_char(clock_timestamp(), 'YYYYMMDD-HH24MISS') || '-' || left(v_change::text, 8), 'revert',
          (select count(*) from public.commodities where is_active),
          format('unmerge: %s from %s — %s', f.canonical_name, t.canonical_name, left(btrim(p_note), 200)), p_actor::text)
  returning version into v_version;
  insert into public.classification_changes (id, commodity_id, kind, fields, before, after, note, source, ref_version, other_commodity_id, actor, reverts_change_id)
  values (v_change, t.id, 'revert', array['merged_into', 'display_aliases'], ch.after, ch.before, btrim(p_note), 'revert', v_version, f.id, p_actor, ch.id);
  perform public.fn_market_names_rebuild_for(array[t.id, f.id], v_was);

  for a in
    select s.key, s.before, s.after from public.classification_sync_audit s
     where s.sync_label = 'rule:' || ch.id::text and s.kind = 'listing' order by s.id
  loop
    begin
      select l.* into x from public.cargo_listings l where l.id = a.key::uuid for update;
      -- gone, or moved on to yet another commodity since: not this merge's to take back
      if not found or x.commodity_id is distinct from t.id then
        v_left := v_left + 1;
        continue;
      end if;
      v_cur := jsonb_build_object(
        'commodity_id', x.commodity_id, 'commodity_name', x.commodity_name, 'cargo_type', x.cargo_type, 'is_grain_cargo', x.is_grain_cargo,
        'css_category', x.css_category, 'commodity_category', x.commodity_category, 'packaging_type', x.packaging_type, 'packing', x.packing,
        'asb_regime', x.asb_regime, 'asb_code', x.asb_code, 'hazard_group', x.hazard_group, 'resolve_flags', to_jsonb(x.resolve_flags),
        'ref_version', x.ref_version, 'identity_key', x.identity_key, 'identity_near', x.identity_near);
      if (v_cur - 'identity_key' - 'identity_near' - 'ref_version') is not distinct from (a.after - 'identity_key' - 'identity_near' - 'ref_version') then
        -- still as the merge left it: its before-image, exactly
        update public.cargo_listings l
           set commodity_id = b.commodity_id, commodity_name = b.commodity_name, cargo_type = b.cargo_type,
               is_grain_cargo = b.is_grain_cargo, css_category = b.css_category, commodity_category = b.commodity_category,
               packing = b.packing, asb_regime = b.asb_regime, asb_code = b.asb_code, hazard_group = b.hazard_group,
               resolve_flags = b.resolve_flags, ref_version = v_version,
               identity_key  = public.fn_identity_swap(l.identity_key, 4, 'C:' || t.id::text, 'C:' || b.commodity_id::text),
               identity_near = public.fn_identity_swap(l.identity_near, 2, 'C:' || t.id::text, 'C:' || b.commodity_id::text)
          from jsonb_populate_record(null::public.cargo_listings, a.before) b
         where l.id = x.id;
      else
        -- re-classified since (the commodity that stayed was edited): it still goes back, classified by the rule of
        -- the commodity it returns to (the commodities merged into that one resolve to it)
        r := public.fn_commodity_rule_outcome(f, x);
        update public.cargo_listings l
           set commodity_id = (a.before->>'commodity_id')::uuid,
               identity_key  = public.fn_identity_swap(l.identity_key, 4, 'C:' || t.id::text, 'C:' || (a.before->>'commodity_id')),
               identity_near = public.fn_identity_swap(l.identity_near, 2, 'C:' || t.id::text, 'C:' || (a.before->>'commodity_id')),
               commodity_name = r->>'master_name', cargo_type = (r->>'cargo_type')::public.cargo_type_enum,
               is_grain_cargo = (r->>'is_grain')::boolean, css_category = r->>'css_category', commodity_category = r->>'family',
               packing = r->>'packing', asb_regime = (r->>'regime')::public.cargo_regime_enum, asb_code = r->>'code',
               hazard_group = r->>'hazard_group', resolve_flags = coalesce(array(select jsonb_array_elements_text(r->'flags')), '{}'),
               ref_version = v_version
         where l.id = x.id;
        v_rederived := v_rederived + 1;
      end if;
      insert into public.classification_sync_audit (sync_label, kind, key, before, after)
      select v_label, 'listing_restored', a.key, v_cur, to_jsonb(q)
        from (select commodity_id, commodity_name, cargo_type, is_grain_cargo, css_category, commodity_category, packaging_type,
                     packing, asb_regime, asb_code, hazard_group, resolve_flags, ref_version, identity_key, identity_near
                from public.cargo_listings where id = a.key::uuid) q;
      v_back := v_back + 1;
    exception when others then
      if sqlstate like '40%' or sqlstate = '55P03' then raise; end if;   -- a deadlock or a lock wait is not a refusal: the whole change fails and is tried again
      insert into public.classification_sync_audit (sync_label, kind, key, before) values (v_label, 'listing_skipped', a.key, jsonb_build_object('error', sqlerrm));
      v_skipped := v_skipped || jsonb_build_object('ref', a.key, 'error', sqlerrm);
    end;
  end loop;

  with hit as (
    update public.sync_staged_row s
       set payload = s.payload || jsonb_build_object(
             'commodity_id', s.raw->'_MERGED'->-1->>'from',
             'identity_key', public.fn_identity_swap(s.payload->>'identity_key', 4, 'C:' || t.id::text, 'C:' || (s.raw->'_MERGED'->-1->>'from')),
             'identity_near', public.fn_identity_swap(s.payload->>'identity_near', 2, 'C:' || t.id::text, 'C:' || (s.raw->'_MERGED'->-1->>'from'))),
           raw = s.raw || jsonb_build_object('COMMODITY_ID', s.raw->'_MERGED'->-1->>'from', '_MERGED', (s.raw->'_MERGED') - (jsonb_array_length(s.raw->'_MERGED') - 1))
      from public.sync_batch b
     where b.id = s.batch_id and b.status in ('draft', 'gated', 'gate_failed', 'partial', 'failed')
       and s.sheet = 'cargo' and s.committed = false
       and jsonb_typeof(s.raw->'_MERGED') = 'array' and s.raw->'_MERGED'->-1->>'by' = ch.id::text
    returning s.id, s.batch_id, b.source)
  select coalesce(jsonb_agg(jsonb_build_object('id', h.id, 'batch_id', h.batch_id, 'source', h.source)), '[]'::jsonb) into v_staged from hit h;

  update public.commodity_review_queue q
     set mapped_commodity_id = (o->>'was')::uuid
    from jsonb_array_elements(coalesce(ch.detail->'queue_repointed', '[]'::jsonb)) o
   where q.id = (o->>'id')::uuid and q.mapped_commodity_id = t.id;

  select count(*) into v_since from public.cargo_listings l where l.commodity_id = t.id and l.created_at > ch.created_at;
  update public.classification_changes set reverted_by_change_id = v_change where id = ch.id;
  update public.classification_changes
     set listings_changed = v_back, listings_skipped = jsonb_array_length(v_skipped),
         detail = jsonb_build_object('listings_restored', v_back, 'listings_rederived', v_rederived, 'listings_left', v_left, 'arrived_since', v_since, 'staged_moved', jsonb_array_length(v_staged))
   where id = v_change;

  perform public.fn_classification_writer(-1);
  return jsonb_build_object(
    'change_id', v_change, 'commodity_id', t.id, 'name', t.canonical_name, 'unmerged', f.canonical_name, 'kind', 'revert', 'ref_version', v_version,
    'listings_restored', v_back, 'listings_rederived', v_rederived, 'listings_left', v_left, 'arrived_since', v_since, 'skipped', v_skipped, 'staged', v_staged);
end;
$function$;
comment on function public.fn_commodity_unmerge(uuid, text, uuid) is 'Undoes a commodity merge: the retired commodity is active again with the commodities that had been merged into it and its own aliases, the listings the merge moved return to it while they still are as the merge left them, staged rows and Manual Review entries follow. Listings that arrived on the commodity that stays since the merge stay there (counted).';
revoke all on function public.fn_commodity_unmerge(uuid, text, uuid) from public, anon, authenticated;
grant execute on function public.fn_commodity_unmerge(uuid, text, uuid) to service_role;

-- ── B3 · the guard: the versioned functions are the only writers of a rule ──
-- Until now ANY admin seat could write public.commodities from the browser session (RLS "commodities: admin
-- all"), and five functions wrote the catalogue with no version: the Database view (edit / insert / delete),
-- the batch commit and its undo, the Data Quality fixes, the old Admin → Commodities actions. A write of a rule
-- field is now refused unless it comes from a versioned function, which raises the depth
-- asb.classification_writer while it runs (fn_classification_writer) and lowers it before it returns.
--
--   guarded on commodities   every INSERT and DELETE; an UPDATE that changes anything a rule reads — the name,
--                            the aliases, active / merged, the contract columns and the legacy columns derived
--                            from them. Sort order, stowage factor, UN number, IMO class and notes stay free.
--   guarded on market_names  everything: it is written only by fn_market_names_rebuild_for.
--
-- A DIRECT database session (a migration, the SQL editor, a scheduled job: no SET ROLE in effect) is not the
-- application and is not guarded — it is the owner of the database, and the repository's own rebuild and test
-- scripts load the catalogue that way. Every request of the application arrives through the API with a role
-- set (service_role, authenticated), SECURITY DEFINER functions included, and is guarded.
create or replace function public.fn_classification_guard()
 returns trigger language plpgsql set search_path to ''
as $function$
declare
  FREE constant text[] := array['sort_order', 'default_sf_m3t', 'un_number', 'imo_class', 'notes', 'is_mhb', 'is_marine_pollutant', 'updated_at'];
begin
  if coalesce(nullif(current_setting('asb.classification_writer', true), '')::integer, 0) > 0
     or coalesce(nullif(current_setting('role', true), ''), 'none') = 'none' then
    return case when tg_op = 'DELETE' then old else new end;
  end if;
  if tg_table_name = 'commodities' and tg_op = 'UPDATE' and (to_jsonb(new) - FREE) = (to_jsonb(old) - FREE) then
    return new;            -- nothing a rule reads has changed
  end if;
  raise exception 'CLASSIFICATION_GUARD: % on % refused — a classification rule is changed in Admin → Commodities, as a versioned change by the owner or a super admin; this write did not come from there', lower(tg_op), tg_table_name
    using errcode = '42501';
end;
$function$;
comment on function public.fn_classification_guard() is 'Refuses a write of a classification rule (commodities rule fields, all of market_names) that does not come from a versioned function (asb.classification_writer above zero). Direct database sessions — no role set — are not guarded.';
revoke all on function public.fn_classification_guard() from public, anon, authenticated;

drop trigger if exists trg_commodities_classification_guard on public.commodities;
create trigger trg_commodities_classification_guard
  before insert or update or delete on public.commodities
  for each row execute function public.fn_classification_guard();
drop trigger if exists trg_market_names_classification_guard on public.market_names;
create trigger trg_market_names_classification_guard
  before insert or update or delete on public.market_names
  for each row execute function public.fn_classification_guard();

-- ── B3 · the writers that stay, taught to pass the guard ────────────────────
-- Manual Review's mapping (20261125100000) is a versioned writer: it now says so, bumps the rule revision of
-- the commodity it touches (an editor holding the old revision must look again), and writes a history row of
-- kind 'review' — which its own undo removes, and which makes that undo refuse to delete a commodity the
-- editor has changed since.
create or replace function public.fn_commodity_review_resolve(
  p_id uuid, p_mode text, p_commodity_id uuid default null, p_new jsonb default null, p_name_key text default null, p_actor uuid default null
) returns jsonb language plpgsql volatile security definer set search_path to '' set lock_timeout to '5s'
as $$
declare
  q          public.commodity_review_queue%rowtype;
  c          public.commodities%rowtype;
  r          record;
  v_label    text := 'review:' || p_id::text;
  v_raw      text;
  v_name     text;
  v_family   text;
  v_regime   text;
  v_code     text;
  v_group    text;
  v_packing  text;
  v_dry_css  boolean;
  v_created  boolean := false;
  v_alias    boolean := false;
  v_hops     integer := 0;
  v_version  integer;
  v_before   jsonb;
  v_relinked integer := 0;
  v_types    integer := 0;
  v_skipped  jsonb := '[]'::jsonb;
  v_from     text := case when coalesce(p_name_key, '') <> '' then 'N:' || p_name_key end;
begin
  perform public.fn_classification_writer(1);    -- a versioned writer, for the guard of 20261126100000: on while this runs
  perform pg_advisory_xact_lock(hashtext('asb.classification.rules'));   -- one rule change at a time, the editor's included
  select * into q from public.commodity_review_queue where id = p_id for update;
  if not found then raise exception 'COMMODITY_MAP: that queue entry does not exist' using errcode = 'P0002'; end if;
  if q.status = 'mapped' then
    raise exception 'COMMODITY_MAP: this name is already mapped — undo the mapping first' using errcode = '55000';
  end if;
  v_raw := btrim(q.raw_name);
  if v_raw = '' then raise exception 'COMMODITY_MAP: the queued name is empty' using errcode = '22023'; end if;
  -- a mapping made again after an undo starts a clean set of before-images
  delete from public.classification_sync_audit where sync_label = v_label;

  if p_mode = 'alias' then
    select * into c from public.commodities where id = p_commodity_id;
    if not found then raise exception 'COMMODITY_MAP: choose the commodity this name belongs to' using errcode = '22023'; end if;
    while c.merged_into is not null and v_hops < 5 loop
      select * into c from public.commodities where id = c.merged_into;
      v_hops := v_hops + 1;
    end loop;
    if not c.is_active then
      raise exception 'COMMODITY_MAP: "%" is retired — choose an active commodity', c.canonical_name using errcode = '22023';
    end if;
    if c.regime is null or c.regime::text = 'UNMAPPED' then
      raise exception 'COMMODITY_MAP: "%" has no regime yet — it cannot classify anything', c.canonical_name using errcode = '22023';
    end if;

  elsif p_mode = 'new' then
    v_name    := btrim(coalesce(p_new->>'name', ''));
    v_family  := btrim(coalesce(p_new->>'family', ''));
    v_regime  := upper(btrim(coalesce(p_new->>'regime', '')));
    v_code    := btrim(coalesce(p_new->>'code', ''));
    v_group   := btrim(coalesce(p_new->>'hazard_group', ''));
    v_packing := btrim(coalesce(p_new->>'default_packing', ''));
    v_dry_css := coalesce((p_new->>'dry_css')::boolean, false);
    if v_name = '' then raise exception 'COMMODITY_MAP: the new commodity needs a name' using errcode = '22023'; end if;
    if not exists (select 1 from public.classification_families f where f.name = v_family) then
      raise exception 'COMMODITY_MAP: choose one of the 11 families' using errcode = '22023';
    end if;
    if v_regime not in ('GRAIN', 'IMSBC', 'CSS', 'MULTI-PARCEL') then
      raise exception 'COMMODITY_MAP: the regime is GRAIN, IMSBC, CSS or MULTI-PARCEL' using errcode = '22023';
    end if;
    if v_code = '' then raise exception 'COMMODITY_MAP: the code is required (e.g. GRAIN, CSS-12, or the IMSBC schedule name)' using errcode = '22023'; end if;
    if v_regime = 'IMSBC' then
      if v_group not in ('A', 'B', 'C', 'A and B') then
        raise exception 'COMMODITY_MAP: an IMSBC commodity needs its group — A, B, C or A and B' using errcode = '22023';
      end if;
    else
      v_group := '-';   -- a hazard group exists only under IMSBC
    end if;
    if not exists (select 1 from public.packing_forms p where p.name = v_packing) then
      raise exception 'COMMODITY_MAP: choose the default packing (Unverified when there is none)' using errcode = '22023';
    end if;
    if v_dry_css and v_regime <> 'CSS' then v_dry_css := false; end if;
    if exists (select 1 from public.commodities o
                where lower(o.canonical_name) = lower(v_name)
                   or exists (select 1 from unnest(coalesce(o.display_aliases, '{}')) a where lower(btrim(a)) = lower(v_name))) then
      raise exception 'COMMODITY_MAP: "%" is already in the catalogue — choose "another name for a commodity we hold"', v_name using errcode = '23505';
    end if;

    insert into public.commodities
      (canonical_name, cargo_type, imsbc_category, is_dg, is_grain, regime, official_code, hazard_group, hazard_class,
       family, category_label, default_packing, dry_css, ref_note, is_active)
    values
      (v_name,
       (case when v_regime in ('GRAIN', 'IMSBC') or v_dry_css then 'Dry Bulk' else 'Break Bulk' end)::public.cargo_type_enum,
       (case v_group when 'A' then 'Cat_A' when 'A and B' then 'Cat_A' when 'B' then 'Cat_B' when 'C' then 'Cat_C' else 'Non_DG' end)::public.imsbc_category_enum,
       coalesce(v_code ~ 'UN \d{4}', false), (v_regime = 'GRAIN'), v_regime::public.cargo_regime_enum, v_code, v_group,
       case v_group when 'A' then 'A' when 'B' then 'B' when 'C' then 'C' when 'A and B' then 'A' else null end,
       v_family, v_family, v_packing, v_dry_css, nullif(btrim(coalesce(p_new->>'note', '')), ''), true)
    returning * into c;
    v_created := true;
    insert into public.classification_sync_audit (sync_label, kind, key, before) values (v_label, 'commodity_created', c.id::text, null);
  else
    raise exception 'COMMODITY_MAP: the mode is alias or new' using errcode = '22023';
  end if;

  -- the queued name becomes a way the commodity is written (unless it IS its name)
  if lower(v_raw) <> lower(c.canonical_name)
     and not exists (select 1 from unnest(coalesce(c.display_aliases, '{}')) a where lower(btrim(a)) = lower(v_raw)) then
    if exists (select 1 from public.commodities o
                where o.id <> c.id
                  and (lower(o.canonical_name) = lower(v_raw)
                       or exists (select 1 from unnest(coalesce(o.display_aliases, '{}')) a where lower(btrim(a)) = lower(v_raw)))) then
      raise exception 'COMMODITY_MAP: "%" is already a name of another commodity', v_raw using errcode = '23505';
    end if;
    update public.commodities set display_aliases = coalesce(display_aliases, '{}') || v_raw where id = c.id;
    insert into public.classification_sync_audit (sync_label, kind, key, before) values (v_label, 'commodity_alias', c.id::text, null);
    v_alias := true;
  end if;

  -- market_names stays in step (the DQ rules and the Ledger's classifier still read it)
  with ins as (
    insert into public.market_names (market_name, regime, code, group_or_cat, note)
      select n.name, c.regime, c.official_code, c.hazard_group, n.note
        from (select c.canonical_name as name, c.ref_note as note
              union select v_raw, 'alias of ' || c.canonical_name where lower(v_raw) <> lower(c.canonical_name)) n
    on conflict (market_name) do nothing
    returning market_name
  )
  -- only what THIS mapping inserted is recorded, so the undo removes nothing that was there before
  insert into public.classification_sync_audit (sync_label, kind, key, before)
    select v_label, 'market_name_inserted', i.market_name, null from ins i;

  insert into public.classification_ref_versions (label, source, name_count, note, created_by)
  values ('review-' || to_char(clock_timestamp(), 'YYYYMMDD-HH24MISS') || '-' || left(p_id::text, 8), 'manual-review',
          (select count(*) from public.commodities where is_active),
          format('"%s" mapped to "%s" (%s)', v_raw, c.canonical_name, case when v_created then 'new commodity' else 'alias' end),
          coalesce(p_actor::text, 'manual review'))
  returning version into v_version;

  -- relink the live listings that carry the name. Every trigger runs: the classification trigger re-resolves
  -- the listing, matches refresh. A listing a gate refuses is skipped and reported.
  for r in
    select x.id, x.ref from public.cargo_listings x
     where x.commodity_id is null
       and (lower(btrim(x.commodity_name)) = lower(v_raw) or (v_from is not null and split_part(x.identity_key, '|', 4) = v_from))
     order by x.created_at, x.id
       for update of x
  loop
    begin
      select to_jsonb(t) into v_before
        from (select commodity_id, commodity_name, cargo_type, is_grain_cargo, css_category, commodity_category, packaging_type,
                     packing, asb_regime, asb_code, hazard_group, resolve_flags, ref_version, identity_key, identity_near
                from public.cargo_listings where id = r.id) t;
      update public.cargo_listings x
         set commodity_id   = c.id,
             packaging_type = case when coalesce(btrim(x.packaging_type), '') = '' and public.fn_packing_from_evidence(x.commodity_name) is not null
                                   then x.commodity_name else x.packaging_type end,
             -- the listing's OWN name part ("N:…"), whatever key the caller computed: a listing found by
             -- its wording and one found by its key both end up naming the commodity
             identity_key   = case when split_part(x.identity_key, '|', 4) like 'N:%'
                                   then public.fn_identity_swap(x.identity_key, 4, split_part(x.identity_key, '|', 4), 'C:' || c.id::text)
                                   else x.identity_key end,
             identity_near  = case when split_part(x.identity_near, '|', 2) like 'N:%'
                                   then public.fn_identity_swap(x.identity_near, 2, split_part(x.identity_near, '|', 2), 'C:' || c.id::text)
                                   else x.identity_near end
       where x.id = r.id;
      insert into public.classification_sync_audit (sync_label, kind, key, before) values (v_label, 'listing', r.id::text, v_before);
      v_relinked := v_relinked + 1;
      if (v_before->>'cargo_type') is distinct from (select x.cargo_type::text from public.cargo_listings x where x.id = r.id) then
        v_types := v_types + 1;
      end if;
    exception when others then
      v_skipped := v_skipped || jsonb_build_object('ref', r.ref, 'error', sqlerrm);
    end;
  end loop;

  -- the mapping is part of the commodity's history (Admin → Commodities → History); it is undone here, in
  -- Manual Review. The rule revision moves, so an editor holding the old one must look again.
  update public.commodities set rule_rev = rule_rev + 1 where id = c.id;
  insert into public.classification_changes (commodity_id, kind, fields, after, note, source, ref_version, listings_changed, listings_skipped, detail, actor)
  values (c.id, 'review', case when v_created then array['canonical_name', 'regime', 'official_code'] when v_alias then array['display_aliases'] else '{}'::text[] end,
          jsonb_build_object('mapped_name', v_raw, 'mode', p_mode), format('Manual Review: "%s" mapped (%s)', v_raw, p_mode), 'manual-review',
          v_version, v_relinked, jsonb_array_length(v_skipped), jsonb_build_object('queue_id', p_id), p_actor);
  -- market_names through its one writer too: a row that was already there with other values is corrected
  perform public.fn_market_names_rebuild_for(array[c.id], null);

  update public.commodity_review_queue
     set status = 'mapped', mapped_commodity_id = c.id, resolution = p_mode, resolved_by = p_actor, resolved_at = now()
   where id = p_id;

  perform public.fn_classification_writer(-1);
  return jsonb_build_object(
    'commodity_id', c.id, 'master_name', c.canonical_name, 'commodity_created', v_created, 'alias_added', v_alias,
    'ref_version', v_version, 'listings_relinked', v_relinked, 'cargo_type_changed', v_types, 'skipped', v_skipped);
end;
$$;

create or replace function public.fn_commodity_review_undo(p_id uuid, p_actor uuid default null)
 returns jsonb language plpgsql volatile security definer set search_path to '' set lock_timeout to '5s'
as $$
declare
  q           public.commodity_review_queue%rowtype;
  a           record;
  v_label     text := 'review:' || p_id::text;
  v_cid       uuid;
  v_created   boolean;
  v_on        boolean;
  v_restored  integer := 0;
  v_conflicts integer := 0;
  v_others    integer;
  v_reheld    integer := 0;
begin
  perform public.fn_classification_writer(1);    -- a versioned writer, for the guard of 20261126100000: on while this runs
  perform pg_advisory_xact_lock(hashtext('asb.classification.rules'));   -- one rule change at a time, the editor's included
  select * into q from public.commodity_review_queue where id = p_id for update;
  if not found then raise exception 'COMMODITY_UNDO: that queue entry does not exist' using errcode = 'P0002'; end if;
  if q.status <> 'mapped' or q.mapped_commodity_id is null then
    raise exception 'COMMODITY_UNDO: this name is not mapped' using errcode = '55000';
  end if;
  if q.resolution is null then
    raise exception 'COMMODITY_UNDO: this entry was resolved before mappings kept a before-image — it cannot be undone here' using errcode = '55000';
  end if;
  v_cid := q.mapped_commodity_id;
  v_created := exists (select 1 from public.classification_sync_audit where sync_label = v_label and kind = 'commodity_created' and key = v_cid::text);

  -- the rows of open batches this mapping released are held again, exactly as they were
  update public.sync_staged_row s
     set payload = s.raw->'_HELD_BEFORE'->'payload',
         raw = nullif(s.raw->'_HELD_BEFORE'->'raw', 'null'::jsonb),
         flags = coalesce(nullif(s.raw->'_HELD_BEFORE'->'flags', 'null'::jsonb), '[]'::jsonb),
         diff = nullif(s.raw->'_HELD_BEFORE'->'diff', 'null'::jsonb),
         classification = s.raw->'_HELD_BEFORE'->>'classification'
    from public.sync_batch b
   where b.id = s.batch_id and b.status in ('draft', 'gated', 'gate_failed', 'partial', 'failed')
     and s.sheet = 'cargo' and s.committed = false
     and s.raw->>'_RELEASED_BY' = p_id::text
     and jsonb_typeof(s.raw->'_HELD_BEFORE'->'payload') = 'object'
     and s.raw->'_HELD_BEFORE'->>'classification' is not null;
  get diagnostics v_reheld = row_count;

  if v_created then
    select count(*) into v_others from public.cargo_listings x
     where x.commodity_id = v_cid
       and not exists (select 1 from public.classification_sync_audit s where s.sync_label = v_label and s.kind = 'listing' and s.key = x.id::text);
    -- rows that can still be committed (a finished or undone batch's leftovers cannot)
    v_others := v_others + (select count(*) from public.sync_staged_row s join public.sync_batch b on b.id = s.batch_id
                             where s.committed = false and s.payload->>'commodity_id' = v_cid::text
                               and b.status in ('draft', 'gated', 'gate_failed', 'partial', 'failed', 'committing'));
    -- another queued name mapped onto the same commodity would be left pointing at nothing
    v_others := v_others + (select count(*) from public.commodity_review_queue o where o.mapped_commodity_id = v_cid and o.id <> p_id);
    -- the rules editor changed this commodity since (anything but this mapping's own history row)
    v_others := v_others + (select count(*) from public.classification_changes x
                             where x.commodity_id = v_cid and not (x.kind = 'review' and x.detail->>'queue_id' = p_id::text));
    if v_others > 0 then
      raise exception 'COMMODITY_UNDO: % other row(s) already use the commodity this mapping created — it cannot be removed. Retire or correct it in Admin → Commodities instead.', v_others using errcode = '55000';
    end if;
  end if;

  select g.tgenabled <> 'D' into v_on from pg_catalog.pg_trigger g
   where g.tgrelid = 'public.cargo_listings'::regclass and g.tgname = 'trg_cl_q_classify';
  if coalesce(v_on, false) then alter table public.cargo_listings disable trigger trg_cl_q_classify; end if;
  for a in select s.key, s.before from public.classification_sync_audit s where s.sync_label = v_label and s.kind = 'listing' order by s.id loop
    if not exists (select 1 from public.cargo_listings x where x.id = a.key::uuid and x.commodity_id = v_cid) then
      v_conflicts := v_conflicts + 1;      -- deleted, or given another commodity since: not ours to restore
      continue;
    end if;
    update public.cargo_listings x
       set commodity_id = b.commodity_id, commodity_name = b.commodity_name, cargo_type = b.cargo_type,
           is_grain_cargo = b.is_grain_cargo, css_category = b.css_category, commodity_category = b.commodity_category,
           packaging_type = b.packaging_type, packing = b.packing, asb_regime = b.asb_regime, asb_code = b.asb_code,
           hazard_group = b.hazard_group, resolve_flags = b.resolve_flags, ref_version = b.ref_version,
           -- only the commodity part goes back (to what the before-image had there); the sender part is whatever
           -- links and merges made of it since. No name part on record (no identity then) → left as it is.
           identity_key  = public.fn_identity_swap(x.identity_key, 4, 'C:' || v_cid::text, nullif(split_part(b.identity_key, '|', 4), '')),
           identity_near = public.fn_identity_swap(x.identity_near, 2, 'C:' || v_cid::text, nullif(split_part(b.identity_near, '|', 2), ''))
      from jsonb_populate_record(null::public.cargo_listings, a.before) b
     where x.id = a.key::uuid;
    v_restored := v_restored + 1;
  end loop;
  if coalesce(v_on, false) then alter table public.cargo_listings enable trigger trg_cl_q_classify; end if;


  -- the rules: the alias this mapping added, the market names it added, the commodity it created
  if exists (select 1 from public.classification_sync_audit where sync_label = v_label and kind = 'commodity_alias') then
    update public.commodities m
       set display_aliases = array(select x from unnest(coalesce(m.display_aliases, '{}')) x where lower(btrim(x)) <> lower(btrim(q.raw_name)))
     where m.id = v_cid;
  end if;
  delete from public.market_names m
   using public.classification_sync_audit s
   where s.sync_label = v_label and s.kind = 'market_name_inserted' and s.key = m.market_name;
  update public.commodity_review_queue
     set status = 'pending', mapped_commodity_id = null, resolution = null, resolved_by = p_actor, resolved_at = now()
   where id = p_id;
  -- this mapping's own history row goes with it (the Manual Review audit trail keeps the map and the unmap)
  delete from public.classification_changes x where x.commodity_id = v_cid and x.kind = 'review' and x.detail->>'queue_id' = p_id::text;
  update public.commodities set rule_rev = rule_rev + 1 where id = v_cid;
  if v_created then
    delete from public.commodities where id = v_cid;
  end if;

  insert into public.classification_ref_versions (label, source, name_count, note, created_by)
  values ('review-undo-' || to_char(clock_timestamp(), 'YYYYMMDD-HH24MISS') || '-' || left(p_id::text, 8), 'manual-review',
          (select count(*) from public.commodities where is_active),
          format('mapping of "%s" undone', btrim(q.raw_name)), coalesce(p_actor::text, 'manual review'));
  delete from public.classification_sync_audit where sync_label = v_label;

  perform public.fn_classification_writer(-1);
  return jsonb_build_object('listings_restored', v_restored, 'listings_left', v_conflicts, 'rows_held_again', v_reheld, 'commodity_removed', v_created);
end;
$$;

-- A batch undo restores cargo, vessels, ports and companies. It no longer restores a commodity row an old batch
-- wrote from the workbook's classification sheet: those audit rows are marked skipped (with the reason) and
-- counted — a rule is reverted in Admin → Commodities → History. Without this the guard would refuse the write
-- and with it the whole undo of every workbook batch that carried that sheet.
create or replace function public.undo_sync_batch(p_batch_id uuid, p_force boolean default false, p_actor text default null)
 returns jsonb
 language plpgsql volatile security definer set search_path to 'public'
as $function$
declare
  b           public.sync_batch%rowtype;
  a           record;
  v_current   jsonb;
  v_changed   text[];
  v_conflicts jsonb := '[]'::jsonb;
  v_cols      text;
  v_setclause text;
  v_reverted  int := 0;
  v_deleted   int := 0;
  v_n         int;
  v_lock_tables text[];
  v_lock_keys   text[];
  v_catalogue   int := 0;   -- commodity rows of the workbook's classification sheet: skipped, not restored
begin
  select * into b from public.sync_batch where id = p_batch_id for update;
  if not found then
    raise exception 'sync batch % not found', p_batch_id;
  end if;
  if not exists (select 1 from public.sync_commit_audit where batch_id = p_batch_id and undone_at is null) then
    raise exception 'BATCH_STATE: nothing to undo — this batch has no committed rows' using errcode = '55000';
  end if;

  -- H: all locks first, in the global order, so an undo and a commit that
  -- touch the same keys queue instead of deadlocking.
  select coalesce(array_agg(x.table_name order by x.table_name, x.business_key), '{}'::text[]),
         coalesce(array_agg(x.business_key order by x.table_name, x.business_key), '{}'::text[])
    into v_lock_tables, v_lock_keys
    from (select distinct c.table_name, c.business_key from public.sync_commit_audit c
           where c.batch_id = p_batch_id and c.undone_at is null and c.business_key is not null) x;
  perform public.fn_sync_lock_all(v_lock_tables, v_lock_keys);

  -- pass 1 · what changed since the commit? Nothing is written here. The
  -- rows are locked (advisory + FOR UPDATE) so the answer stays true in pass 2.
  for a in
    select * from public.sync_commit_audit
    where batch_id = p_batch_id and undone_at is null
    order by created_at desc, id desc
  loop
    continue when a.table_name in ('commodities', 'market_names');   -- not restored: see pass 2
    if not fn_sync_table_allowed(a.table_name) then
      raise exception 'undo target table % is not permitted', a.table_name;
    end if;
    perform fn_sync_row_lock(a.table_name, a.business_key);
    execute format('select to_jsonb(t) from public.%I t where t.%I::text = $1 for update', a.table_name, a.key_column)
      into v_current using a.business_key;
    if a.op = 'insert' then
      if v_current is null then continue; end if;          -- already gone: nothing to remove
      v_changed := fn_sync_row_conflicts(a.after, v_current);
    else
      if v_current is null then v_changed := array['(row deleted since the commit)'];
      else v_changed := fn_sync_row_conflicts(a.after, v_current); end if;
    end if;
    if coalesce(array_length(v_changed, 1), 0) > 0 then
      v_conflicts := v_conflicts || jsonb_build_object(
        'audit_id', a.id, 'table', a.table_name, 'key', a.business_key, 'op', a.op, 'changed', to_jsonb(v_changed));
    end if;
  end loop;

  if jsonb_array_length(v_conflicts) > 0 and not p_force then
    return jsonb_build_object('ok', false, 'reverted', 0, 'deleted', 0, 'forced', 0, 'conflicts', v_conflicts);
  end if;

  -- pass 2 · apply, newest first
  for a in
    select * from public.sync_commit_audit
    where batch_id = p_batch_id and undone_at is null
    order by created_at desc, id desc
  loop
    -- the commodity catalogue is not restored by a batch undo: a rule is reverted in Admin → Commodities →
    -- History, as a version. The audit row is closed with the reason, so the batch does not stay half undone.
    if a.table_name in ('commodities', 'market_names') then
      update public.sync_commit_audit
         set undone_at = now(), undone_by = p_actor,
             undo_conflict = jsonb_build_object('skipped', 'the commodity catalogue is not restored by a batch undo — revert the rule in Admin → Commodities → History')
       where id = a.id;
      v_catalogue := v_catalogue + 1;
      continue;
    end if;
    if a.op = 'insert' then
      execute format('delete from public.%I where %I::text = $1', a.table_name, a.key_column) using a.business_key;
      get diagnostics v_n = row_count;
      v_deleted := v_deleted + v_n;
    else
      select string_agg(quote_ident(k), ', '),
             string_agg(format('%I = excluded.%I', k, k), ', ') filter (where k <> a.key_column)
        into v_cols, v_setclause
      from jsonb_object_keys(a.before) k;
      execute format(
        'insert into public.%I (%s) select %s from jsonb_populate_record(null::public.%I, $1)
           on conflict (%I) do update set %s',
        a.table_name, v_cols, v_cols, a.table_name, a.key_column, v_setclause
      ) using a.before;
      v_reverted := v_reverted + 1;
    end if;
    update public.sync_commit_audit
       set undone_at = now(), undone_by = p_actor,
           undo_conflict = (select c from jsonb_array_elements(v_conflicts) c where (c->>'audit_id')::uuid = a.id)
     where id = a.id;
  end loop;

  update public.sync_staged_row set committed = false where batch_id = p_batch_id;
  update public.sync_batch
     set status = 'undone', undone_at = now()
   where id = p_batch_id;

  return jsonb_build_object('ok', true, 'reverted', v_reverted, 'deleted', v_deleted,
                            'forced', jsonb_array_length(v_conflicts), 'conflicts', v_conflicts,
                            'catalogue_skipped', v_catalogue);
end;
$function$;

-- Rows of the classification sheet that are still waiting, uncommitted, in an open batch: they can no longer be
-- committed (the commit would be refused by the guard, and the whole batch with it). They are marked invalid
-- with the reason; nothing else in their batch is touched. One-time, on rows that exist when this is applied.
update public.sync_staged_row s
   set classification = 'invalid',
       flags = coalesce(s.flags, '[]'::jsonb) || jsonb_build_array(jsonb_build_object(
                 'level', 'error', 'field', 'canonical_name',
                 'msg', 'the workbook''s classification sheet is no longer written to the catalogue — the platform is the source of the rules; propose the change in Admin → Commodities'))
  from public.sync_batch b
 where b.id = s.batch_id and b.status in ('draft', 'gated', 'gate_failed', 'partial', 'failed')
   and s.target_table in ('commodities', 'market_names') and s.committed = false and s.classification <> 'invalid';

-- ── B4 · proposed changes ───────────────────────────────────────────────────
-- Owner ruling, 25 Nov 2026: the Database view and the workbook's classification sheet stay, but a rule change
-- coming from them is not applied — it is queued here and decided by the owner or a super admin. Approving it
-- is an ordinary versioned change (fn_commodity_rule_apply, source 'proposal'); rejecting it is remembered.
--
-- A proposal is keyed by WHO says it and WHAT they say — (source, the name as the source writes it, the hash of
-- its whole statement) — not by how it differs from the platform today. So the same workbook uploaded again
-- queues nothing new, a statement that was rejected (or applied, or applied and reverted) does not come back,
-- and a statement that equals the platform is never queued at all. One open proposal per (source, name): a
-- newer statement supersedes the older one.
create table if not exists public.classification_proposals (
  id             uuid primary key default gen_random_uuid(),
  seq            bigint generated always as identity,
  source         text not null check (source in ('workbook', 'database-view')),
  batch_id       uuid references public.sync_batch(id) on delete set null,
  name           text not null,
  name_key       text not null,
  statement      jsonb not null,
  statement_hash text not null,
  commodity_id   uuid references public.commodities(id) on delete set null,
  base_rule_rev  integer,
  status         text not null default 'pending' check (status in ('pending', 'applied', 'rejected', 'superseded', 'reverted')),
  seen_count     integer not null default 1,
  first_seen     timestamptz not null default clock_timestamp(),
  last_seen      timestamptz not null default clock_timestamp(),
  proposed_by    uuid,
  decided_by     uuid,
  decided_at     timestamptz,
  decision_note  text,
  change_id      uuid references public.classification_changes(id) on delete set null,
  constraint classification_proposals_statement_uq unique (source, name_key, statement_hash)
);
create index if not exists idx_classification_proposals_status on public.classification_proposals (status, seq desc);
create unique index if not exists classification_proposals_one_pending on public.classification_proposals (source, name_key) where status = 'pending';
comment on table public.classification_proposals is 'Rule changes proposed by a source that may not write the rules itself: the workbook''s classification sheet, the Database view. Decided in Admin → Commodities → Proposed changes. Keyed by (source, name, statement) so a decided statement is never queued again. Service-role only.';
alter table public.classification_proposals enable row level security;
revoke all on table public.classification_proposals from public, anon, authenticated;
grant all on table public.classification_proposals to service_role;

-- The commodity a name belongs to, by the resolver's own lookup (name, then alias of an active commodity, then
-- the commodity it was merged into). Null = the catalogue does not know the name.
create or replace function public.fn_commodity_by_name(p_name text)
 returns uuid language plpgsql stable set search_path to ''
as $function$
declare c public.commodities%rowtype; v_name text := btrim(coalesce(p_name, '')); v_hops integer := 0;
begin
  if v_name = '' then return null; end if;
  select * into c from public.commodities x
   where lower(x.canonical_name) = lower(v_name)
   order by x.is_active desc, (x.canonical_name = v_name) desc, x.canonical_name limit 1;
  if c.id is null then
    select * into c from public.commodities x
     where x.is_active and exists (select 1 from unnest(coalesce(x.display_aliases, '{}')) a where lower(btrim(a)) = lower(v_name))
     order by x.canonical_name limit 1;
  end if;
  while c.id is not null and c.merged_into is not null and v_hops < 5 loop
    select * into c from public.commodities x where x.id = c.merged_into;
    v_hops := v_hops + 1;
  end loop;
  return c.id;
end;
$function$;
revoke all on function public.fn_commodity_by_name(text) from public, anon, authenticated;
grant execute on function public.fn_commodity_by_name(text) to service_role;

-- p_rows: [{ name, statement: { regime?, official_code?, hazard_group?, family?, default_packing?, dry_css?,
--            display_aliases?, is_active?, ref_note? } }] — only the fields the source actually states.
-- Returns counts: queued · already_waiting · already_decided · same_as_platform · superseded · invalid.
create or replace function public.fn_classification_proposal_queue(p_rows jsonb, p_source text, p_batch_id uuid default null, p_actor uuid default null)
 returns jsonb language plpgsql volatile security definer set search_path to '' set lock_timeout to '5s'
as $function$
declare
  KEYS constant text[] := array['regime', 'official_code', 'hazard_group', 'family', 'default_packing', 'dry_css', 'display_aliases', 'is_active', 'ref_note', 'canonical_name', 'cargo_type'];
  e         jsonb;
  v_name    text;
  v_key     text;
  v_stmt    jsonb;
  v_hash    text;
  v_cid     uuid;
  c         public.commodities%rowtype;
  v_norm    jsonb;
  v_old     public.classification_proposals%rowtype;
  n_new int := 0; n_wait int := 0; n_done int := 0; n_same int := 0; n_sup int := 0; n_bad int := 0; n int;
begin
  if p_source not in ('workbook', 'database-view') then
    raise exception 'PROPOSAL: unknown source %', p_source using errcode = '22023';
  end if;
  perform pg_advisory_xact_lock(hashtext('asb.classification.rules'));
  for e in select * from jsonb_array_elements(coalesce(p_rows, '[]'::jsonb)) loop
    v_name := btrim(coalesce(e->>'name', ''));
    v_key  := public.fn_commodity_name_key(v_name);
    -- only rule fields, and only the ones the source states
    select coalesce(jsonb_object_agg(k.key, k.value), '{}'::jsonb) into v_stmt
      from jsonb_each(coalesce(e->'statement', '{}'::jsonb)) k
     where k.key = any (KEYS) and k.value <> 'null'::jsonb and not (jsonb_typeof(k.value) = 'string' and btrim(k.value #>> '{}') = '');
    if v_key = '' or v_stmt = '{}'::jsonb then n_bad := n_bad + 1; continue; end if;
    v_hash := md5(v_stmt::text);
    v_cid  := public.fn_commodity_by_name(v_name);
    c      := null;

    -- what the platform already says is not a proposal
    if v_cid is not null then
      select * into c from public.commodities where id = v_cid;
      v_norm := public.fn_commodity_rule_normalise(c, v_stmt, false);
      if jsonb_array_length(v_norm->'errors') = 0 and jsonb_array_length(v_norm->'fields') = 0 then n_same := n_same + 1; continue; end if;
    end if;

    select * into v_old from public.classification_proposals x where x.source = p_source and x.name_key = v_key and x.statement_hash = v_hash for update;
    if found then
      update public.classification_proposals set seen_count = seen_count + 1, last_seen = clock_timestamp(), batch_id = coalesce(p_batch_id, batch_id) where id = v_old.id;
      if v_old.status = 'superseded' then
        -- the source went back to an earlier statement: that one is open again, the one it had been replaced by is not
        update public.classification_proposals set status = 'superseded', decided_at = clock_timestamp(), decision_note = 'a newer statement from the same source replaced it'
         where source = p_source and name_key = v_key and status = 'pending';
        update public.classification_proposals
           set status = 'pending', decided_at = null, decision_note = null, commodity_id = v_cid, base_rule_rev = c.rule_rev
         where id = v_old.id;
        n_new := n_new + 1;
      elsif v_old.status = 'pending' then n_wait := n_wait + 1;
      else n_done := n_done + 1;
      end if;
      continue;
    end if;
    update public.classification_proposals set status = 'superseded', decided_at = clock_timestamp(), decision_note = 'a newer statement from the same source replaced it'
     where source = p_source and name_key = v_key and status = 'pending';
    get diagnostics n = row_count;
    n_sup := n_sup + n;
    insert into public.classification_proposals (source, batch_id, name, name_key, statement, statement_hash, commodity_id, base_rule_rev, proposed_by)
    values (p_source, p_batch_id, v_name, v_key, v_stmt, v_hash, v_cid, c.rule_rev, p_actor);
    n_new := n_new + 1;
  end loop;
  return jsonb_build_object('queued', n_new, 'already_waiting', n_wait, 'already_decided', n_done, 'same_as_platform', n_same, 'superseded', n_sup, 'invalid', n_bad);
end;
$function$;
comment on function public.fn_classification_proposal_queue(jsonb, text, uuid, uuid) is 'Queues rule changes stated by a source that may not write the rules (the workbook''s classification sheet, the Database view). A statement equal to the platform is not queued; the same statement is never queued twice — waiting, rejected, applied or reverted, it is remembered; a newer statement about the same name supersedes the older one.';
revoke all on function public.fn_classification_proposal_queue(jsonb, text, uuid, uuid) from public, anon, authenticated;
grant execute on function public.fn_classification_proposal_queue(jsonb, text, uuid, uuid) to service_role;

-- p_overrides completes a proposal the source could not: the workbook's sheet states regime, code and group but
-- no family and no default packing, so a NEW name is approved with those two filled in by the reviewer.
-- p_expected_rev = the commodity's rule_rev the reviewer was looking at (a rule that moved since must be looked
-- at again).
create or replace function public.fn_classification_proposal_decide(
  p_id uuid, p_decision text, p_overrides jsonb default null, p_note text default null, p_expected_rev integer default null, p_actor uuid default null
) returns jsonb language plpgsql volatile security definer set search_path to '' set lock_timeout to '5s'
as $function$
declare
  pr      public.classification_proposals%rowtype;
  c       public.commodities%rowtype;
  v_patch jsonb;
  v_norm  jsonb;
  r       jsonb;
  v_cid   uuid;
begin
  perform public.fn_classification_assert_super_actor(p_actor);
  perform pg_advisory_xact_lock(hashtext('asb.classification.rules'));
  select * into pr from public.classification_proposals where id = p_id for update;
  if not found then raise exception 'PROPOSAL: that proposal does not exist' using errcode = 'P0002'; end if;
  if pr.status <> 'pending' then raise exception 'PROPOSAL: this proposal was already decided (%)', pr.status using errcode = '55000'; end if;

  if p_decision = 'reject' then
    update public.classification_proposals
       set status = 'rejected', decided_by = p_actor, decided_at = clock_timestamp(), decision_note = nullif(btrim(coalesce(p_note, '')), '')
     where id = p_id;
    return jsonb_build_object('status', 'rejected');
  elsif p_decision <> 'approve' then
    raise exception 'PROPOSAL: the decision is approve or reject' using errcode = '22023';
  end if;

  -- the name may have been mapped (or merged) since it was proposed
  v_cid   := coalesce(public.fn_commodity_by_name(pr.name), pr.commodity_id);
  v_patch := pr.statement || coalesce(p_overrides, '{}'::jsonb);
  if v_cid is null then
    v_patch := jsonb_build_object('canonical_name', pr.name) || v_patch;
  else
    select * into c from public.commodities where id = v_cid;
    v_norm := public.fn_commodity_rule_normalise(c, v_patch, false);
    if jsonb_array_length(v_norm->'errors') = 0 and jsonb_array_length(v_norm->'fields') = 0 then
      -- the platform says this already (someone made the change by hand): nothing to apply
      update public.classification_proposals
         set status = 'applied', decided_by = p_actor, decided_at = clock_timestamp(), commodity_id = v_cid,
             decision_note = coalesce(nullif(btrim(coalesce(p_note, '')), ''), 'the platform already said this')
       where id = p_id;
      return jsonb_build_object('status', 'applied', 'changed', false);
    end if;
  end if;

  -- a statement that carries the WHOLE alias list would drop aliases added since it was proposed: unless the
  -- reviewer says which revision they looked at, it is held to the revision it was written against
  p_expected_rev := coalesce(p_expected_rev, case when pr.statement ? 'display_aliases' and v_cid is not null then pr.base_rule_rev end);
  r := public.fn_commodity_rule_apply(
         v_cid, v_patch,
         coalesce(nullif(btrim(coalesce(p_note, '')), ''), format('proposed by the %s', case pr.source when 'workbook' then 'workbook''s classification sheet' else 'Database view' end)),
         p_expected_rev, p_actor, 'proposal');
  update public.classification_proposals
     set status = 'applied', decided_by = p_actor, decided_at = clock_timestamp(), decision_note = nullif(btrim(coalesce(p_note, '')), ''),
         commodity_id = (r->>'commodity_id')::uuid, change_id = (r->>'change_id')::uuid
   where id = p_id;
  return jsonb_build_object('status', 'applied', 'changed', true) || r;
end;
$function$;
comment on function public.fn_classification_proposal_decide(uuid, text, jsonb, text, integer, uuid) is 'Admin → Commodities → Proposed changes: reject a proposal (remembered) or approve it — an ordinary versioned rule change through fn_commodity_rule_apply (source proposal), with the reviewer''s overrides for what the source could not state. Super admins only.';
revoke all on function public.fn_classification_proposal_decide(uuid, text, jsonb, text, integer, uuid) from public, anon, authenticated;
grant execute on function public.fn_classification_proposal_decide(uuid, text, jsonb, text, integer, uuid) to service_role;

-- ── B5 · Data Quality rules that would refuse a correct rule, or that write one ──
-- (a) DQ-D02 "CSS ⇒ Break Bulk" refused Steel Scrap, Slag and GBFS, which the contract carries as CSS and DRY
--     BULK when shipped in bulk (commodities.dry_css). (b) DQ-X06 insisted that every meal, cake, pellet and bran
--     be IMSBC Group B; the catalogue carries Alfalfa Pellets as Group C, as the vault did — the rule keeps its
--     real purpose (never GRAIN) and leaves the group to the commodity's own record (owner ruling, 26 Nov 2026).
--     (c) DQ-X04 looked for combined cargoes under UNMAPPED; they are MULTI-PARCEL now. (d) the one-click fixes
--     of rules on commodities and market_names WROTE rule fields with no version; the guard refuses them now, so
--     the fix is removed from the rule and its message points to the editor.
-- A rule someone edited since it was seeded is changed only where the text to replace is still there. Each
-- rule's row from before is kept (classification_sync_audit, 'dq-rules-20261126') for the DOWN.
do $dq$
declare
  LABEL constant text := 'dq-rules-20261126';
  ru     record;
  v_new  jsonb;
  v_note text;
  n      integer := 0;
begin
  if exists (select 1 from public.classification_sync_audit where sync_label = LABEL) then
    raise notice 'data-quality rules: already aligned (%), nothing to do', LABEL;
    return;
  end if;
  for ru in select * from public.dq_rules where deleted_at is null order by code loop
    select jsonb_agg(
             case
               when coalesce(ck->>'table', '') not in ('commodities', 'market_names') then ck
               else
                 (ck - 'fix_sql' - 'fix_confidence' - 'fix_rationale')
                 || case when ck ? 'violation_sql' then jsonb_build_object('violation_sql',
                      replace(replace(replace(replace(replace(ck->>'violation_sql',
                        -- DQ-D02
                        $a$(r.regime = 'CSS' and r.cargo_type <> 'Break Bulk')$a$,
                        $a$(r.regime = 'CSS' and r.cargo_type <> 'Break Bulk' and not coalesce(r.dry_css, false))$a$),
                        -- DQ-X06: never GRAIN; the group is the commodity's own
                        $a$and (coalesce(r.is_grain, false) or coalesce(r.hazard_class, '') <> 'B'))$a$,
                        $a$and coalesce(r.is_grain, false))$a$),
                        $a$and r.canonical_name !~* 'bulk' and r.cargo_type <> 'Break Bulk')$a$,
                        $a$and r.canonical_name !~* 'bulk' and r.cargo_type <> 'Break Bulk' and not coalesce(r.dry_css, false))$a$),
                        -- DQ-X04 on market_names
                        $a$r.regime = 'UNMAPPED' and coalesce(r.note, '') ~* 'multi'$a$,
                        $a$(r.regime::text = 'MULTI-PARCEL' or (r.regime = 'UNMAPPED' and coalesce(r.note, '') ~* 'multi'))$a$),
                        $a$placeholder-never-present$a$, ''))
                    else '{}'::jsonb end
                 || case when ck ? 'fix_sql' then jsonb_build_object('message', coalesce(ck->>'message', ru.name) || ' Change it in Admin → Commodities (a versioned rule change).') else '{}'::jsonb end
             end
             -- DQ-X04 on cargo_listings reads market_names through an alias
             order by ord)
      into v_new
      from jsonb_array_elements(ru.checks) with ordinality as t(ck, ord);
    v_new := replace(replace(v_new::text,
               $a$m.regime = 'UNMAPPED' and coalesce(m.note, '') ~* 'multi'$a$,
               $a$(m.regime::text = 'MULTI-PARCEL' or (m.regime = 'UNMAPPED' and coalesce(m.note, '') ~* 'multi'))$a$),
               -- DQ-D02 on cargo_listings: a bulk listing of Steel Scrap, Slag or GBFS is CSS and Dry Bulk, correctly
               $a$(r.css_category is not null and r.cargo_type = 'Dry Bulk')$a$,
               $a$(r.css_category is not null and r.cargo_type = 'Dry Bulk' and not exists (select 1 from public.commodities dc where dc.id = r.commodity_id and dc.dry_css))$a$)::jsonb;
    continue when v_new is null or v_new is not distinct from ru.checks;   -- a rule with no checks (an AI rule), or nothing to change
    insert into public.classification_sync_audit (sync_label, kind, key, before)
    values (LABEL, 'dq_rule', ru.code, jsonb_build_object('checks', ru.checks, 'version', ru.version, 'updated_at', ru.updated_at));
    update public.dq_rules set checks = v_new, version = version + 1, updated_at = now() where id = ru.id;
    v_note := 'Rules editor (20261126100000): the fix of a commodity / market-name rule is made in Admin → Commodities; the dry-bulk CSS commodities, the group of a pellet and MULTI-PARCEL are judged as the catalogue carries them';
    insert into public.dq_rule_versions (rule_id, version, snapshot, note, changed_by_name)
    select r.id, r.version, to_jsonb(r) - 'created_at' - 'updated_at', v_note, 'Migration 20261126100000' from public.dq_rules r where r.id = ru.id;
    n := n + 1;
  end loop;
  raise notice 'data-quality rules: % rule(s) aligned with the catalogue', n;
end
$dq$;

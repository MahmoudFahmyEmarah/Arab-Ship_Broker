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
-- Every write of a rule field happens with the transaction-local setting asb.classification_writer = 'on'; the
-- guard trigger of section B3 refuses such a write from anywhere else.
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
  created_at            timestamptz not null default now()
);
create index if not exists idx_classification_changes_commodity on public.classification_changes (commodity_id, created_at desc);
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
    union all
    select m.id, btrim(a), 'alias of ' || m.canonical_name, 3
      from m join public.commodities k on k.id <> m.id and k.id = any (public.fn_commodity_family_ids(m.id)),
           unnest(coalesce(k.display_aliases, '{}')) a where btrim(a) <> ''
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
  perform set_config('asb.classification_writer', 'on', true);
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
create or replace function public.fn_commodity_rule_normalise(p_old public.commodities, p_patch jsonb, p_create boolean)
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
  v_dry     := coalesce((p_patch->>'dry_css')::boolean, p_old.dry_css, false);
  v_active  := coalesce((p_patch->>'is_active')::boolean, p_old.is_active, true);
  v_note    := case when p_patch ? 'ref_note' then nullif(btrim(coalesce(p_patch->>'ref_note', '')), '') else p_old.ref_note end;

  if v_name = '' then v_errors := array_append(v_errors, 'the commodity needs a name'); end if;
  if v_regime not in ('GRAIN', 'IMSBC', 'CSS', 'MULTI-PARCEL') then
    v_errors := array_append(v_errors, 'the regime is GRAIN, IMSBC, CSS or MULTI-PARCEL');
  end if;
  if v_regime = 'MULTI-PARCEL' and v_code = '' then v_code := 'MULTI'; end if;
  if v_code = '' then v_errors := array_append(v_errors, 'the code is required (GRAIN, a CSS category, or the IMSBC schedule name)'); end if;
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
  if p_patch ? 'display_aliases' and jsonb_typeof(p_patch->'display_aliases') <> 'array' then
    v_errors := array_append(v_errors, 'the aliases must be a list');
    v_aliases := v_old_al;
  elsif p_patch ? 'display_aliases' then
    select coalesce(array_agg(x.a order by x.ord), '{}') into v_aliases
      from (select distinct on (lower(btrim(e.a))) btrim(e.a) as a, e.ord
              from jsonb_array_elements_text(p_patch->'display_aliases') with ordinality as e(a, ord)
             where btrim(e.a) <> '' and lower(btrim(e.a)) <> lower(v_name)
             order by lower(btrim(e.a)), e.ord) x;
  else
    v_aliases := array(select x from unnest(v_old_al) x where lower(btrim(x)) <> lower(v_name));
  end if;
  -- a rename keeps the old name findable
  if not p_create and p_old.canonical_name is not null and lower(p_old.canonical_name) <> lower(v_name)
     and not exists (select 1 from unnest(v_aliases) x where lower(x) = lower(p_old.canonical_name)) then
    v_aliases := v_aliases || p_old.canonical_name;
  end if;

  -- one name, one commodity: against every other commodity's name (retired ones included — the resolver finds
  -- a retired name by its name) and every other ACTIVE commodity's aliases; the plural of a name is the same name
  if v_active then
    for a in select x from unnest(array[v_name] || v_aliases) x loop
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
    if p_create or (coalesce(to_jsonb(p_old), '{}'::jsonb)->v_key) is distinct from (v_row->v_key) then v_fields := array_append(v_fields, v_key); end if;
  end loop;

  return jsonb_build_object(
    'errors', to_jsonb(v_errors), 'row', v_row, 'fields', to_jsonb(v_fields),
    'aliases_added', to_jsonb(array(select x from unnest(v_aliases) x where not exists (select 1 from unnest(v_old_al) o where lower(btrim(o)) = lower(x)))),
    'aliases_removed', to_jsonb(array(select btrim(o) from unnest(v_old_al) o where btrim(o) <> '' and not exists (select 1 from unnest(v_aliases) x where lower(x) = lower(btrim(o))))));
end;
$function$;
comment on function public.fn_commodity_rule_normalise(public.commodities, jsonb, boolean) is 'Validates a patch of a commodity''s classification rule and returns the commodity as it would be, with the legacy columns derived (the ONE derivation), the fields that change and the aliases added / removed. Reads only.';
revoke all on function public.fn_commodity_rule_normalise(public.commodities, jsonb, boolean) from public, anon, authenticated;
grant execute on function public.fn_commodity_rule_normalise(public.commodities, jsonb, boolean) to service_role;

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
begin
  if p_id is not null then
    select * into c_old from public.commodities where id = p_id;
    if not found then raise exception 'RULE: that commodity does not exist' using errcode = 'P0002'; end if;
  end if;
  v := public.fn_commodity_rule_normalise(c_old, p_patch, p_id is null);
  c_new := jsonb_populate_record(c_old, v->'row');
  v_ids := case when p_id is null then '{}'::uuid[] else public.fn_commodity_family_ids(p_id) end;

  select jsonb_build_object(
           'listings', count(*),
           'open', count(*) filter (where s.status in ('IN', 'PARTIAL')),
           'would_change', count(*) filter (where s.differs),
           'cargo_type', count(*) filter (where s.cargo_type is distinct from s.r->>'cargo_type'),
           'grain', count(*) filter (where s.is_grain is distinct from coalesce((s.r->>'is_grain')::boolean, false)),
           'regime', count(*) filter (where s.regime is distinct from s.r->>'regime' or s.code is distinct from s.r->>'code'),
           'packing', count(*) filter (where s.packing is distinct from s.r->>'packing'),
           'sample_refs', coalesce((jsonb_agg(s.ref order by s.created_at desc) filter (where s.differs and s.ref is not null)), '[]'::jsonb))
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
    -- names added now: the listings and queued names that would be picked up by them (future messages aside)
    'newly_matching', (select count(*) from public.cargo_listings l
                        where l.commodity_id is null
                          and exists (select 1 from jsonb_array_elements_text((v->'aliases_added') || case when p_id is null then jsonb_build_array(c_new.canonical_name) else '[]'::jsonb end) a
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
  p_id uuid, p_patch jsonb, p_note text, p_expected_rev integer, p_actor uuid, p_source text default 'editor'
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
begin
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

  v := public.fn_commodity_rule_normalise(c_old, p_patch, p_id is null);
  if jsonb_array_length(v->'errors') > 0 then
    raise exception 'RULE_INVALID: %', (select string_agg(e, ' · ') from jsonb_array_elements_text(v->'errors') e) using errcode = '22023';
  end if;
  v_fields  := array(select jsonb_array_elements_text(v->'fields'));
  v_added   := array(select jsonb_array_elements_text(v->'aliases_added'));
  v_removed := array(select jsonb_array_elements_text(v->'aliases_removed'));
  if p_id is not null and cardinality(v_fields) = 0 then
    raise exception 'RULE: nothing changes' using errcode = '22023';
  end if;

  perform set_config('asb.classification_writer', 'on', true);
  v_label := 'rule:' || v_change::text;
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

  insert into public.classification_ref_versions (label, source, name_count, note, created_by)
  values ('rule-' || to_char(clock_timestamp(), 'YYYYMMDD-HH24MISS') || '-' || left(v_change::text, 8), p_source,
          (select count(*) from public.commodities where is_active),
          format('%s: %s — %s', v_kind, c_new.canonical_name, left(btrim(p_note), 200)), p_actor::text)
  returning version into v_version;

  insert into public.classification_changes (id, commodity_id, kind, fields, before, after, note, source, ref_version, actor)
  values (v_change, c_new.id, v_kind, v_fields,
          case when p_id is null then null else (select jsonb_object_agg(f, to_jsonb(c_old)->f) from unnest(v_fields) f) end,
          (select jsonb_object_agg(f, to_jsonb(c_new)->f) from unnest(v_fields) f),
          btrim(p_note), p_source, v_version, p_actor);

  -- market_names: the commodity's names as they are now; names it gave up (aliases removed, or all of them when
  -- it is retired) leave unless another commodity claims them
  perform public.fn_market_names_rebuild_for(
    array[c_new.id],
    v_removed || case when not c_new.is_active then array[c_new.canonical_name] || coalesce(c_new.display_aliases, '{}') else '{}'::text[] end);

  -- the listings already on this commodity follow the rule (a retired commodity keeps its links and its rule)
  if p_id is not null and v_fields && RULE_FIELDS then
    v_res := public.fn_commodity_reresolve(c_new.id, v_label, v_version);
  end if;

  -- names the commodity answers to from now on: listings that carried them unmapped are linked (the listing
  -- trigger classifies them), and a name waiting in Manual Review is closed
  v_names := case when p_id is null then array[c_new.canonical_name] else '{}'::text[] end || v_added;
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
     set listings_changed = (v_res->>'changed')::integer + v_relink,
         listings_skipped = jsonb_array_length(v_res->'skipped'),
         detail = jsonb_build_object('aliases_added', to_jsonb(v_added), 'aliases_removed', to_jsonb(v_removed), 'queue_closed', to_jsonb(v_queue),
                                     'listings_linked', v_relink, 'cargo_type_changed', (v_res->>'cargo_type')::integer, 'grain_changed', (v_res->>'grain')::integer)
   where id = v_change;

  return jsonb_build_object(
    'change_id', v_change, 'commodity_id', c_new.id, 'name', c_new.canonical_name, 'kind', v_kind, 'fields', to_jsonb(v_fields),
    'ref_version', v_version, 'rule_rev', c_new.rule_rev,
    'listings_changed', (v_res->>'changed')::integer, 'cargo_type_changed', (v_res->>'cargo_type')::integer, 'grain_changed', (v_res->>'grain')::integer,
    'listings_linked', v_relink, 'skipped', v_res->'skipped', 'names_added', to_jsonb(v_names), 'queue_closed', to_jsonb(v_queue),
    'staged', (select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'batch_id', s.batch_id, 'source', b.source)), '[]'::jsonb)
                 from public.sync_staged_row s join public.sync_batch b on b.id = s.batch_id
                where s.sheet = 'cargo' and s.committed = false and b.status in ('draft', 'gated', 'gate_failed', 'partial', 'failed')
                  and s.payload->>'commodity_id' = any (select x::text from unnest(public.fn_commodity_family_ids(c_new.id)) x)));
end;
$function$;
comment on function public.fn_commodity_rule_apply(uuid, jsonb, text, integer, uuid, text) is 'Admin → Commodities: one versioned change of a classification rule (create, edit, rename, aliases, retire, reactivate). Super admins only; a note is required; a stale edit is refused. Opens a reference version, records the change, keeps market_names in step, re-classifies the commodity''s listings that differ (before and after images under rule:<change id>) and links listings that carried a newly added name. Returns the staged rows of open batches that the application must re-classify and re-gate.';
revoke all on function public.fn_commodity_rule_apply(uuid, jsonb, text, integer, uuid, text) from public, anon, authenticated;
grant execute on function public.fn_commodity_rule_apply(uuid, jsonb, text, integer, uuid, text) to service_role;

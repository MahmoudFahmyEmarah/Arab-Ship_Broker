-- DOWN for 20261126100000_classification_rules_editor (STAGE A): restores the member picker and the Ledger
-- classifier exactly as they were (20260726100000 and 20260724101000, copied verbatim).
--
-- After this DOWN, while the vault sync of 20261124120000 is still applied, the picker offers the combined "+"
-- names again and the readout shows "-" as a group — the two defects this migration fixed. It refuses unless
-- the caller states that it knows:
--     set local asb.classification_rules_down = 'history-exported:<who>';
set local lock_timeout = '5s';

do $$
begin
  if coalesce(current_setting('asb.classification_rules_down', true), '') !~ '^history-exported:.+' then
    raise exception 'CLASSIFICATION_RULES_DOWN_REFUSED: this restores the picker and the classifier of before the rules editor. To proceed: set local asb.classification_rules_down = ''history-exported:<who>'';'
      using errcode = '55000';
  end if;
end $$;

-- ═══ STAGE B DOWN (composed by gen_rules_migration.py) ═══

-- B1 · the engine's first part. The history table is dropped here: export it first (the guard above).
drop function if exists public.fn_commodity_rule_apply(uuid, jsonb, text, integer, uuid, text);
drop function if exists public.fn_commodity_reresolve(uuid, text, integer);
drop function if exists public.fn_commodity_rule_preview(uuid, jsonb);
drop function if exists public.fn_cl_outcome_differs(public.cargo_listings, jsonb);
drop function if exists public.fn_commodity_rule_outcome(public.commodities, public.cargo_listings);
drop function if exists public.fn_commodity_rule_normalise(public.commodities, jsonb, boolean);
drop function if exists public.fn_market_names_rebuild_for(uuid[], text[]);
drop function if exists public.fn_commodity_market_rows(uuid[]);
drop table if exists public.classification_changes;

-- the resolver as it was (20261124130000, copied verbatim), then its core goes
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
drop function if exists public.fn_resolve_cargo_class_core(public.commodities, text, text, text);

drop function if exists public.fn_classification_assert_super_actor(uuid);
drop function if exists public.fn_commodity_family_ids(uuid);
drop function if exists public.fn_cl_stated_cargo_type(text[], text, integer);
drop function if exists public.fn_commodity_name_key(text);

-- listing images of rule changes: they describe changes this DOWN does not undo (the listings keep the values
-- the last rule gave them); without the functions that read them they are only rows in the way of the DOWN of
-- 20261124120000, which drops the audit table when it is empty
delete from public.classification_sync_audit where sync_label like 'rule:%';
alter table public.classification_sync_audit drop column if exists after;
alter table public.commodities drop column if exists rule_rev;

-- ═══ STAGE A DOWN ═══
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
    WHERE q.s <> '' AND mn.regime <> 'UNMAPPED'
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
    v_official := r.code; v_group := r.group_or_cat; v_note := r.note;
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

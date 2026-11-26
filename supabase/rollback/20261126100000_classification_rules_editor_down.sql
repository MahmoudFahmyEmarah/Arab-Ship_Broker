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

-- B5 · the Data Quality rules return to how they were before this migration aligned them
do $$
declare a record;
begin
  for a in select key, before from public.classification_sync_audit where sync_label = 'dq-rules-20261126' and kind = 'dq_rule' loop
    update public.dq_rules
       set checks = a.before->'checks', version = (a.before->>'version')::integer, updated_at = (a.before->>'updated_at')::timestamptz
     where code = a.key;
  end loop;
  delete from public.dq_rule_versions where changed_by_name = 'Migration 20261126100000';
  delete from public.classification_sync_audit where sync_label = 'dq-rules-20261126';
end $$;

-- B4 · proposed changes (the queue is dropped: export it first — the guard above)
drop function if exists public.fn_classification_proposal_decide(uuid, text, jsonb, text, integer, uuid);
drop function if exists public.fn_classification_proposal_queue(jsonb, text, uuid, uuid);
drop function if exists public.fn_commodity_by_name(text);
drop table if exists public.classification_proposals;

-- B3 · the guard goes, and the writers it changed return to their previous bodies (copied verbatim from
-- 20261125100000 and 20260920110000). The one-time marking of classification-sheet rows in open batches is not
-- undone: those rows wrote the family column with a hazard letter and must not be committed either way.
drop trigger if exists trg_market_names_classification_guard on public.market_names;
drop trigger if exists trg_commodities_classification_guard on public.commodities;
drop function if exists public.fn_classification_guard();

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

  update public.commodity_review_queue
     set status = 'mapped', mapped_commodity_id = c.id, resolution = p_mode, resolved_by = p_actor, resolved_at = now()
   where id = p_id;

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
  if v_created then
    delete from public.commodities where id = v_cid;
  end if;

  insert into public.classification_ref_versions (label, source, name_count, note, created_by)
  values ('review-undo-' || to_char(clock_timestamp(), 'YYYYMMDD-HH24MISS') || '-' || left(p_id::text, 8), 'manual-review',
          (select count(*) from public.commodities where is_active),
          format('mapping of "%s" undone', btrim(q.raw_name)), coalesce(p_actor::text, 'manual review'));
  delete from public.classification_sync_audit where sync_label = v_label;

  return jsonb_build_object('listings_restored', v_restored, 'listings_left', v_conflicts, 'rows_held_again', v_reheld, 'commodity_removed', v_created);
end;
$$;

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
                            'forced', jsonb_array_length(v_conflicts), 'conflicts', v_conflicts);
end;
$function$;

-- B2 · revert and merge
drop function if exists public.fn_commodity_rule_revert(uuid, text, uuid);
drop function if exists public.fn_commodity_unmerge(uuid, text, uuid);
drop function if exists public.fn_commodity_merge(uuid, uuid, text, uuid);

-- B1 · the engine's first part. The history table is dropped here: export it first (the guard above).
drop function if exists public.fn_commodity_rule_apply(uuid, jsonb, text, integer, uuid, text, uuid);
drop function if exists public.fn_commodity_reresolve(uuid, text, integer);
drop function if exists public.fn_commodity_rule_preview(uuid, jsonb);
drop function if exists public.fn_cl_outcome_differs(public.cargo_listings, jsonb);
drop function if exists public.fn_commodity_rule_outcome(public.commodities, public.cargo_listings);
drop function if exists public.fn_commodity_rule_normalise(public.commodities, jsonb, boolean, boolean);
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
drop function if exists public.fn_classification_writer(integer);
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

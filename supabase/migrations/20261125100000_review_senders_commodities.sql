-- ════════════════════════════════════════════════════════════════════════
-- Manual Review · senders, the broker list, and commodity names that map (owner rulings, 25 Nov 2026)
--
-- Two holds had no way out. A sender no broker alias knows is queued (broker_sender_queue) but nothing could
-- link it; a commodity name the catalogue does not know holds its row, and the old "Assign regime" form
-- (resolve_commodity_review) neither saved the name as an alias nor relinked a listing, so the same name
-- failed again on the next sync.
--
--   fn_identity_swap(key, pos, from, to)     one part of a stored identity key replaced (the key is text)
--   fn_broker_rekey(from, to, broker, keys)  listings moved from one sender to another, identity only
--   fn_broker_rekey_staged(…)                the same move for the rows of OPEN batches that are not committed
--                                            yet — otherwise their commit would write the old sender back
--   fn_cargo_identity_twins(keys, limit)     listings that share an identity — read-only (ruling: list, decide later)
--   fn_broker_link_sender / fn_broker_unlink_sender      a queued sender ↔ a broker (existing or new)
--   fn_broker_rename / fn_broker_merge / fn_broker_unmerge   the broker list itself (fn_broker_list reads it)
--   fn_commodity_review_usage                how many live listings use an unknown name (shown before saving)
--   fn_commodity_review_resolve              "another name for a commodity we hold" or "a new commodity":
--                                            saves the alias / the catalogue row, opens a new reference version,
--                                            relinks every live listing that used the name (the listing trigger
--                                            re-classifies it), keeps each listing's before-image
--   fn_commodity_review_undo                 puts the rules and the listings back exactly
--
-- A re-key is not a commercial change: it writes identity_key, identity_near, broker_entity_id and sender_key
-- with the row triggers off for the statement — no updated_at bump, no match refresh. Relinking a commodity IS
-- one (cargo type, regime, grain flag can change), so it runs with every trigger on, one listing at a time; a
-- listing a gate refuses is skipped and reported, never forced.
--
-- NO BROKER NAME IS IN THIS FILE. Service-role only. Plain SQL. Needs 20261124120000–140000.
-- DOWN: supabase/rollback/20261125100000_review_senders_commodities_down.sql
-- ════════════════════════════════════════════════════════════════════════
set local lock_timeout = '5s';

alter table public.commodity_review_queue
  add column if not exists resolution text;
do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'commodity_review_queue_resolution_check') then
    alter table public.commodity_review_queue add constraint commodity_review_queue_resolution_check
      check (resolution is null or resolution in ('alias', 'new'));
  end if;
end $$;
comment on column public.commodity_review_queue.resolution is 'How the name was mapped: alias (another name for a commodity already held) or new (a commodity created from it). Null for entries resolved before 25 Nov 2026.';

-- ── 1 · one part of a stored identity ───────────────────────────────────────
-- identity_key = v1|load|disch|commodity|sender|qmin|qmax · identity_near = load|commodity|sender
-- (lib/sync/identity.ts is the one definition). Empty parts are kept: string_to_array gives '' for them and
-- array_to_string writes '' back.
create or replace function public.fn_identity_swap(p_key text, p_pos integer, p_from text, p_to text)
 returns text language sql immutable set search_path to ''
as $$
  select case
           when p_key is not null and p_from is not null and p_to is not null
                and (string_to_array(p_key, '|'))[p_pos] = p_from
           then array_to_string((string_to_array(p_key, '|'))[1:p_pos - 1] || p_to || (string_to_array(p_key, '|'))[p_pos + 1:], '|')
           else p_key
         end
$$;
comment on function public.fn_identity_swap(text, integer, text, text) is 'Returns a stored identity key with part p_pos replaced when it equals p_from; otherwise the key unchanged.';
revoke all on function public.fn_identity_swap(text, integer, text, text) from public, anon, authenticated;
grant execute on function public.fn_identity_swap(text, integer, text, text) to service_role;

-- ── 2 · move listings from one sender to another ────────────────────────────
-- Only the triggers that are ON are switched off, and exactly those are switched back on.
create or replace function public.fn_broker_rekey(p_from text, p_to text, p_broker_id uuid, p_sender_keys text[] default null)
 returns integer language plpgsql volatile security definer set search_path to '' set lock_timeout to '5s'
as $$
declare n integer; t text; v_trg text[];
begin
  if coalesce(p_from, '') = '' or coalesce(p_to, '') = '' or p_from = p_to then return 0; end if;
  if not exists (select 1 from public.cargo_listings x
                  where split_part(x.identity_key, '|', 5) = p_from
                    and (p_sender_keys is null or x.sender_key = any (p_sender_keys))) then
    return 0;
  end if;
  select coalesce(array_agg(g.tgname::text), '{}') into v_trg
    from pg_catalog.pg_trigger g
   where g.tgrelid = 'public.cargo_listings'::regclass and not g.tgisinternal and g.tgenabled <> 'D';
  foreach t in array v_trg loop execute format('alter table public.cargo_listings disable trigger %I', t); end loop;
  update public.cargo_listings x
     set identity_key     = public.fn_identity_swap(x.identity_key, 5, p_from, p_to),
         identity_near    = public.fn_identity_swap(x.identity_near, 3, p_from, p_to),
         broker_entity_id = p_broker_id,
         sender_key       = coalesce(x.sender_key, case when p_from !~ '^b:' then p_from end)
   where split_part(x.identity_key, '|', 5) = p_from
     and (p_sender_keys is null or x.sender_key = any (p_sender_keys));
  get diagnostics n = row_count;
  foreach t in array v_trg loop execute format('alter table public.cargo_listings enable trigger %I', t); end loop;
  return n;
end;
$$;
comment on function public.fn_broker_rekey(text, text, uuid, text[]) is 'Moves listings whose identity names sender p_from to sender p_to (optionally only those that arrived under the given alias keys). Identity columns only, row triggers off for the statement. Internal to the broker functions.';
revoke all on function public.fn_broker_rekey(text, text, uuid, text[]) from public, anon, authenticated;
grant execute on function public.fn_broker_rekey(text, text, uuid, text[]) to service_role;

-- The rows of open batches carry the same identity in their payload, and the commit writes a payload as it
-- was staged: without this, a batch staged before a link (or a merge) and committed after it would list its
-- cargoes under the old sender. Returns the rows it changed — the application runs the data-quality gate on
-- them again, because a row whose payload changed since the gate judged it is refused by the commit.
create or replace function public.fn_broker_rekey_staged(p_from text, p_to text, p_broker_id uuid, p_sender_keys text[] default null)
 returns jsonb language plpgsql volatile security definer set search_path to '' set lock_timeout to '5s'
as $$
declare v jsonb;
begin
  if coalesce(p_from, '') = '' or coalesce(p_to, '') = '' or p_from = p_to then return '[]'::jsonb; end if;
  with hit as (
    update public.sync_staged_row s
       set payload = s.payload || jsonb_build_object(
             'identity_key',     public.fn_identity_swap(s.payload->>'identity_key', 5, p_from, p_to),
             'identity_near',    public.fn_identity_swap(s.payload->>'identity_near', 3, p_from, p_to),
             'broker_entity_id', p_broker_id,
             'sender_key',       coalesce(s.payload->>'sender_key', case when p_from !~ '^b:' then p_from end)),
           raw = coalesce(s.raw, '{}'::jsonb) || jsonb_build_object(
             'IDENTITY_KEY',     public.fn_identity_swap(s.payload->>'identity_key', 5, p_from, p_to),
             'IDENTITY_NEAR',    public.fn_identity_swap(s.payload->>'identity_near', 3, p_from, p_to),
             '_SENDER_KEY',      p_to,
             'BROKER_ENTITY_ID', p_broker_id)
      from public.sync_batch b
     where b.id = s.batch_id
       and b.status in ('draft', 'gated', 'gate_failed', 'partial', 'failed')
       and s.sheet = 'cargo' and s.committed = false
       and split_part(s.payload->>'identity_key', '|', 5) = p_from
       and (p_sender_keys is null or s.payload->>'sender_key' = any (p_sender_keys))
    returning s.id, s.batch_id, b.source
  )
  select coalesce(jsonb_agg(jsonb_build_object('id', h.id, 'batch_id', h.batch_id, 'source', h.source)), '[]'::jsonb) into v from hit h;
  return v;
end;
$$;
comment on function public.fn_broker_rekey_staged(text, text, uuid, text[]) is 'The re-key of fn_broker_rekey for uncommitted cargo rows of open batches (payload and raw). Returns [{id, batch_id, source}] so the caller can re-run the data-quality gate on them. Internal to the broker functions.';
revoke all on function public.fn_broker_rekey_staged(text, text, uuid, text[]) from public, anon, authenticated;
grant execute on function public.fn_broker_rekey_staged(text, text, uuid, text[]) to service_role;

-- ── 3 · the same cargo on two listings (read-only) ──────────────────────────
-- p_keys null = every identity held by more than one open listing; an empty array = none.
create or replace function public.fn_cargo_identity_twins(p_keys text[] default null, p_limit integer default 200)
 returns jsonb language sql stable set search_path to ''
as $$
  select coalesce(jsonb_agg(s.g order by s.last_seen desc nulls last), '[]'::jsonb)
    from (
      select max(coalesce(x.last_seen_at, x.refreshed_at, x.created_at)) as last_seen,
             jsonb_build_object(
               'identity_key', x.identity_key,
               'commodity', min(x.commodity_name),
               'count', count(*),
               'last_seen', max(coalesce(x.last_seen_at, x.refreshed_at, x.created_at)),
               'listings', jsonb_agg(jsonb_build_object(
                   'ref', x.ref, 'status', x.status, 'broker', b.name,
                   'load', coalesce(x.load_port_name, x.load_port_locode),
                   'disch', coalesce(x.disch_port_name, x.disch_port_locode),
                   'qty_min', x.qty_min_mt, 'qty_max', x.qty_max_mt, 'laycan_from', x.laycan_from,
                   'seen', coalesce(x.last_seen_at, x.refreshed_at, x.created_at))
                 order by x.created_at, x.ref)) as g
        from public.cargo_listings x
        left join public.broker_entities b on b.id = x.broker_entity_id
       where x.identity_key is not null
         and x.status::text <> 'CLOSED'
         and (p_keys is null or x.identity_key = any (p_keys))
       group by x.identity_key
      having count(*) > 1
       order by 1 desc nulls last
       limit greatest(coalesce(p_limit, 200), 1)
    ) s
$$;
comment on function public.fn_cargo_identity_twins(text[], integer) is 'Identities held by more than one listing that is not CLOSED, newest first. Read-only: nothing is merged (owner ruling, 25 Nov 2026 — list them, decide later).';
revoke all on function public.fn_cargo_identity_twins(text[], integer) from public, anon, authenticated;
grant execute on function public.fn_cargo_identity_twins(text[], integer) to service_role;

-- ── 4 · a queued sender ↔ a broker ──────────────────────────────────────────
-- p_broker_id (an existing broker) or p_new_name (a new one; an existing name is reused). p_name_alias is the
-- n:<name> alias key of a NEW broker's own name, computed by the application (one definition of the key).
create or replace function public.fn_broker_link_sender(
  p_sender_key text, p_broker_id uuid default null, p_new_name text default null, p_name_alias text default null, p_actor uuid default null
) returns jsonb language plpgsql volatile security definer set search_path to '' set lock_timeout to '5s'
as $$
declare
  q         public.broker_sender_queue%rowtype;
  v_broker  uuid;
  v_next    uuid;
  v_other   uuid;
  v_name    text;
  v_created boolean := false;
  v_hops    integer := 0;
  n         integer;
  v_staged  jsonb;
begin
  select * into q from public.broker_sender_queue where sender_key = p_sender_key for update;
  if not found then
    raise exception 'SENDER_LINK: this sender is not in the queue' using errcode = 'P0002';
  end if;
  if q.status = 'linked' then
    raise exception 'SENDER_LINK: this sender is already linked to a broker — unlink it first' using errcode = '55000';
  end if;

  if p_broker_id is not null then
    v_broker := p_broker_id;
  elsif btrim(coalesce(p_new_name, '')) <> '' then
    select id into v_broker from public.broker_entities where lower(btrim(name)) = lower(btrim(p_new_name));
    if v_broker is null then
      -- a name that is already a way ANOTHER broker is written would make two brokers of one
      if coalesce(p_name_alias, '') ~ '^n:.+' and exists (select 1 from public.broker_aliases where alias_key = p_name_alias) then
        raise exception 'SENDER_LINK: that name is already a way another broker is written — link the sender to that broker instead' using errcode = '23505';
      end if;
      insert into public.broker_entities (name, source, note)
      values (btrim(p_new_name), 'review', 'added in Manual Review from a queued sender')
      returning id into v_broker;
      v_created := true;
    end if;
  else
    raise exception 'SENDER_LINK: choose a broker or name a new one' using errcode = '22023';
  end if;
  -- a broker that was merged answers as the broker it was merged into
  loop
    select merged_into into v_next from public.broker_entities where id = v_broker;
    if not found then raise exception 'SENDER_LINK: that broker does not exist' using errcode = 'P0002'; end if;
    exit when v_next is null or v_hops >= 5;
    v_broker := v_next; v_hops := v_hops + 1;
  end loop;

  select broker_id into v_other from public.broker_aliases where alias_key = p_sender_key;
  if found and v_other <> v_broker then
    raise exception 'SENDER_LINK: this sender already belongs to another broker' using errcode = '23505';
  end if;
  insert into public.broker_aliases (alias_key, broker_id, raw, source)
  values (p_sender_key, v_broker, q.raw, 'review')
  on conflict (alias_key) do nothing;
  if v_created and coalesce(p_name_alias, '') ~ '^n:.+' then
    insert into public.broker_aliases (alias_key, broker_id, raw, source)
    values (p_name_alias, v_broker, btrim(p_new_name), 'review')
    on conflict (alias_key) do nothing;
  end if;

  update public.broker_sender_queue
     set status = 'linked', broker_id = v_broker, resolved_by = p_actor, resolved_at = now()
   where sender_key = p_sender_key;

  n := public.fn_broker_rekey(p_sender_key, 'b:' || v_broker::text, v_broker);
  v_staged := public.fn_broker_rekey_staged(p_sender_key, 'b:' || v_broker::text, v_broker);
  select name into v_name from public.broker_entities where id = v_broker;
  return jsonb_build_object(
    'broker_id', v_broker, 'broker_name', v_name, 'broker_created', v_created, 'listings_rekeyed', n, 'staged', v_staged,
    'twins', public.fn_cargo_identity_twins(
      coalesce((select array_agg(distinct x.identity_key) from public.cargo_listings x
                 where x.sender_key = p_sender_key and x.broker_entity_id = v_broker and x.identity_key is not null), '{}'::text[]), 50));
end;
$$;
comment on function public.fn_broker_link_sender(text, uuid, text, text, uuid) is 'Manual Review: links a queued sender to a broker (existing, or a new one created from the name), saves the alias and re-keys the sender''s listings onto the broker so they meet the other sources. Returns the listings that now share an identity; nothing is merged.';
revoke all on function public.fn_broker_link_sender(text, uuid, text, text, uuid) from public, anon, authenticated;
grant execute on function public.fn_broker_link_sender(text, uuid, text, text, uuid) to service_role;

create or replace function public.fn_broker_unlink_sender(p_sender_key text, p_actor uuid default null)
 returns jsonb language plpgsql volatile security definer set search_path to '' set lock_timeout to '5s'
as $$
declare a public.broker_aliases%rowtype; n integer; v_broker uuid; v_next uuid; v_hops integer := 0; v_staged jsonb;
begin
  select * into a from public.broker_aliases where alias_key = p_sender_key for update;
  if not found then
    raise exception 'SENDER_UNLINK: this sender is not linked to a broker' using errcode = 'P0002';
  end if;
  -- the listings are keyed on the broker the alias ANSWERS as: the one a retired entry was merged into
  v_broker := a.broker_id;
  loop
    select merged_into into v_next from public.broker_entities where id = v_broker;
    exit when not found or v_next is null or v_hops >= 5;
    v_broker := v_next; v_hops := v_hops + 1;
  end loop;
  delete from public.broker_aliases where alias_key = p_sender_key;
  -- only the listings that arrived under THIS alias go back; the broker's other listings are not touched
  n := public.fn_broker_rekey('b:' || v_broker::text, p_sender_key, null, array[p_sender_key]);
  v_staged := public.fn_broker_rekey_staged('b:' || v_broker::text, p_sender_key, null, array[p_sender_key]);
  insert into public.broker_sender_queue as q (sender_key, raw, source, status)
  values (p_sender_key, a.raw, a.source, 'pending')
  on conflict (sender_key) do update
    set status = 'pending', broker_id = null, resolved_by = p_actor, resolved_at = now(), last_seen = now();
  return jsonb_build_object('broker_id', v_broker, 'listings_rekeyed', n, 'staged', v_staged);
end;
$$;
comment on function public.fn_broker_unlink_sender(text, uuid) is 'Manual Review: takes an alias off its broker. The sender returns to the queue as pending and the listings that arrived under it return to their provisional sender.';
revoke all on function public.fn_broker_unlink_sender(text, uuid) from public, anon, authenticated;
grant execute on function public.fn_broker_unlink_sender(text, uuid) to service_role;

-- ── 5 · the broker list ─────────────────────────────────────────────────────
create or replace function public.fn_broker_rename(p_id uuid, p_name text, p_name_alias text default null, p_actor uuid default null)
 returns jsonb language plpgsql volatile security definer set search_path to '' set lock_timeout to '5s'
as $$
declare v_old text; v_alias boolean := false; n integer;
begin
  if btrim(coalesce(p_name, '')) = '' then
    raise exception 'BROKER_RENAME: a name is required' using errcode = '22023';
  end if;
  select name into v_old from public.broker_entities where id = p_id for update;
  if not found then raise exception 'BROKER_RENAME: that broker does not exist' using errcode = 'P0002'; end if;
  if exists (select 1 from public.broker_entities where lower(btrim(name)) = lower(btrim(p_name)) and id <> p_id) then
    raise exception 'BROKER_RENAME: another broker already has that name — merge the two instead' using errcode = '23505';
  end if;
  update public.broker_entities set name = btrim(p_name), updated_at = now() where id = p_id;
  -- the new name is a way the broker is written; the old name stays one too (its alias is kept)
  if coalesce(p_name_alias, '') ~ '^n:.+' then
    insert into public.broker_aliases (alias_key, broker_id, raw, source)
    values (p_name_alias, p_id, btrim(p_name), 'review')
    on conflict (alias_key) do nothing;
    get diagnostics n = row_count;
    v_alias := n > 0;
  end if;
  return jsonb_build_object('id', p_id, 'renamed', v_old is distinct from btrim(p_name), 'alias_added', v_alias);
end;
$$;
comment on function public.fn_broker_rename(uuid, text, text, uuid) is 'Manual Review: renames a broker. The identity of its listings is built on the broker id, so nothing is re-keyed.';
revoke all on function public.fn_broker_rename(uuid, text, text, uuid) from public, anon, authenticated;
grant execute on function public.fn_broker_rename(uuid, text, text, uuid) to service_role;

create or replace function public.fn_broker_merge(p_from uuid, p_into uuid, p_actor uuid default null)
 returns jsonb language plpgsql volatile security definer set search_path to '' set lock_timeout to '5s'
as $$
declare f public.broker_entities%rowtype; t public.broker_entities%rowtype; v_aliases integer; n integer; v_staged jsonb;
begin
  if p_from is null or p_into is null or p_from = p_into then
    raise exception 'BROKER_MERGE: choose two different brokers' using errcode = '22023';
  end if;
  select * into f from public.broker_entities where id = p_from for update;
  if not found then raise exception 'BROKER_MERGE: the broker to merge does not exist' using errcode = 'P0002'; end if;
  select * into t from public.broker_entities where id = p_into for update;
  if not found then raise exception 'BROKER_MERGE: the broker to keep does not exist' using errcode = 'P0002'; end if;
  if f.merged_into is not null then
    raise exception 'BROKER_MERGE: that broker is already merged into another' using errcode = '55000';
  end if;
  if t.merged_into is not null then
    raise exception 'BROKER_MERGE: the broker to keep was itself merged — choose the broker it was merged into' using errcode = '55000';
  end if;

  update public.broker_aliases
     set origin_broker_id = coalesce(origin_broker_id, broker_id), broker_id = p_into
   where broker_id = p_from;
  get diagnostics v_aliases = row_count;
  update public.broker_entities set merged_into = p_into, is_active = false, updated_at = now() where id = p_from;
  -- brokers merged into the one that is leaving follow it, so no chain is left behind
  update public.broker_entities set merged_into = p_into, updated_at = now() where merged_into = p_from;
  update public.broker_sender_queue set broker_id = p_into where broker_id = p_from;

  n := public.fn_broker_rekey('b:' || p_from::text, 'b:' || p_into::text, p_into);
  v_staged := public.fn_broker_rekey_staged('b:' || p_from::text, 'b:' || p_into::text, p_into);
  return jsonb_build_object(
    'aliases_moved', v_aliases, 'listings_rekeyed', n, 'staged', v_staged,
    'twins', public.fn_cargo_identity_twins(
      coalesce((select array_agg(distinct x.identity_key) from public.cargo_listings x
                 where x.broker_entity_id = p_into and x.identity_key is not null), '{}'::text[]), 50));
end;
$$;
comment on function public.fn_broker_merge(uuid, uuid, uuid) is 'Manual Review: two entries for one broker become one. The merged entry is retired (merged_into), its aliases move (their origin is kept so the merge can be undone) and its listings are re-keyed onto the broker that stays.';
revoke all on function public.fn_broker_merge(uuid, uuid, uuid) from public, anon, authenticated;
grant execute on function public.fn_broker_merge(uuid, uuid, uuid) to service_role;

-- What an unmerge gives back is what was the entry's OWN (aliases whose origin is this entry). After A → B and
-- then B → C, A's aliases keep A as their origin and A itself points at C: unmerging A returns A complete;
-- unmerging B returns B without A — the state "A inside B" is not rebuilt, A stays with C until it is unmerged.
create or replace function public.fn_broker_unmerge(p_from uuid, p_actor uuid default null)
 returns jsonb language plpgsql volatile security definer set search_path to '' set lock_timeout to '5s'
as $$
declare v_into uuid; v_keys text[]; n integer; v_staged jsonb;
begin
  select merged_into into v_into from public.broker_entities where id = p_from for update;
  if not found then raise exception 'BROKER_UNMERGE: that broker does not exist' using errcode = 'P0002'; end if;
  if v_into is null then raise exception 'BROKER_UNMERGE: that broker is not merged into another' using errcode = '55000'; end if;

  select coalesce(array_agg(alias_key), '{}') into v_keys
    from public.broker_aliases where origin_broker_id = p_from and broker_id = v_into;
  update public.broker_aliases set broker_id = p_from, origin_broker_id = null
   where origin_broker_id = p_from and broker_id = v_into;
  update public.broker_entities set merged_into = null, is_active = true, updated_at = now() where id = p_from;
  update public.broker_sender_queue set broker_id = p_from where broker_id = v_into and sender_key = any (v_keys);
  -- the listings that arrived under the aliases that came back; a listing with no recorded sender stays
  n := public.fn_broker_rekey('b:' || v_into::text, 'b:' || p_from::text, p_from, v_keys);
  v_staged := public.fn_broker_rekey_staged('b:' || v_into::text, 'b:' || p_from::text, p_from, v_keys);
  return jsonb_build_object('aliases_returned', coalesce(array_length(v_keys, 1), 0), 'listings_rekeyed', n, 'staged', v_staged);
end;
$$;
comment on function public.fn_broker_unmerge(uuid, uuid) is 'Manual Review: undoes a broker merge — the retired entry is active again, the aliases that were its own return to it, and the listings that arrived under those aliases are re-keyed back.';
revoke all on function public.fn_broker_unmerge(uuid, uuid) from public, anon, authenticated;
grant execute on function public.fn_broker_unmerge(uuid, uuid) to service_role;

create or replace function public.fn_broker_list()
 returns jsonb language sql stable set search_path to ''
as $$
  select coalesce(jsonb_agg(to_jsonb(t) order by t.is_active desc, lower(t.name)), '[]'::jsonb)
    from (
      select b.id, b.name, b.source, b.is_active, b.merged_into, m.name as merged_into_name, b.note,
             (select count(*) from public.cargo_listings x where x.broker_entity_id = b.id) as listings,
             (select coalesce(jsonb_agg(jsonb_build_object('alias_key', a.alias_key, 'raw', a.raw, 'source', a.source,
                                                           'moved', a.origin_broker_id is not null) order by a.alias_key), '[]'::jsonb)
                from public.broker_aliases a where a.broker_id = b.id) as aliases
        from public.broker_entities b
        left join public.broker_entities m on m.id = b.merged_into
    ) t
$$;
comment on function public.fn_broker_list() is 'The broker list for Manual Review: every broker with its aliases and how many listings are built on it.';
revoke all on function public.fn_broker_list() from public, anon, authenticated;
grant execute on function public.fn_broker_list() to service_role;

-- ── 6 · an unknown commodity name: who uses it ──────────────────────────────
-- p_name_key is the application's commodity key of the name (lib/sync/commodity.ts commodityKey): a listing
-- whose identity names the commodity as N:<that key> uses the name even when its wording differs slightly.
create or replace function public.fn_commodity_review_usage(p_raw_name text, p_name_key text default null)
 returns jsonb language sql stable set search_path to ''
as $$
  with u as (
    select x.ref, x.status::text as status, x.created_at
      from public.cargo_listings x
     where x.commodity_id is null
       and btrim(coalesce(p_raw_name, '')) <> ''
       and (lower(btrim(x.commodity_name)) = lower(btrim(p_raw_name))
            or (coalesce(p_name_key, '') <> '' and split_part(x.identity_key, '|', 4) = 'N:' || p_name_key))
  )
  select jsonb_build_object(
    'live', (select count(*) from u),
    'open', (select count(*) from u where status in ('IN', 'PARTIAL')),
    'sample_refs', coalesce((select jsonb_agg(s.ref) from (select ref from u where ref is not null order by created_at desc limit 5) s), '[]'::jsonb))
$$;
comment on function public.fn_commodity_review_usage(text, text) is 'How many live listings carry an unknown commodity name (and how many of them are open) — shown in Manual Review before the name is mapped.';
revoke all on function public.fn_commodity_review_usage(text, text) from public, anon, authenticated;
grant execute on function public.fn_commodity_review_usage(text, text) to service_role;

-- ── 7 · map the name ────────────────────────────────────────────────────────
-- p_mode 'alias': p_commodity_id is the commodity the name is another name for.
-- p_mode 'new'  : p_new = { name, family, regime, code, hazard_group, default_packing, dry_css, note }.
-- Every before-image is kept under classification_sync_audit.sync_label = 'review:<queue id>'.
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
comment on function public.fn_commodity_review_resolve(uuid, text, uuid, jsonb, text, uuid) is 'Manual Review: maps an unknown commodity name — as another name for a commodity already held, or as a new commodity with the contract''s fields — opens a new reference version and relinks the live listings that carry the name (each keeps a before-image; a listing a gate refuses is skipped and reported).';
revoke all on function public.fn_commodity_review_resolve(uuid, text, uuid, jsonb, text, uuid) from public, anon, authenticated;
grant execute on function public.fn_commodity_review_resolve(uuid, text, uuid, jsonb, text, uuid) to service_role;

-- ── 8 · undo a mapping ──────────────────────────────────────────────────────
-- Listings go back to their before-image: the classification trigger is off for the restore (it would otherwise
-- re-resolve the row), every other trigger runs. Of the identity only the COMMODITY part goes back — a sender
-- linked, unlinked or merged since the mapping keeps what was done to it. A listing whose commodity was changed
-- again since (or that is gone) is left alone and counted. The rows of open batches that the mapping released
-- are held again exactly as they were (the application kept their before-image on the row). A commodity created
-- by the mapping is removed; when something else uses it by now the undo refuses rather than leave a half-undone
-- catalogue.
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
comment on function public.fn_commodity_review_undo(uuid, uuid) is 'Manual Review: undoes a commodity mapping made by fn_commodity_review_resolve — listings return to their before-image, the alias / market names / created commodity are removed, the name is pending again. Rows of open batches that the mapping released are held again as they were.';
revoke all on function public.fn_commodity_review_undo(uuid, uuid) from public, anon, authenticated;
grant execute on function public.fn_commodity_review_undo(uuid, uuid) to service_role;

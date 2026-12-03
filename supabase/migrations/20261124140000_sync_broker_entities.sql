-- ════════════════════════════════════════════════════════════════════════
-- Data Sync · one broker across email, WhatsApp and the workbook (owner rulings, 25 Nov 2026)
--
-- A cargo's identity includes WHO circulates it. The three sources name that party differently — a mail
-- domain, a phone number, a name typed in a workbook cell — so one broker's cargo had three identities and
-- nothing matched across sources. The contacts registry could not help: fn_link_organization creates an
-- organisation for every distinct spelling (one broker stood as five organisations on 25 Nov 2026).
--
--   broker_entities        the controlled broker list. Starts from the vault's controlled brokers and the
--                          platform's own, consolidated; from then on the platform is the source.
--   broker_aliases         every way a broker is written → the broker. Keys are the sender keys of
--                          lib/sync/identity.ts: d:<mail domain> · e:<address> · p:<phone digits> · n:<name>.
--   broker_sender_queue    senders no alias knows. Their rows are NOT held (ruling): they are staged under a
--                          provisional sender and the sender waits here to be linked; linking re-keys its
--                          listings so they meet the other sources.
--   cargo_listings.broker_entity_id   the broker the listing's identity was built on.
--   cargo_listings.sender_key         the alias key the listing arrived under (a mail domain, an address, a phone
--                                     number, a name) — kept beside the broker, so a link made in Manual Review
--                                     can be undone and two merged brokers separated again, exactly.
--   sync_batch.file_sha256            the checksum of an uploaded workbook, so the same file a second time
--                                     is recognised before anything is parsed or staged.
--   fn_sync_backfill_identity(jsonb)  one-time / on-link write of identity keys for stored listings. The keys
--                                     are computed by the application (one definition, lib/sync/identity.ts);
--                                     this only stores them — without an updated_at bump or a match refresh,
--                                     because an identity key is not a commercial change.
--   fn_broker_load(jsonb)             loads a planned broker list (entities, aliases, listing links) in one
--                                     transaction. NO BROKER NAME IS IN THIS FILE: broker names are personal
--                                     data, so the list is loaded at run time from the vault workbook by
--                                     scripts/broker-load.ts, never committed.
--
-- Additive and idempotent. Service-role only. Plain SQL.
-- DOWN: supabase/rollback/20261124140000_sync_broker_entities_down.sql
-- ════════════════════════════════════════════════════════════════════════
set local lock_timeout = '5s';

-- ── 1 · the broker list ─────────────────────────────────────────────────────
create table if not exists public.broker_entities (
  id          uuid primary key default gen_random_uuid(),
  name        text not null,
  source      text not null default 'admin',
  is_active   boolean not null default true,
  merged_into uuid references public.broker_entities(id),
  note        text,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  constraint broker_entities_not_merged_into_self check (merged_into is distinct from id)
);
create unique index if not exists broker_entities_name_uq on public.broker_entities (lower(btrim(name)));
comment on table public.broker_entities is 'The controlled broker list: one row per broker, whatever the channel. A cargo''s identity is built on this id. Service-role only.';
comment on column public.broker_entities.source is 'Where the entry came from: vault-<date> (the one-time load), platform (consolidated from listings the vault did not know), admin.';

create table if not exists public.broker_aliases (
  alias_key  text primary key check (alias_key ~ '^[depn]:.+'),
  broker_id  uuid not null references public.broker_entities(id) on delete cascade,
  raw        text,
  source     text not null default 'admin',
  created_at timestamptz not null default now()
);
-- added by ALTER, not in the CREATE: a database that already has the table must get the column too
alter table public.broker_aliases
  add column if not exists origin_broker_id uuid references public.broker_entities(id) on delete set null;
create index if not exists broker_aliases_broker_idx on public.broker_aliases (broker_id);
comment on column public.broker_aliases.origin_broker_id is 'Set when a merge of two brokers moved this alias: the broker it belonged to before. Null = it has always belonged to broker_id. Lets a merge be undone.';
comment on table public.broker_aliases is 'How a broker is written → the broker. alias_key is a sender key of lib/sync/identity.ts: d:<mail domain>, e:<address>, p:<phone digits>, n:<name reduced to letters and digits>. One key, one broker.';

create table if not exists public.broker_sender_queue (
  sender_key  text primary key check (sender_key ~ '^[depn]:.+'),
  raw         text,
  source      text,
  sample_ref  text,
  seen_count  integer not null default 1,
  first_seen  timestamptz not null default now(),
  last_seen   timestamptz not null default now(),
  status      text not null default 'pending' check (status in ('pending', 'linked', 'ignored')),
  broker_id   uuid references public.broker_entities(id) on delete set null,
  resolved_by uuid,
  resolved_at timestamptz
);
create index if not exists broker_sender_queue_status_idx on public.broker_sender_queue (status, last_seen desc);
comment on table public.broker_sender_queue is 'Senders no alias knows yet. Their rows are staged under a provisional sender (never held); linking the sender to a broker re-keys its listings. Service-role only.';

alter table public.broker_entities     enable row level security;
alter table public.broker_aliases      enable row level security;
alter table public.broker_sender_queue enable row level security;
revoke all on table public.broker_entities, public.broker_aliases, public.broker_sender_queue from public, anon, authenticated;
grant all on table public.broker_entities, public.broker_aliases, public.broker_sender_queue to service_role;

alter table public.cargo_listings
  add column if not exists broker_entity_id uuid references public.broker_entities(id) on delete set null;
create index if not exists idx_cargo_listings_broker_entity on public.cargo_listings (broker_entity_id) where broker_entity_id is not null;
comment on column public.cargo_listings.broker_entity_id is 'The controlled broker (broker_entities) this listing''s identity was built on. Null = the sender is not linked to a broker yet (see broker_sender_queue).';
alter table public.cargo_listings add column if not exists sender_key text;
create index if not exists idx_cargo_listings_sender_key on public.cargo_listings (sender_key) where sender_key is not null;
comment on column public.cargo_listings.sender_key is 'The alias key the listing arrived under (d:<mail domain>, e:<address>, p:<phone digits>, n:<name>), whether or not it resolved to a broker. Not part of the identity; it records which sender a broker-keyed identity came from.';

-- ── 2 · the same workbook twice ─────────────────────────────────────────────
alter table public.sync_batch add column if not exists file_sha256 text;
create index if not exists idx_sync_batch_file_sha256 on public.sync_batch (file_sha256) where file_sha256 is not null;
comment on column public.sync_batch.file_sha256 is 'SHA-256 of the uploaded workbook this batch was staged from. The same checksum on a later upload means the same file: the upload stops with "already synced" unless the administrator asks to stage it anyway.';

-- ── 3 · unknown senders: one upsert per batch ───────────────────────────────
create or replace function public.fn_broker_queue_senders(p_rows jsonb)
 returns integer language plpgsql volatile set search_path to ''
as $$
declare n integer;
begin
  insert into public.broker_sender_queue as q (sender_key, raw, source, sample_ref)
  select distinct on (r->>'sender_key') r->>'sender_key', r->>'raw', r->>'source', r->>'sample_ref'
    from jsonb_array_elements(coalesce(p_rows, '[]'::jsonb)) r
   where coalesce(r->>'sender_key', '') ~ '^[depn]:.+'
     and not exists (select 1 from public.broker_aliases a where a.alias_key = r->>'sender_key')
  on conflict (sender_key) do update
    set seen_count = q.seen_count + 1, last_seen = now(),
        raw = coalesce(q.raw, excluded.raw), sample_ref = coalesce(excluded.sample_ref, q.sample_ref)
  where q.status = 'pending';
  get diagnostics n = row_count;
  return n;
end;
$$;
comment on function public.fn_broker_queue_senders(jsonb) is 'Queue (or count again) senders that no broker alias knows. A sender already linked or ignored is left alone.';
revoke all on function public.fn_broker_queue_senders(jsonb) from public, anon, authenticated;
grant execute on function public.fn_broker_queue_senders(jsonb) to service_role;

-- ── 4 · store identity keys computed by the application ─────────────────────
-- p_rows: [{ id, identity_key, identity_near, broker_entity_id, sender_key? }]. Only these columns are written
-- (sender_key only when the row carries it), and only the identity functions may skip the row triggers for
-- them: no updated_at bump, no match refresh, no claim sweep.
create or replace function public.fn_sync_backfill_identity(p_rows jsonb)
 returns integer language plpgsql volatile security definer set search_path to ''
as $$
declare n integer;
begin
  if coalesce(jsonb_typeof(p_rows), '') <> 'array' then
    raise exception 'IDENTITY_BACKFILL: expected a JSON array of {id, identity_key, identity_near, broker_entity_id}' using errcode = '22023';
  end if;
  alter table public.cargo_listings disable trigger user;
  update public.cargo_listings x
     set identity_key     = nullif(r->>'identity_key', ''),
         identity_near    = nullif(r->>'identity_near', ''),
         broker_entity_id = nullif(r->>'broker_entity_id', '')::uuid,
         sender_key       = case when r ? 'sender_key' then nullif(r->>'sender_key', '') else x.sender_key end,
         last_seen_at     = coalesce(x.last_seen_at, x.refreshed_at, x.created_at)
    from jsonb_array_elements(p_rows) r
   where x.id = (r->>'id')::uuid
     and (x.identity_key is distinct from nullif(r->>'identity_key', '')
       or x.identity_near is distinct from nullif(r->>'identity_near', '')
       or x.broker_entity_id is distinct from nullif(r->>'broker_entity_id', '')::uuid
       or (r ? 'sender_key' and x.sender_key is distinct from nullif(r->>'sender_key', ''))
       or x.last_seen_at is null);
  get diagnostics n = row_count;
  alter table public.cargo_listings enable trigger user;
  return n;
end;
$$;
comment on function public.fn_sync_backfill_identity(jsonb) is 'Stores identity keys the application computed for stored listings (lib/sync/identity.ts is the one definition). Writes identity_key, identity_near, broker_entity_id, sender_key (when given) and a first last_seen_at only, with the row triggers off for the statement. Service-role only; meant for the one-time backfill and for re-keying after a sender is linked to a broker.';
revoke all on function public.fn_sync_backfill_identity(jsonb) from public, anon, authenticated;
grant execute on function public.fn_sync_backfill_identity(jsonb) to service_role;

-- ── 5 · load a planned broker list ──────────────────────────────────────────
-- p_plan: { label, entities: [{name, source, note}], aliases: [{alias_key, broker, raw, source}] }
-- (`broker` is the entity NAME). Entities are matched by name, case-insensitively; an alias that already
-- points at another broker is left as it is and counted, never repointed.
create or replace function public.fn_broker_load(p_plan jsonb)
 returns jsonb language plpgsql volatile set search_path to ''
as $$
declare v_entities integer := 0; v_aliases integer := 0; v_kept integer := 0; v_cleared integer := 0;
begin
  insert into public.broker_entities (name, source, note)
  select distinct on (lower(btrim(e->>'name'))) btrim(e->>'name'), coalesce(e->>'source', 'admin'), e->>'note'
    from jsonb_array_elements(coalesce(p_plan->'entities', '[]'::jsonb)) e
   where btrim(coalesce(e->>'name', '')) <> ''
  on conflict ((lower(btrim(name)))) do nothing;
  get diagnostics v_entities = row_count;

  with wanted as (
    select distinct on (a->>'alias_key') a->>'alias_key' as alias_key, b.id as broker_id, a->>'raw' as raw, coalesce(a->>'source', 'admin') as source
      from jsonb_array_elements(coalesce(p_plan->'aliases', '[]'::jsonb)) a
      join public.broker_entities b on lower(btrim(b.name)) = lower(btrim(a->>'broker'))
     where coalesce(a->>'alias_key', '') ~ '^[depn]:.+'
  ), ins as (
    insert into public.broker_aliases (alias_key, broker_id, raw, source)
    select alias_key, broker_id, raw, source from wanted
    on conflict (alias_key) do nothing
    returning alias_key
  )
  select (select count(*) from ins), (select count(*) from wanted w join public.broker_aliases x on x.alias_key = w.alias_key and x.broker_id <> w.broker_id)
    into v_aliases, v_kept;

  -- a sender that now has an alias no longer waits in the queue
  update public.broker_sender_queue q
     set status = 'linked', broker_id = a.broker_id, resolved_at = now()
    from public.broker_aliases a
   where a.alias_key = q.sender_key and q.status = 'pending';
  get diagnostics v_cleared = row_count;

  return jsonb_build_object('entities_added', v_entities, 'aliases_added', v_aliases, 'aliases_kept_on_another_broker', v_kept,
                            'queue_entries_linked', v_cleared, 'label', p_plan->>'label');
end;
$$;
comment on function public.fn_broker_load(jsonb) is 'Loads a planned broker list (entities + aliases) in one transaction. Used by scripts/broker-load.ts for the one-time load from the vault and the consolidation of the platform''s own brokers. Never repoints an existing alias.';
revoke all on function public.fn_broker_load(jsonb) from public, anon, authenticated;
grant execute on function public.fn_broker_load(jsonb) to service_role;

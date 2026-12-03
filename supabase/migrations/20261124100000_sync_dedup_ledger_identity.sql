-- ════════════════════════════════════════════════════════════════════════
-- Data Sync · duplicate control for the mail sync (owner rulings, 24 Nov 2026)
--
-- Found on 24 Nov 2026: of 190 source emails, 115 had been read by the model
-- more than once (78 of them 4–8 times, across 32 batches). A cargo's
-- reference was a hash of nine fields AS THE MODEL WORDED THEM, so a re-read
-- that came back as "1 sp Greece" instead of "Greece" minted a second
-- reference: 56 re-read emails did, 97 extra references in all.
--
--   1 · cargo_listings.identity_key / identity_near / rev_no / last_seen_at
--       The contract's identity (load | discharge | commodity | sender |
--       qty_min | qty_max) built from RESOLVED facts by lib/sync/identity.ts.
--       identity_near (load | commodity | sender) finds possible duplicates.
--       A cargo seen again inside the window continues its record: rev_no + 1,
--       last_seen_at moved. Nothing here computes the key — staging does.
--   2 · sync_email_message — the message ledger. One row per source message
--       with the extraction it produced, so a message already staged or
--       committed is never sent to the model again, and a message whose batch
--       failed or was undone is staged again from the stored extraction.
--   3 · sync_dedup_settings — the recirculation window and the near-duplicate
--       tolerances (contract defaults: 21 days, 10 %, 3 days).
--
-- Additive and idempotent. Service-role only: no policy is created on the new
-- tables. Plain SQL.
-- DOWN: supabase/rollback/20261124100000_sync_dedup_ledger_identity_down.sql
-- ════════════════════════════════════════════════════════════════════════
set local lock_timeout = '5s';

-- ── 1 · identity on the listing ─────────────────────────────────────────────
alter table public.cargo_listings
  add column if not exists identity_key  text,
  add column if not exists identity_near text,
  add column if not exists rev_no        integer not null default 1,
  add column if not exists last_seen_at  timestamptz;

comment on column public.cargo_listings.identity_key  is 'Cargo identity (lib/sync/identity.ts): v1|load|discharge|commodity|sender|qty_min|qty_max from resolved facts. Null = the row never said enough to have one. Set by Data Sync staging.';
comment on column public.cargo_listings.identity_near is 'load|commodity|sender — the lookup key for possible duplicates (same sender, commodity and load side).';
comment on column public.cargo_listings.rev_no        is 'Revision of the record: 1 when first seen, +1 each time the same cargo is circulated again inside the window.';
comment on column public.cargo_listings.last_seen_at  is 'When a source message last carried this cargo. The recirculation window is measured from here.';

create index if not exists idx_cargo_listings_identity_key
  on public.cargo_listings (identity_key) where identity_key is not null;
create index if not exists idx_cargo_listings_identity_near
  on public.cargo_listings (identity_near) where identity_near is not null;

-- ── 2 · the message ledger ──────────────────────────────────────────────────
create table if not exists public.sync_email_message (
  message_key       text primary key,
  mailbox           text not null,
  sender            text,
  subject           text,
  received_at       timestamptz,
  content_sha       text not null,
  extractor_version text not null,
  cargo_count       integer not null default 0,
  vessel_count      integer not null default 0,
  extraction        jsonb not null default '{"cargo":[],"vessels":[]}'::jsonb,
  read_count        integer not null default 1,
  first_batch_id    uuid references public.sync_batch(id) on delete set null,
  last_batch_id     uuid references public.sync_batch(id) on delete set null,
  first_read_at     timestamptz not null default now(),
  last_read_at      timestamptz not null default now()
);
comment on table public.sync_email_message is 'Message ledger of the mail sync: one row per source message (RFC Message-ID, else a content hash) with the extraction the model returned. A message whose batch is open or committed is skipped on a later read; one whose batch failed or was undone is staged again from this extraction. Service-role only.';
comment on column public.sync_email_message.read_count is 'How many times the model has read this message. Above 1 only after an explicit re-extract.';
create index if not exists idx_sync_email_message_last_batch on public.sync_email_message (last_batch_id);

alter table public.sync_email_message enable row level security;
revoke all on table public.sync_email_message from public, anon, authenticated;
grant all on table public.sync_email_message to service_role;

-- Store what the model returned for each message: insert, or replace the
-- extraction and count the extra read.
create or replace function public.fn_sync_ledger_record(p_rows jsonb)
 returns integer language plpgsql volatile set search_path to ''
as $$
declare n integer;
begin
  insert into public.sync_email_message as m
    (message_key, mailbox, sender, subject, received_at, content_sha, extractor_version, cargo_count, vessel_count, extraction)
  select r->>'message_key', coalesce(r->>'mailbox', ''), r->>'sender', r->>'subject',
         nullif(r->>'received_at', '')::timestamptz, coalesce(r->>'content_sha', ''), coalesce(r->>'extractor_version', ''),
         coalesce(jsonb_array_length(r->'extraction'->'cargo'), 0),
         coalesce(jsonb_array_length(r->'extraction'->'vessels'), 0),
         coalesce(r->'extraction', '{"cargo":[],"vessels":[]}'::jsonb)
    from jsonb_array_elements(coalesce(p_rows, '[]'::jsonb)) r
   where coalesce(r->>'message_key', '') <> ''
  on conflict (message_key) do update
    set extraction = excluded.extraction, cargo_count = excluded.cargo_count, vessel_count = excluded.vessel_count,
        content_sha = excluded.content_sha, extractor_version = excluded.extractor_version,
        read_count = m.read_count + 1, last_read_at = now();
  get diagnostics n = row_count;
  return n;
end;
$$;
comment on function public.fn_sync_ledger_record(jsonb) is 'Message ledger: record the extraction of each message just read by the model (insert, or replace and count the read).';
revoke all on function public.fn_sync_ledger_record(jsonb) from public, anon, authenticated;
grant execute on function public.fn_sync_ledger_record(jsonb) to service_role;

-- Tie messages to the batch their records were staged into.
create or replace function public.fn_sync_ledger_mark_batch(p_keys text[], p_batch_id uuid)
 returns integer language plpgsql volatile set search_path to ''
as $$
declare n integer;
begin
  update public.sync_email_message
     set last_batch_id = p_batch_id, first_batch_id = coalesce(first_batch_id, p_batch_id)
   where message_key = any (coalesce(p_keys, array[]::text[]));
  get diagnostics n = row_count;
  return n;
end;
$$;
comment on function public.fn_sync_ledger_mark_batch(text[], uuid) is 'Message ledger: note the batch a set of messages was staged into.';
revoke all on function public.fn_sync_ledger_mark_batch(text[], uuid) from public, anon, authenticated;
grant execute on function public.fn_sync_ledger_mark_batch(text[], uuid) to service_role;

-- ── 3 · settings ────────────────────────────────────────────────────────────
create table if not exists public.sync_dedup_settings (
  id                   smallint primary key default 1 check (id = 1),
  window_days          integer not null default 21 check (window_days between 1 and 120),
  qty_pct              numeric not null default 10 check (qty_pct >= 0 and qty_pct <= 50),
  laycan_days          integer not null default 3 check (laycan_days between 0 and 30),
  hold_near_duplicates boolean not null default true,
  skip_processed_mail  boolean not null default true,
  updated_by           uuid,
  updated_at           timestamptz not null default now()
);
comment on table public.sync_dedup_settings is 'Duplicate control of the mail sync (one row): recirculation window in days, near-duplicate tolerances, and the two switches. Contract defaults 21 / 10 % / 3.';
insert into public.sync_dedup_settings (id) values (1) on conflict (id) do nothing;

alter table public.sync_dedup_settings enable row level security;
revoke all on table public.sync_dedup_settings from public, anon, authenticated;
grant all on table public.sync_dedup_settings to service_role;

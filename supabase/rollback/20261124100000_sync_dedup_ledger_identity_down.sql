-- DOWN for 20261124100000_sync_dedup_ledger_identity: removes the message ledger, the duplicate-control settings and
-- the identity columns on cargo_listings.
--
-- This DESTROYS data that cannot be rebuilt from anything else: the stored extraction of every message (without it
-- the next backfill sends that mail to the model again) and every listing's identity key, revision and last-seen
-- time. It therefore refuses unless the caller states that it knows:
--     set local asb.sync_dedup_down = 'ledger-exported:<where>';
-- The application code that reads these columns (lib/sync/sheets.ts, lib/sync/dedup.ts) must be rolled back FIRST:
-- staging selects identity_key from cargo_listings and fails once the column is gone.
set local lock_timeout = '5s';

do $$
begin
  if coalesce(current_setting('asb.sync_dedup_down', true), '') !~ '^ledger-exported:.+' then
    raise exception 'SYNC_DEDUP_DOWN_REFUSED: this drops the message ledger and the listing identity columns. Export public.sync_email_message first, then: set local asb.sync_dedup_down = ''ledger-exported:<where>'';'
      using errcode = '55000';
  end if;
end $$;

drop function if exists public.fn_sync_ledger_mark_batch(text[], uuid);
drop function if exists public.fn_sync_ledger_record(jsonb);
drop table if exists public.sync_dedup_settings;
drop table if exists public.sync_email_message;

drop index if exists public.idx_cargo_listings_identity_near;
drop index if exists public.idx_cargo_listings_identity_key;
alter table public.cargo_listings
  drop column if exists last_seen_at,
  drop column if exists rev_no,
  drop column if exists identity_near,
  drop column if exists identity_key;

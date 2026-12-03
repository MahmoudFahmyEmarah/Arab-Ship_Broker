-- DOWN for 20261124140000_sync_broker_entities: removes the broker list, its aliases, the sender queue, the
-- listing's broker column and the upload checksum on batches.
--
-- This DESTROYS the controlled broker list and every alias linked on the platform since the load — it cannot be
-- rebuilt from the repository (broker names are personal data and are never committed). It refuses unless the
-- caller states that it knows:
--     set local asb.sync_broker_down = 'brokers-exported:<where>';
-- Listings keep their identity_key text (it then names broker ids that no longer exist); run the identity
-- backfill again after rolling the application back, or follow with the DOWN of 20261124100000.
set local lock_timeout = '5s';

do $$
begin
  if coalesce(current_setting('asb.sync_broker_down', true), '') !~ '^brokers-exported:.+' then
    raise exception 'SYNC_BROKER_DOWN_REFUSED: this drops the controlled broker list and its aliases. Export public.broker_entities and public.broker_aliases first, then: set local asb.sync_broker_down = ''brokers-exported:<where>'';'
      using errcode = '55000';
  end if;
end $$;

drop function if exists public.fn_broker_load(jsonb);
drop function if exists public.fn_sync_backfill_identity(jsonb);
drop function if exists public.fn_broker_queue_senders(jsonb);

drop index if exists public.idx_sync_batch_file_sha256;
alter table public.sync_batch drop column if exists file_sha256;

drop index if exists public.idx_cargo_listings_sender_key;
alter table public.cargo_listings drop column if exists sender_key;
drop index if exists public.idx_cargo_listings_broker_entity;
alter table public.cargo_listings drop column if exists broker_entity_id;

drop table if exists public.broker_sender_queue;
drop table if exists public.broker_aliases;
drop table if exists public.broker_entities;

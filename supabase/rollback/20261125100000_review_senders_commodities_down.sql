-- DOWN for 20261125100000_review_senders_commodities: removes the Manual Review functions for senders, the
-- broker list and commodity mapping, and the queue's resolution column.
--
-- Nothing a reviewer DID is reverted: links, merges, aliases, new commodities and relinked listings stay as
-- they are (they are data, held in tables of the earlier migrations). What is lost is the ability to undo a
-- commodity mapping from the screen — the before-images under classification_sync_audit 'review:<id>' remain,
-- but the function that reads them is dropped. It refuses unless the caller states that it knows:
--     set local asb.review_functions_down = 'confirmed:<who>';
set local lock_timeout = '5s';

do $$
begin
  if coalesce(current_setting('asb.review_functions_down', true), '') !~ '^confirmed:.+' then
    raise exception 'REVIEW_FUNCTIONS_DOWN_REFUSED: this drops the Manual Review sender / broker / commodity functions; mappings made with them can no longer be undone from the screen. To proceed: set local asb.review_functions_down = ''confirmed:<who>'';'
      using errcode = '55000';
  end if;
end $$;

drop function if exists public.fn_commodity_review_undo(uuid, uuid);
drop function if exists public.fn_commodity_review_resolve(uuid, text, uuid, jsonb, text, uuid);
drop function if exists public.fn_commodity_review_usage(text, text);
drop function if exists public.fn_broker_list();
drop function if exists public.fn_broker_unmerge(uuid, uuid);
drop function if exists public.fn_broker_merge(uuid, uuid, uuid);
drop function if exists public.fn_broker_rename(uuid, text, text, uuid);
drop function if exists public.fn_broker_unlink_sender(text, uuid);
drop function if exists public.fn_broker_link_sender(text, uuid, text, text, uuid);
drop function if exists public.fn_cargo_identity_twins(text[], integer);
drop function if exists public.fn_broker_rekey_staged(text, text, uuid, text[]);
drop function if exists public.fn_broker_rekey(text, text, uuid, text[]);
drop function if exists public.fn_identity_swap(text, integer, text, text);

alter table public.commodity_review_queue drop constraint if exists commodity_review_queue_resolution_check;
alter table public.commodity_review_queue drop column if exists resolution;

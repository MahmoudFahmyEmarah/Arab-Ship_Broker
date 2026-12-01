-- DOWN for 20261130100000_sync_schedule_auto_commit: removes the scheduled sync's publisher, its switch and its
-- "try again" mark.
--
-- Roll the APPLICATION back first (the cron route calls fn_sync_commit_clean and reads both columns — with the
-- application still live every scheduled wake would answer with an error). Batches the publisher already
-- committed stay committed — each is undone, if it must be, with "Undo batch" in the console. The schedule's
-- slot is NOT moved back: the hour it had before is not kept anywhere, and a slot at any hour is served by
-- whatever daily wake the deployed vercel.json has. It refuses unless the caller says it knows:
--     set local asb.sync_auto_commit_down = 'confirmed:<who>';
set local lock_timeout = '5s';

do $$
begin
  if coalesce(current_setting('asb.sync_auto_commit_down', true), '') !~ '^confirmed:.+' then
    raise exception 'SYNC_AUTO_COMMIT_DOWN_REFUSED: roll the application back first, then: set local asb.sync_auto_commit_down = ''confirmed:<who>'';'
      using errcode = '55000';
  end if;
end $$;

drop function if exists public.fn_sync_commit_clean(uuid);
drop index if exists public.idx_sync_batch_publish_pending;
alter table public.sync_batch drop column if exists publish_pending_since;
alter table public.email_ingest_config drop column if exists schedule_auto_commit;

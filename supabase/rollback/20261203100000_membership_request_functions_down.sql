-- DOWN for 20261203100000_membership_request_functions: removes the two functions. No data is touched, so no
-- guard. After this, Admin → Company Members and Settings → My Company show no pending requests again.
set local lock_timeout = '5s';

drop function if exists public.fn_pending_membership_requests();
drop function if exists public.fn_decide_org_membership(uuid, uuid, boolean, boolean);

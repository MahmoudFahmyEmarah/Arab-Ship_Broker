-- Membership requests: restore fn_pending_membership_requests and fn_decide_org_membership.
--
-- Both existed only in the archived pre-baseline history (20260601000880 / 890), so neither was on the rebuilt
-- baseline nor on the production copy. Admin → Company Members and Settings → My Company call them; without
-- them the pending list is always empty and approve / decline fail. Bodies are the 20260601000890 versions
-- (domain_match included). Schema is unchanged; the three tables and fn_is_admin / fn_is_org_admin already exist.
-- Callable by signed-in members only (the functions check platform-admin or the company's own admin seat);
-- anon and PUBLIC get nothing.
set local lock_timeout = '5s';

create or replace function public.fn_pending_membership_requests()
returns table (
  org_id uuid, org_name text, user_id uuid, full_name text, email text,
  requested_company_name text, requested_email_domain text, domain_match boolean, requested_at timestamptz
)
language sql stable security definer set search_path = public
as $$
  select m.org_id, o.name, m.user_id, u.full_name, u.email,
         m.requested_company_name, m.requested_email_domain,
         (
           m.requested_email_domain is not null and (
             m.requested_email_domain = any (coalesce(o.email_domains, '{}'))
             or exists (
               select 1 from public.organization_members am
               join public.users au on au.id = am.user_id
               where am.org_id = o.id and am.status = 'active' and am.is_current
                 and lower(split_part(au.email, '@', 2)) = m.requested_email_domain
             )
           )
         ) as domain_match,
         m.added_at
  from public.organization_members m
  join public.organizations o on o.id = m.org_id
  join public.users u on u.id = m.user_id
  where m.status = 'pending'
    and (public.fn_is_admin() or public.fn_is_org_admin(m.org_id))
  order by m.added_at asc;
$$;

create or replace function public.fn_decide_org_membership(
  p_org_id uuid, p_user_id uuid, p_approve boolean, p_make_admin boolean default false
)
returns public.organization_members
language plpgsql security definer set search_path = public
as $$
declare
  v_row public.organization_members;
begin
  if not (public.fn_is_admin() or public.fn_is_org_admin(p_org_id)) then
    raise exception 'Not authorised to decide this request';
  end if;

  update public.organization_members
     set status      = case when p_approve then 'active' else 'rejected' end,
         is_current  = p_approve,
         member_role = case when p_approve and p_make_admin then 'admin' else member_role end,
         decided_at  = now(),
         decided_by  = auth.uid()
   where org_id = p_org_id and user_id = p_user_id
  returning * into v_row;

  if v_row.org_id is null then raise exception 'Request not found'; end if;
  return v_row;
end;
$$;

revoke all on function public.fn_pending_membership_requests() from public, anon;
revoke all on function public.fn_decide_org_membership(uuid, uuid, boolean, boolean) from public, anon;
grant execute on function public.fn_pending_membership_requests() to authenticated, service_role;
grant execute on function public.fn_decide_org_membership(uuid, uuid, boolean, boolean) to authenticated, service_role;

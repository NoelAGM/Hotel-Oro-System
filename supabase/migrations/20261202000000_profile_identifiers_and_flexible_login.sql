begin;

alter table oro_private.workspace_accounts drop constraint workspace_accounts_check;
alter table oro_private.workspace_accounts add constraint workspace_accounts_check check (
  role in ('admin_hours','administrator') or (role = 'employee_hours' and employee_id is not null)
);
create unique index if not exists workspace_accounts_profile_once
  on oro_private.workspace_accounts(owner_id, employee_id) where employee_id is not null;

create table if not exists oro_private.owner_login_profile (
  owner_id uuid primary key references auth.users(id) on delete cascade,
  employee_id text not null
);
alter table oro_private.owner_login_profile enable row level security;
revoke all on oro_private.owner_login_profile from public, anon, authenticated, service_role;

create or replace function public.oro_owner_login_profile()
returns text language sql stable security definer set search_path=pg_catalog,pg_temp
as $fn$
  select p.employee_id from oro_private.owner_login_profile p
  where p.owner_id = auth.uid()
    and exists(select 1 from oro_private.workspace w where w.owner_id=p.owner_id);
$fn$;

create or replace function public.oro_set_owner_login_profile(p_employee_id text)
returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp
as $fn$
declare ws oro_private.workspace%rowtype;
begin
  select * into ws from oro_private.workspace where owner_id=auth.uid() for update;
  if not found then raise exception using errcode='PT403',message='Owner access is required.'; end if;
  if p_employee_id is null then
    delete from oro_private.owner_login_profile where owner_id=ws.owner_id;
    return true;
  end if;
  if not exists(select 1 from jsonb_array_elements(ws.snapshot->'people') p
      where p->>'id'=p_employee_id and p->'active'='true'::jsonb)
     or exists(select 1 from oro_private.workspace_accounts a
      where a.owner_id=ws.owner_id and a.employee_id=p_employee_id) then
    raise exception using errcode='PT400',message='Choose an active employee profile without another login.';
  end if;
  insert into oro_private.owner_login_profile(owner_id,employee_id)
  values(ws.owner_id,p_employee_id)
  on conflict(owner_id) do update set employee_id=excluded.employee_id;
  return true;
end;
$fn$;

create or replace function public.oro_service_register_account(
  p_owner_id uuid,p_user_id uuid,p_role text,p_employee_id text default null)
returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp
as $fn$
begin
  if p_role is null or p_role not in ('admin_hours','administrator','employee_hours')
     or not exists(select 1 from oro_private.workspace where owner_id=p_owner_id)
     or (p_role='employee_hours' and p_employee_id is null) then return false; end if;
  if p_employee_id is not null and (
    not exists(select 1 from oro_private.workspace w
      cross join lateral jsonb_array_elements(w.snapshot->'people') p
      where w.owner_id=p_owner_id and p->>'id'=p_employee_id and p->'active'='true'::jsonb)
    or exists(select 1 from oro_private.owner_login_profile o
      where o.owner_id=p_owner_id and o.employee_id=p_employee_id)) then return false; end if;
  insert into oro_private.workspace_accounts(owner_id,user_id,role,employee_id)
  values(p_owner_id,p_user_id,p_role,p_employee_id) on conflict do nothing;
  return found;
end;
$fn$;

create or replace function public.oro_service_link_account(
  p_owner_id uuid,p_user_id uuid,p_employee_id text)
returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp
as $fn$
begin
  if not exists(select 1 from oro_private.workspace_accounts a
      where a.owner_id=p_owner_id and a.user_id=p_user_id and a.role in ('admin_hours','administrator')) then return false; end if;
  if p_employee_id is not null and (
    not exists(select 1 from oro_private.workspace w
      cross join lateral jsonb_array_elements(w.snapshot->'people') p
      where w.owner_id=p_owner_id and p->>'id'=p_employee_id and p->'active'='true'::jsonb)
    or exists(select 1 from oro_private.owner_login_profile o
      where o.owner_id=p_owner_id and o.employee_id=p_employee_id)) then return false; end if;
  update oro_private.workspace_accounts a set employee_id=p_employee_id
  where a.owner_id=p_owner_id and a.user_id=p_user_id;
  return found;
exception when unique_violation then return false;
end;
$fn$;

create or replace function public.oro_service_login_email(p_identity text)
returns text language plpgsql stable security definer set search_path=pg_catalog,pg_temp
as $fn$
declare login text := lower(trim(p_identity)); digits text := regexp_replace(p_identity,'[^0-9]','','g'); resolved text;
begin
  if length(login)<1 or length(login)>254 then return null; end if;
  if length(digits)=10 then digits:='1'||digits; end if;
  select case when count(distinct u.id)=1 then min(u.email) else null end into resolved
  from oro_private.workspace w
  cross join lateral jsonb_array_elements(w.snapshot->'people') p
  join auth.users u on u.id = coalesce(
    (select a.user_id from oro_private.workspace_accounts a where a.owner_id=w.owner_id and a.employee_id=p->>'id'),
    (select o.owner_id from oro_private.owner_login_profile o where o.owner_id=w.owner_id and o.employee_id=p->>'id'))
  where p->'active'='true'::jsonb and (
    lower(coalesce(p->>'loginUsername',''))=login
    or lower(coalesce(p->>'loginEmail',''))=login
    or lower(coalesce(p->>'name',''))=login
    or (length(digits)>=7 and
       (case when length(regexp_replace(coalesce(p->>'loginPhone',''),'[^0-9]','','g'))=10
        then '1'||regexp_replace(p->>'loginPhone','[^0-9]','','g')
        else regexp_replace(coalesce(p->>'loginPhone',''),'[^0-9]','','g') end)=digits)
    or (login ~ '^[0-9]+$' and length(login)<7 and p->>'code'=login)
  );
  return resolved;
end;
$fn$;

revoke execute on function public.oro_owner_login_profile(),
  public.oro_set_owner_login_profile(text),
  public.oro_service_register_account(uuid,uuid,text,text),
  public.oro_service_link_account(uuid,uuid,text),
  public.oro_service_login_email(text) from public,anon,authenticated,service_role;
grant execute on function public.oro_owner_login_profile(),public.oro_set_owner_login_profile(text) to authenticated;
grant execute on function public.oro_service_register_account(uuid,uuid,text,text),
  public.oro_service_link_account(uuid,uuid,text),public.oro_service_login_email(text) to service_role;

create or replace function oro_private.admin_save_team(p_expected_revision bigint,p_people jsonb,p_shifts jsonb)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp
as $fn$
declare
  ws oro_private.workspace%rowtype;
  person_fields constant text[] := array['id','name','code','company','role','contact','supervisor','skills','notes','loginUsername','loginPhone','loginEmail','active'];
begin
  select w.* into ws
  from oro_private.workspace w
  join oro_private.workspace_accounts a on a.owner_id = w.owner_id
  where a.user_id = auth.uid() and a.role = 'administrator' for update of w;
  if not found then raise exception using errcode = 'PT403', message = 'Administrator access is required.'; end if;
  if ws.revision is distinct from p_expected_revision then
    raise exception using errcode = 'PT409', message = 'The records changed in another session.';
  end if;
  if jsonb_typeof(p_people) is distinct from 'array' or pg_column_size(p_people) > 10000000 then
    raise exception using errcode = 'PT400', message = 'The employee list is invalid.';
  end if;
  if jsonb_array_length(p_people) > 50000 or exists (
    select 1 from jsonb_array_elements(p_people) p where jsonb_typeof(p) is distinct from 'object'
  ) then raise exception using errcode = 'PT400', message = 'The employee list is invalid.'; end if;
  if exists (
    select 1 from jsonb_array_elements(p_people) p
    where not (p ?& person_fields) or (p - person_fields) <> '{}'::jsonb
      or jsonb_typeof(p->'active') is distinct from 'boolean'
      or (p->>'id') !~ '^[A-Za-z0-9_-]{1,80}$'
      or trim(p->>'name') = '' or trim(p->>'code') = ''
      or exists (select 1 from unnest(person_fields) as f(field)
        where field <> 'active' and (jsonb_typeof(p->field) is distinct from 'string' or length(p->>field)>1500))
  ) or exists (
    select 1 from jsonb_array_elements(p_people) p
    group by regexp_replace(trim(lower(p->>'code')),'[[:space:]]+',' ','g') having count(*) > 1
  ) then raise exception using errcode = 'PT400', message = 'Check the employee names and codes.'; end if;
  if exists (
    with protected_ids as (
      select m->>'personId' as id from jsonb_array_elements(ws.snapshot->'moves') m where coalesce(m->>'personId','') <> ''
      union select s->>'personId' from jsonb_array_elements(ws.snapshot->'shifts') s
      union select employee_id from oro_private.workspace_accounts where owner_id=ws.owner_id and employee_id is not null
    )
    select 1 from protected_ids q where not exists(select 1 from jsonb_array_elements(p_people) p where p->>'id'=q.id)
  ) then raise exception using errcode = 'PT400', message = 'Archive an employee with history or a linked account.'; end if;
  if exists (
    select 1 from oro_private.workspace_accounts a
    cross join lateral jsonb_array_elements(ws.snapshot->'people') old
    cross join lateral jsonb_array_elements(p_people) replacement
    where a.owner_id=ws.owner_id and a.employee_id=old->>'id' and replacement->>'id'=a.employee_id
      and old->>'code' is distinct from replacement->>'code'
  ) then raise exception using errcode = 'PT400', message = 'The owner must remove the linked login before changing its employee code.'; end if;
  update oro_private.workspace set snapshot = jsonb_set(ws.snapshot,'{people}',p_people) where owner_id=ws.owner_id;
  perform oro_private.save_hours(p_expected_revision,p_shifts);
  return oro_private.admin_state();
end;
$fn$;


commit;

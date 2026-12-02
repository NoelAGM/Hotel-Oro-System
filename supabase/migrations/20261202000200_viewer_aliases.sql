begin;

create table oro_private.login_aliases (
  user_id uuid primary key references auth.users(id) on delete cascade,
  owner_id uuid not null references auth.users(id) on delete cascade,
  username text,
  phone text,
  check(username is not null or phone is not null),
  check(username is null or username ~ '^[a-z][a-z0-9._-]{2,31}$'),
  check(phone is null or phone ~ '^[0-9]{7,15}$')
);
create unique index login_aliases_username_unique on oro_private.login_aliases(username)
  where username is not null;
create unique index login_aliases_phone_unique on oro_private.login_aliases(phone)
  where phone is not null;
create index login_aliases_owner on oro_private.login_aliases(owner_id);
alter table oro_private.login_aliases enable row level security;
revoke all on oro_private.login_aliases from public,anon,authenticated,service_role;

create or replace function public.oro_service_register_account_v2(
  p_owner_id uuid,p_user_id uuid,p_role text,p_employee_id text,
  p_username text,p_phone text
)
returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp
as $fn$
declare name_key text := nullif(lower(trim(p_username)),'');
  phone_key text := nullif(regexp_replace(coalesce(p_phone,''),'[^0-9]','','g'),'');
begin
  if length(phone_key)=10 then phone_key:='1'||phone_key; end if;
  if p_role is null or p_role not in ('admin_hours','administrator','viewer','employee_hours')
     or not exists(select 1 from oro_private.workspace where owner_id=p_owner_id)
     or (p_role='employee_hours' and p_employee_id is null)
     or (p_role<>'viewer' and p_employee_id is null)
     or (name_key is not null and name_key !~ '^[a-z][a-z0-9._-]{2,31}$')
     or (phone_key is not null and phone_key !~ '^[0-9]{7,15}$')
     or ((name_key is not null or phone_key is not null) and p_role<>'viewer')
  then return false; end if;
  if p_employee_id is not null and (
    not exists(select 1 from oro_private.workspace w
      cross join lateral jsonb_array_elements(w.snapshot->'people') p
      where w.owner_id=p_owner_id and p->>'id'=p_employee_id and p->'active'='true'::jsonb)
    or exists(select 1 from oro_private.owner_login_profile o
      where o.owner_id=p_owner_id and o.employee_id=p_employee_id)) then return false; end if;
  if exists(select 1 from oro_private.workspace w
    cross join lateral jsonb_array_elements(w.snapshot->'people') p
    where w.owner_id=p_owner_id and (
      (name_key is not null and lower(coalesce(p->>'loginUsername',''))=name_key)
      or (phone_key is not null and
        (case when length(regexp_replace(coalesce(p->>'loginPhone',''),'[^0-9]','','g'))=10
          then '1'||regexp_replace(p->>'loginPhone','[^0-9]','','g')
          else regexp_replace(coalesce(p->>'loginPhone',''),'[^0-9]','','g') end)=phone_key)
    )) then return false; end if;
  insert into oro_private.workspace_accounts(owner_id,user_id,role,employee_id)
    values(p_owner_id,p_user_id,p_role,p_employee_id) on conflict do nothing;
  if not found then return false; end if;
  if name_key is not null or phone_key is not null then
    insert into oro_private.login_aliases(user_id,owner_id,username,phone)
      values(p_user_id,p_owner_id,name_key,phone_key);
  end if;
  insert into oro_private.audit_log(owner_id,actor_id,actor_label,actor_role,section,action,record_id,detail)
    values(p_owner_id,p_owner_id,'Owner','owner','access','account_created',p_user_id::text,
      jsonb_build_object('role',p_role,'employee_id',p_employee_id,'username',name_key,'phone',phone_key));
  return true;
exception when unique_violation then return false;
end;
$fn$;

create or replace function public.oro_service_login_email(p_identity text)
returns text language plpgsql stable security definer set search_path=pg_catalog,pg_temp
as $fn$
declare login text := lower(trim(p_identity));
  digits text := regexp_replace(p_identity,'[^0-9]','','g');
  resolved text;
begin
  if length(login)<1 or length(login)>254 then return null; end if;
  if length(digits)=10 then digits:='1'||digits; end if;
  select case when count(distinct found.id)=1 then min(found.email) else null end into resolved
  from (
    select u.id,u.email
    from oro_private.workspace w
    cross join lateral jsonb_array_elements(w.snapshot->'people') p
    join auth.users u on u.id=coalesce(
      (select a.user_id from oro_private.workspace_accounts a where a.owner_id=w.owner_id and a.employee_id=p->>'id'),
      (select o.owner_id from oro_private.owner_login_profile o where o.owner_id=w.owner_id and o.employee_id=p->>'id'))
    where p->'active'='true'::jsonb and (
      lower(coalesce(p->>'loginUsername',''))=login or lower(coalesce(p->>'loginEmail',''))=login
      or lower(coalesce(p->>'name',''))=login
      or (length(digits)>=7 and
        (case when length(regexp_replace(coalesce(p->>'loginPhone',''),'[^0-9]','','g'))=10
          then '1'||regexp_replace(p->>'loginPhone','[^0-9]','','g')
          else regexp_replace(coalesce(p->>'loginPhone',''),'[^0-9]','','g') end)=digits)
      or (login ~ '^[0-9]+$' and length(login)<7 and p->>'code'=login))
    union all
    select u.id,u.email from oro_private.login_aliases a join auth.users u on u.id=a.user_id
    where a.username=login or (length(digits)>=7 and a.phone=digits)
  ) found;
  return resolved;
end;
$fn$;

create or replace function oro_private.owner_accounts()
returns jsonb language plpgsql stable security definer set search_path=pg_catalog,pg_temp
as $fn$
declare saved jsonb; workspace_owner uuid;
begin
  select w.snapshot,w.owner_id into saved,workspace_owner from oro_private.workspace w
  where w.owner_id=auth.uid() or exists(select 1 from oro_private.workspace_accounts a
    where a.owner_id=w.owner_id and a.user_id=auth.uid() and a.role in ('administrator','viewer'));
  if not found then raise exception using errcode='PT403',message='Full workspace access is required.'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object(
    'user_id',a.user_id,'role',a.role,'email',u.email,'employee_id',a.employee_id,
    'name',p.value->>'name','code',p.value->>'code',
    'username',li.username,'phone',li.phone,'created_at',a.created_at
  ) order by a.created_at desc)
  from oro_private.workspace_accounts a join auth.users u on u.id=a.user_id
  left join oro_private.login_aliases li on li.user_id=a.user_id
  left join lateral (select x as value from jsonb_array_elements(saved->'people') x
    where x->>'id'=a.employee_id limit 1) p on true
  where a.owner_id=workspace_owner),'[]'::jsonb);
end;
$fn$;

revoke execute on function public.oro_service_register_account_v2(uuid,uuid,text,text,text,text)
  from public,anon,authenticated,service_role;
grant execute on function public.oro_service_register_account_v2(uuid,uuid,text,text,text,text) to service_role;

commit;


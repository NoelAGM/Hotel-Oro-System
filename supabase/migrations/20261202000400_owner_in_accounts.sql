begin;

create or replace function oro_private.owner_accounts()
returns jsonb language plpgsql stable security definer set search_path=pg_catalog,pg_temp
as $fn$
declare saved jsonb; workspace_owner uuid; primary_account jsonb; team_accounts jsonb;
begin
  select w.snapshot,w.owner_id into saved,workspace_owner from oro_private.workspace w
  where w.owner_id=auth.uid() or exists(select 1 from oro_private.workspace_accounts a
    where a.owner_id=w.owner_id and a.user_id=auth.uid() and a.role in ('administrator','viewer'));
  if not found then raise exception using errcode='PT403',message='Full workspace access is required.'; end if;

  select jsonb_build_object(
    'user_id',u.id,'role','owner','email',u.email,'employee_id',o.employee_id,
    'name',p.value->>'name','code',p.value->>'code',
    'username',p.value->>'loginUsername','phone',p.value->>'loginPhone','created_at',u.created_at)
  into primary_account
  from auth.users u
  left join oro_private.owner_login_profile o on o.owner_id=u.id
  left join lateral (select x as value from jsonb_array_elements(saved->'people') x
    where x->>'id'=o.employee_id limit 1) p on true
  where u.id=workspace_owner;

  select coalesce(jsonb_agg(jsonb_build_object(
    'user_id',a.user_id,'role',a.role,'email',u.email,'employee_id',a.employee_id,
    'name',p.value->>'name','code',p.value->>'code',
    'username',li.username,'phone',li.phone,'created_at',a.created_at
  ) order by a.created_at desc),'[]'::jsonb) into team_accounts
  from oro_private.workspace_accounts a join auth.users u on u.id=a.user_id
  left join oro_private.login_aliases li on li.user_id=a.user_id
  left join lateral (select x as value from jsonb_array_elements(saved->'people') x
    where x->>'id'=a.employee_id limit 1) p on true
  where a.owner_id=workspace_owner;

  return jsonb_build_array(primary_account)||team_accounts;
end;
$fn$;

commit;


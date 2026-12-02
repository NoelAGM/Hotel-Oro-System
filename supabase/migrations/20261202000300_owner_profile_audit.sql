begin;

create or replace function public.oro_set_owner_login_profile(p_employee_id text)
returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp
as $fn$
declare ws oro_private.workspace%rowtype; prior_id text;
begin
  select * into ws from oro_private.workspace where owner_id=auth.uid() for update;
  if not found then raise exception using errcode='PT403',message='Owner access is required.'; end if;
  select employee_id into prior_id from oro_private.owner_login_profile where owner_id=ws.owner_id;
  if p_employee_id is null then
    delete from oro_private.owner_login_profile where owner_id=ws.owner_id;
  else
    if not exists(select 1 from jsonb_array_elements(ws.snapshot->'people') p
        where p->>'id'=p_employee_id and p->'active'='true'::jsonb)
       or exists(select 1 from oro_private.workspace_accounts a
        where a.owner_id=ws.owner_id and a.employee_id=p_employee_id) then
      raise exception using errcode='PT400',message='Choose an active employee profile without another login.';
    end if;
    insert into oro_private.owner_login_profile(owner_id,employee_id)
    values(ws.owner_id,p_employee_id)
    on conflict(owner_id) do update set employee_id=excluded.employee_id;
  end if;
  if prior_id is distinct from p_employee_id then
    insert into oro_private.audit_log(owner_id,actor_id,actor_label,actor_role,section,action,record_id,before_value,after_value)
    values(ws.owner_id,ws.owner_id,'Owner','owner','access','owner_profile_changed',ws.owner_id::text,
      jsonb_build_object('employee_id',prior_id),jsonb_build_object('employee_id',p_employee_id));
  end if;
  return true;
end;
$fn$;

commit;


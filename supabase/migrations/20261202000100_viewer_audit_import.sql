begin;

alter table oro_private.workspace_accounts drop constraint workspace_accounts_role_check;
alter table oro_private.workspace_accounts add constraint workspace_accounts_role_check
  check(role in ('admin_hours','administrator','viewer','employee_hours'));
alter table oro_private.workspace_accounts drop constraint workspace_accounts_check;
alter table oro_private.workspace_accounts add constraint workspace_accounts_check
  check(role in ('admin_hours','administrator','viewer') or (role='employee_hours' and employee_id is not null));

create table oro_private.audit_log (
  id bigint generated always as identity primary key,
  owner_id uuid not null references auth.users(id) on delete cascade,
  actor_id uuid,
  actor_label text not null,
  actor_role text not null,
  section text not null,
  action text not null,
  record_id text,
  batch_id uuid,
  detail jsonb not null default '{}'::jsonb,
  before_value jsonb,
  after_value jsonb,
  occurred_at timestamptz not null default clock_timestamp()
);
create index audit_log_owner_latest on oro_private.audit_log(owner_id,id desc);
create index audit_log_owner_batch on oro_private.audit_log(owner_id,batch_id,id desc)
  where batch_id is not null;
create unique index audit_log_batch_once on oro_private.audit_log(owner_id,batch_id)
  where action='paper_import';
alter table oro_private.audit_log enable row level security;
revoke all on oro_private.audit_log from public,anon,authenticated,service_role;

update oro_private.workspace w
set snapshot=jsonb_set(w.snapshot,'{people}',(
  select coalesce(jsonb_agg(p.value||jsonb_build_object(
    'loginUsername',coalesce(p.value->>'loginUsername',''),
    'loginPhone',coalesce(p.value->>'loginPhone',''),
    'loginEmail',coalesce(p.value->>'loginEmail',''))),'[]'::jsonb)
  from jsonb_array_elements(w.snapshot->'people') p(value))),
  revision=w.revision+1,updated_at=clock_timestamp()
where exists(select 1 from jsonb_array_elements(w.snapshot->'people') p(value)
  where not (p.value ?& array['loginUsername','loginPhone','loginEmail']));

create or replace function oro_private.audit_workspace()
returns trigger language plpgsql security definer set search_path=pg_catalog,pg_temp
as $fn$
declare
  actor uuid := auth.uid();
  label text;
  role_name text;
  section_name text;
  change_row record;
  import_batch uuid := nullif(current_setting('oro.batch_id',true),'')::uuid;
begin
  if actor=NEW.owner_id then
    role_name := 'owner'; label := 'Owner';
  elsif actor is not null then
    select a.role,coalesce(p.value->>'name',u.email,'Team account')
      into role_name,label
    from oro_private.workspace_accounts a
    left join auth.users u on u.id=a.user_id
    left join lateral (
      select item as value from jsonb_array_elements(NEW.snapshot->'people') item
      where item->>'id'=a.employee_id limit 1
    ) p on true
    where a.owner_id=NEW.owner_id and a.user_id=actor;
  end if;
  role_name := coalesce(role_name,'system');
  label := coalesce(label,'System');
  if OLD.snapshot is distinct from NEW.snapshot then
    foreach section_name in array array['products','people','moves','shifts'] loop
      for change_row in
        select coalesce(previous.value->>'id',next.value->>'id') as record_id,
          previous.value as before_value,next.value as after_value
        from jsonb_array_elements(coalesce(OLD.snapshot->section_name,'[]'::jsonb)) previous(value)
        full join jsonb_array_elements(coalesce(NEW.snapshot->section_name,'[]'::jsonb)) next(value)
          on previous.value->>'id'=next.value->>'id'
        where previous.value is distinct from next.value
      loop
        insert into oro_private.audit_log(owner_id,actor_id,actor_label,actor_role,section,action,record_id,batch_id,before_value,after_value)
        values(NEW.owner_id,actor,label,role_name,section_name,
          case when change_row.before_value is null then 'created'
               when change_row.after_value is null then 'deleted' else 'updated' end,
          change_row.record_id,import_batch,change_row.before_value,change_row.after_value);
      end loop;
    end loop;
    if OLD.snapshot->'settings' is distinct from NEW.snapshot->'settings' then
      insert into oro_private.audit_log(owner_id,actor_id,actor_label,actor_role,section,action,before_value,after_value)
      values(NEW.owner_id,actor,label,role_name,'settings','updated',OLD.snapshot->'settings',NEW.snapshot->'settings');
    end if;
  end if;
  if OLD.schedule_token is distinct from NEW.schedule_token then
    insert into oro_private.audit_log(owner_id,actor_id,actor_label,actor_role,section,action,detail)
    values(NEW.owner_id,actor,label,role_name,'access',
      case when NEW.schedule_token is null then 'hours_link_disabled' else 'hours_link_created' end,'{}'::jsonb);
  end if;
  return NEW;
end;
$fn$;
create trigger audit_workspace_changes after update of snapshot,schedule_token
on oro_private.workspace for each row execute function oro_private.audit_workspace();

create or replace function public.oro_owner_audit(
  p_filter text default 'all',p_before bigint default null,p_limit integer default 60
)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog,pg_temp
as $fn$
declare owner uuid := auth.uid(); result jsonb;
begin
  if not exists(select 1 from oro_private.workspace w where w.owner_id=owner) and
     not exists(select 1 from oro_private.workspace_accounts a where a.user_id=owner and a.role in ('administrator','viewer')) then
    raise exception using errcode='PT403',message='Full workspace access is required to view change history.';
  end if;
  if not exists(select 1 from oro_private.workspace where owner_id=owner) then
    select a.owner_id into owner from oro_private.workspace_accounts a where a.user_id=auth.uid() and a.role in ('administrator','viewer');
  end if;
  if p_filter not in ('all','paper','hours','inventory','employees','access') then
    raise exception using errcode='PT400',message='Unknown history filter.';
  end if;
  select coalesce(jsonb_agg(to_jsonb(q) order by q.id desc),'[]'::jsonb) into result
  from (
    select id,actor_label,actor_role,section,action,record_id,batch_id,detail,
      before_value,after_value,occurred_at
    from oro_private.audit_log
    where owner_id=owner and (p_before is null or id<p_before)
      and (p_filter='all'
        or (p_filter='paper' and action='paper_import')
        or (p_filter='hours' and section='shifts')
        or (p_filter='inventory' and section in ('products','moves'))
        or (p_filter='employees' and section='people')
        or (p_filter='access' and section='access'))
    order by id desc limit least(greatest(p_limit,1),100)
  ) q;
  return result;
end;
$fn$;

create or replace function oro_private.import_paper_hours(
  p_expected_revision bigint,p_rows jsonb,p_batch_id uuid,p_source text,p_label text
)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp
as $fn$
declare ws oro_private.workspace%rowtype; previous_id bigint; work_rows jsonb; outcome jsonb; actor_label text; actor_role text;
begin
  select w.* into ws from oro_private.workspace w
  where w.owner_id=auth.uid() or exists(
    select 1 from oro_private.workspace_accounts a where a.owner_id=w.owner_id
      and a.user_id=auth.uid() and a.role in ('administrator','admin_hours'))
  for update of w;
  if not found then raise exception using errcode='PT403',message='Hours editing access is required.'; end if;
  if p_batch_id is null or p_source is null or length(p_source)>50000 or
     p_label is null or length(p_label)>120 or
     jsonb_typeof(p_rows) is distinct from 'array' or jsonb_array_length(p_rows) not between 1 and 300 then
    raise exception using errcode='PT400',message='The paper import is invalid or too large.';
  end if;
  select id into previous_id from oro_private.audit_log
    where owner_id=ws.owner_id and batch_id=p_batch_id and action='paper_import';
  if previous_id is not null then
    return jsonb_build_object('revision',ws.revision,'inserted',0,'already_imported',true,'batch_id',p_batch_id);
  end if;
  if p_expected_revision is distinct from ws.revision then
    raise exception using errcode='PT409',message='Hours changed. Review the import again before saving.';
  end if;
  select coalesce(jsonb_agg(s.value),'[]'::jsonb) into work_rows
    from jsonb_array_elements(ws.snapshot->'shifts') s(value) where s.value->>'kind'='work';
  perform set_config('oro.batch_id',p_batch_id::text,true);
  outcome := oro_private.save_hours(p_expected_revision,work_rows||p_rows);
  if ws.owner_id=auth.uid() then actor_label:='Owner'; actor_role:='owner';
  else
    select a.role,coalesce(p.value->>'name',u.email,'Team account')
      into actor_role,actor_label from oro_private.workspace_accounts a
      left join auth.users u on u.id=a.user_id
      left join lateral (
        select item as value from jsonb_array_elements(ws.snapshot->'people') item
        where item->>'id'=a.employee_id limit 1
      ) p on true
      where a.owner_id=ws.owner_id and a.user_id=auth.uid();
  end if;
  insert into oro_private.audit_log(owner_id,actor_id,actor_label,actor_role,section,action,batch_id,detail)
  values(ws.owner_id,auth.uid(),coalesce(actor_label,'Team account'),coalesce(actor_role,'system'),
    'shifts','paper_import',p_batch_id,
    jsonb_build_object('label',p_label,'source',p_source,'rows',p_rows,'count',jsonb_array_length(p_rows)));
  return outcome||jsonb_build_object('inserted',jsonb_array_length(p_rows),'batch_id',p_batch_id,'already_imported',false);
end;
$fn$;
create or replace function public.oro_import_paper_hours(
  p_expected_revision bigint,p_rows jsonb,p_batch_id uuid,p_source text,p_label text
)
returns jsonb language sql set search_path=pg_catalog,pg_temp
as $fn$ select oro_private.import_paper_hours(p_expected_revision,p_rows,p_batch_id,p_source,p_label); $fn$;

create or replace function public.oro_service_access_audit(
  p_owner_id uuid,p_actor_id uuid,p_action text,p_user_id uuid,p_detail jsonb default '{}'::jsonb
)
returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp
as $fn$
begin
  if p_owner_id is distinct from p_actor_id or
     not exists(select 1 from oro_private.workspace where owner_id=p_owner_id) or
     p_action not in ('account_created','account_linked','password_reset','account_revoked') or
     pg_column_size(p_detail)>5000 then return false; end if;
  insert into oro_private.audit_log(owner_id,actor_id,actor_label,actor_role,section,action,record_id,detail)
    values(p_owner_id,p_actor_id,'Owner','owner','access',p_action,p_user_id::text,coalesce(p_detail,'{}'::jsonb));
  return true;
end;
$fn$;

revoke execute on function oro_private.audit_workspace(),oro_private.import_paper_hours(bigint,jsonb,uuid,text,text),
  public.oro_owner_audit(text,bigint,integer),public.oro_import_paper_hours(bigint,jsonb,uuid,text,text),
  public.oro_service_access_audit(uuid,uuid,text,uuid,jsonb)
  from public,anon,authenticated,service_role;
grant execute on function public.oro_owner_audit(text,bigint,integer),
  public.oro_import_paper_hours(bigint,jsonb,uuid,text,text),
  oro_private.import_paper_hours(bigint,jsonb,uuid,text,text) to authenticated;
grant execute on function public.oro_service_access_audit(uuid,uuid,text,uuid,jsonb) to service_role;

insert into oro_private.audit_log(owner_id,actor_id,actor_label,actor_role,section,action,detail)
select owner_id,null,'System','system','access','audit_started',
  jsonb_build_object('note','Change history starts with this deployment.') from oro_private.workspace;

create or replace function oro_private.admin_state()
returns jsonb language plpgsql stable security definer set search_path = pg_catalog, pg_temp
as $fn$
declare packet jsonb;
begin
  select jsonb_build_object('state',w.snapshot || jsonb_build_object('revision',w.revision), 'updated_at',w.updated_at)
  into packet
  from oro_private.workspace w
  join oro_private.workspace_accounts a on a.owner_id = w.owner_id
  where a.user_id = auth.uid() and a.role in ('administrator','viewer');
  if not found then raise exception using errcode = 'PT403', message = 'Administrator access is required.'; end if;
  return packet;
end;
$fn$;

create or replace function oro_private.owner_accounts()
returns jsonb language plpgsql stable security definer set search_path = pg_catalog, pg_temp
as $fn$
declare saved jsonb; workspace_owner uuid;
begin
  select w.snapshot,w.owner_id into saved,workspace_owner from oro_private.workspace w
  where w.owner_id = auth.uid() or exists(select 1 from oro_private.workspace_accounts a
    where a.owner_id=w.owner_id and a.user_id=auth.uid() and a.role in ('administrator','viewer'));
  if not found then raise exception using errcode = 'PT403', message = 'Solo la cuenta propietaria puede administrar accesos.'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object(
    'user_id',a.user_id,'role',a.role,'email',u.email,'employee_id',a.employee_id,
    'name',p.value->>'name','code',p.value->>'code','created_at',a.created_at
  ) order by a.created_at desc)
  from oro_private.workspace_accounts a join auth.users u on u.id = a.user_id
  left join lateral (select x as value from jsonb_array_elements(saved->'people') x where x->>'id' = a.employee_id limit 1) p on true
  where a.owner_id = workspace_owner), '[]'::jsonb);
end;
$fn$;

create or replace function public.oro_service_register_account(
  p_owner_id uuid,p_user_id uuid,p_role text,p_employee_id text default null)
returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp
as $fn$
begin
  if p_role is null or p_role not in ('admin_hours','administrator','viewer','employee_hours')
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
  if not found then return false; end if;
  insert into oro_private.audit_log(owner_id,actor_id,actor_label,actor_role,section,action,record_id,detail)
  values(p_owner_id,p_owner_id,'Owner','owner','access','account_created',p_user_id::text,
    jsonb_build_object('role',p_role,'employee_id',p_employee_id));
  return true;
end;
$fn$;

create or replace function public.oro_service_link_account(
  p_owner_id uuid,p_user_id uuid,p_employee_id text)
returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp
as $fn$
begin
  if not exists(select 1 from oro_private.workspace_accounts a
      where a.owner_id=p_owner_id and a.user_id=p_user_id and a.role in ('admin_hours','administrator','viewer')) then return false; end if;
  if p_employee_id is not null and (
    not exists(select 1 from oro_private.workspace w
      cross join lateral jsonb_array_elements(w.snapshot->'people') p
      where w.owner_id=p_owner_id and p->>'id'=p_employee_id and p->'active'='true'::jsonb)
    or exists(select 1 from oro_private.owner_login_profile o
      where o.owner_id=p_owner_id and o.employee_id=p_employee_id)) then return false; end if;
  update oro_private.workspace_accounts a set employee_id=p_employee_id
  where a.owner_id=p_owner_id and a.user_id=p_user_id;
  if not found then return false; end if;
  insert into oro_private.audit_log(owner_id,actor_id,actor_label,actor_role,section,action,record_id,detail)
  values(p_owner_id,p_owner_id,'Owner','owner','access','account_linked',p_user_id::text,
    jsonb_build_object('employee_id',p_employee_id));
  return true;
exception when unique_violation then return false;
end;
$fn$;


commit;


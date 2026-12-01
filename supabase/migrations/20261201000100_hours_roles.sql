begin;

create table if not exists oro_private.workspace_accounts (
  owner_id uuid not null references auth.users(id) on delete cascade,
  user_id uuid primary key references auth.users(id) on delete cascade,
  role text not null check (role in ('admin_hours','employee_hours')),
  employee_id text,
  created_at timestamptz not null default now(),
  check ((role = 'admin_hours' and employee_id is null) or (role = 'employee_hours' and employee_id is not null))
);
create unique index if not exists workspace_accounts_employee_once
  on oro_private.workspace_accounts(owner_id, employee_id) where role = 'employee_hours';
alter table oro_private.workspace_accounts enable row level security;
revoke all on oro_private.workspace_accounts from public, anon, authenticated, service_role;
grant select, insert, delete on oro_private.workspace_accounts to service_role;
create policy workspace_accounts_service on oro_private.workspace_accounts
  for all to service_role using (true) with check (true);

create or replace function oro_private.account_role()
returns text language plpgsql stable security definer set search_path = pg_catalog, pg_temp
as $fn$
declare found_role text;
begin
  if exists (select 1 from oro_private.workspace where owner_id = auth.uid()) then return 'owner'; end if;
  select role into found_role from oro_private.workspace_accounts where user_id = auth.uid();
  if found_role is null then raise exception using errcode = 'PT403', message = 'Esta cuenta no tiene acceso a Hotel ORO.'; end if;
  return found_role;
end;
$fn$;

create or replace function oro_private.hours_snapshot()
returns jsonb language plpgsql stable security definer set search_path = pg_catalog, pg_temp
as $fn$
declare packet jsonb;
begin
  select jsonb_build_object(
    'revision',w.revision,'updated_at',w.updated_at,
    'people',coalesce((select jsonb_agg(jsonb_build_object(
      'id',p->>'id','name',p->>'name','code',p->>'code','company',p->>'company','active',p->'active'
    ) order by p->>'code') from jsonb_array_elements(w.snapshot->'people') p), '[]'::jsonb),
    'shifts',coalesce((select jsonb_agg(jsonb_build_object(
      'id',s->>'id','personId',s->>'personId','kind',s->>'kind','date',s->>'date',
      'start',s->>'start','end',s->>'end','pause',(s->>'pause')::integer
    ) order by s->>'date',s->>'start') from jsonb_array_elements(w.snapshot->'shifts') s), '[]'::jsonb)
  ) into packet
  from oro_private.workspace w
  where w.owner_id = auth.uid()
     or w.owner_id = (select a.owner_id from oro_private.workspace_accounts a
                      where a.user_id = auth.uid() and a.role = 'admin_hours');
  if not found then raise exception using errcode = 'PT403', message = 'Esta cuenta no puede ver las horas.'; end if;
  return packet;
end;
$fn$;

create or replace function oro_private.save_hours(p_expected_revision bigint, p_shifts jsonb)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp
as $fn$
declare ws oro_private.workspace%rowtype; is_owner boolean;
begin
  is_owner := exists (select 1 from oro_private.workspace where owner_id = auth.uid());
  if not is_owner and not exists (select 1 from oro_private.workspace_accounts where user_id = auth.uid() and role = 'admin_hours') then
    raise exception using errcode = 'PT403', message = 'Esta cuenta no puede cambiar las horas.';
  end if;
  if jsonb_typeof(p_shifts) is distinct from 'array' or pg_column_size(p_shifts) > 10000000 then
    raise exception using errcode = 'PT400', message = 'Los horarios no tienen un formato válido.';
  end if;
  select * into ws from oro_private.workspace where owner_id = case
    when is_owner then auth.uid()
    else (select owner_id from oro_private.workspace_accounts where user_id = auth.uid() and role = 'admin_hours') end
    for update;
  if not found or ws.revision <> p_expected_revision then
    raise exception using errcode = 'PT409', message = 'Los datos cambiaron en otra sesión. Vuelve a cargar las horas.';
  end if;
  if exists (
    select 1 from jsonb_array_elements(p_shifts) sh(s)
    where jsonb_typeof(s) <> 'object' or not (s ?& array['id','personId','kind','date','start','end','pause'])
      or s->>'kind' not in ('plan','work')
      or s->>'date' !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
      or s->>'start' !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$'
      or s->>'end' !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$'
      or coalesce(s->>'pause','') !~ '^[0-9]{1,4}$'
      or (s->>'pause')::integer >= 1440
      or not exists (select 1 from jsonb_array_elements(ws.snapshot->'people') p where p->>'id' = s->>'personId')
  ) then raise exception using errcode = 'PT400', message = 'Uno de los horarios tiene datos inválidos.'; end if;
  update oro_private.workspace
    set snapshot = jsonb_set(ws.snapshot,'{shifts}',coalesce((
      select jsonb_agg(sh.value || case when old.value ? 'note' then jsonb_build_object('note',old.value->'note') else '{}'::jsonb end)
      from jsonb_array_elements(p_shifts) sh(value)
      left join lateral (select prior as value from jsonb_array_elements(ws.snapshot->'shifts') prior
                         where prior->>'id' = sh.value->>'id' limit 1) old on true
    ),'[]'::jsonb)), revision = revision + 1, updated_at = clock_timestamp()
    where singleton;
  return jsonb_build_object('revision',ws.revision + 1,'updated_at',clock_timestamp());
end;
$fn$;

create or replace function oro_private.employee_snapshot()
returns jsonb language plpgsql stable security definer set search_path = pg_catalog, pg_temp
as $fn$
declare account oro_private.workspace_accounts%rowtype; packet jsonb;
begin
  select * into account from oro_private.workspace_accounts where user_id = auth.uid() and role = 'employee_hours';
  if not found then raise exception using errcode = 'PT403', message = 'Esta cuenta no tiene acceso de empleado.'; end if;
  select jsonb_build_object(
    'revision',w.revision,'updated_at',w.updated_at,
    'people',coalesce((select jsonb_agg(jsonb_build_object(
      'id',p->>'id','name',p->>'name','code',p->>'code','company',p->>'company','active',p->'active'
    )) from jsonb_array_elements(w.snapshot->'people') p where p->>'id' = account.employee_id),'[]'::jsonb),
    'shifts',coalesce((select jsonb_agg(jsonb_build_object(
      'id',s->>'id','personId',s->>'personId','kind',s->>'kind','date',s->>'date',
      'start',s->>'start','end',s->>'end','pause',(s->>'pause')::integer
    ) order by s->>'date',s->>'start') from jsonb_array_elements(w.snapshot->'shifts') s
       where s->>'personId' = account.employee_id and s->>'kind' in ('plan','work')),'[]'::jsonb)
  ) into packet from oro_private.workspace w where w.owner_id = account.owner_id;
  if not found or jsonb_array_length(packet->'people') = 0 then
    raise exception using errcode = 'PT403', message = 'El perfil del empleado ya no está activo.';
  end if;
  return packet;
end;
$fn$;

create or replace function oro_private.owner_accounts()
returns jsonb language plpgsql stable security definer set search_path = pg_catalog, pg_temp
as $fn$
declare saved jsonb;
begin
  select snapshot into saved from oro_private.workspace where owner_id = auth.uid();
  if not found then raise exception using errcode = 'PT403', message = 'Solo la cuenta propietaria puede administrar accesos.'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object(
    'user_id',a.user_id,'role',a.role,'email',u.email,'employee_id',a.employee_id,
    'name',p.value->>'name','code',p.value->>'code','created_at',a.created_at
  ) order by a.created_at desc)
  from oro_private.workspace_accounts a join auth.users u on u.id = a.user_id
  left join lateral (select x as value from jsonb_array_elements(saved->'people') x where x->>'id' = a.employee_id limit 1) p on true
  where a.owner_id = auth.uid()), '[]'::jsonb);
end;
$fn$;

create or replace function public.oro_account_role()
returns text language sql stable set search_path = pg_catalog, pg_temp as $fn$ select oro_private.account_role(); $fn$;
create or replace function public.oro_hours_state()
returns jsonb language sql stable set search_path = pg_catalog, pg_temp as $fn$ select oro_private.hours_snapshot(); $fn$;
create or replace function public.oro_employee_hours()
returns jsonb language sql stable set search_path = pg_catalog, pg_temp as $fn$ select oro_private.employee_snapshot(); $fn$;
create or replace function public.oro_save_hours(p_expected_revision bigint, p_shifts jsonb)
returns jsonb language sql set search_path = pg_catalog, pg_temp as $fn$ select oro_private.save_hours(p_expected_revision,p_shifts); $fn$;
create or replace function public.oro_owner_accounts()
returns jsonb language sql stable set search_path = pg_catalog, pg_temp as $fn$ select oro_private.owner_accounts(); $fn$;

create or replace function public.oro_service_owner(p_user_id uuid)
returns boolean language sql stable security definer set search_path = pg_catalog, pg_temp
as $fn$ select exists(select 1 from oro_private.workspace where owner_id = p_user_id); $fn$;

create or replace function public.oro_service_register_account(p_owner_id uuid,p_user_id uuid,p_role text,p_employee_id text default null)
returns boolean language plpgsql security definer set search_path = pg_catalog, pg_temp
as $fn$
begin
  if p_role not in ('admin_hours','employee_hours') or not exists(select 1 from oro_private.workspace where owner_id = p_owner_id) then return false; end if;
  if p_role = 'employee_hours' and not exists(
    select 1 from oro_private.workspace w, lateral jsonb_array_elements(w.snapshot->'people') p
    where w.owner_id = p_owner_id and p->>'id' = p_employee_id and p->>'active' = 'true'::jsonb
  ) then return false; end if;
  insert into oro_private.workspace_accounts(owner_id,user_id,role,employee_id)
    values(p_owner_id,p_user_id,p_role,p_employee_id);
  return true;
exception when unique_violation then return false;
end;
$fn$;

create or replace function public.oro_service_account_role(p_owner_id uuid,p_user_id uuid)
returns text language sql stable security definer set search_path = pg_catalog, pg_temp
as $fn$ select role from oro_private.workspace_accounts where owner_id = p_owner_id and user_id = p_user_id; $fn$;

create or replace function public.oro_service_revoke_account(p_owner_id uuid,p_user_id uuid)
returns boolean language sql security definer set search_path = pg_catalog, pg_temp
as $fn$ delete from oro_private.workspace_accounts where owner_id = p_owner_id and user_id = p_user_id returning true; $fn$;

revoke execute on all functions in schema oro_private from public,anon,authenticated,service_role;
revoke all on function public.oro_account_role(),public.oro_hours_state(),public.oro_employee_hours(),
  public.oro_save_hours(bigint,jsonb),public.oro_owner_accounts(),public.oro_service_owner(uuid),
  public.oro_service_register_account(uuid,uuid,text,text),public.oro_service_account_role(uuid,uuid),
  public.oro_service_revoke_account(uuid,uuid) from public,anon,authenticated,service_role;
grant execute on function oro_private.account_role(),oro_private.hours_snapshot(),oro_private.employee_snapshot(),
  oro_private.save_hours(bigint,jsonb),oro_private.owner_accounts(),public.oro_account_role(),
  public.oro_hours_state(),public.oro_employee_hours(),public.oro_save_hours(bigint,jsonb),public.oro_owner_accounts()
  to authenticated;
grant execute on function public.oro_service_owner(uuid),public.oro_service_register_account(uuid,uuid,text,text),
  public.oro_service_account_role(uuid,uuid),public.oro_service_revoke_account(uuid,uuid) to service_role;

commit;


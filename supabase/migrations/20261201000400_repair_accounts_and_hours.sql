begin;

create or replace function public.oro_service_register_account(
  p_owner_id uuid,
  p_user_id uuid,
  p_role text,
  p_employee_id text default null
)
returns boolean
language plpgsql
security definer
set search_path = pg_catalog, pg_temp
as $fn$
begin
  if p_role is null or p_role not in ('admin_hours','employee_hours')
     or not exists (select 1 from oro_private.workspace where owner_id = p_owner_id) then
    return false;
  end if;

  if p_role = 'employee_hours' then
    if not exists (
      select 1
      from oro_private.workspace w
      cross join lateral jsonb_array_elements(w.snapshot->'people') as profile(p)
      where w.owner_id = p_owner_id
        and p->>'id' = p_employee_id
        and p->'active' = 'true'::jsonb
    ) then
      return false;
    end if;
  elsif p_employee_id is not null then
    return false;
  end if;

  insert into oro_private.workspace_accounts(owner_id,user_id,role,employee_id)
  values (p_owner_id,p_user_id,p_role,p_employee_id)
  on conflict do nothing;
  return found;
end;
$fn$;

create or replace function oro_private.save_hours(p_expected_revision bigint, p_shifts jsonb)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, pg_temp
as $fn$
declare
  ws oro_private.workspace%rowtype;
  saved_at timestamptz;
  merged_shifts jsonb;
  allowed_fields constant text[] := array['id','personId','kind','date','start','end','pause'];
begin
  select w.* into ws
  from oro_private.workspace w
  where w.owner_id = auth.uid() or exists (
    select 1 from oro_private.workspace_accounts a
    where a.owner_id = w.owner_id and a.user_id = auth.uid() and a.role = 'admin_hours'
  )
  for update of w;
  if not found then
    raise exception using errcode = 'PT403', message = 'Esta cuenta no puede cambiar las horas.';
  end if;
  if ws.revision is distinct from p_expected_revision then
    raise exception using errcode = 'PT409', message = 'Las horas cambiaron en otra sesión. Vuelve a cargar la página e inténtalo de nuevo.';
  end if;
  if jsonb_typeof(p_shifts) is distinct from 'array' or pg_column_size(p_shifts) > 10000000 then
    raise exception using errcode = 'PT400', message = 'Las horas no tienen un formato válido.';
  end if;
  if jsonb_array_length(p_shifts) > 50000 or exists (
    select 1 from jsonb_array_elements(p_shifts) s where jsonb_typeof(s) is distinct from 'object'
  ) then
    raise exception using errcode = 'PT400', message = 'Las horas no tienen un formato válido.';
  end if;
  if exists (
    select 1 from jsonb_array_elements(p_shifts) s
    where not (s ?& allowed_fields)
       or (s - allowed_fields) <> '{}'::jsonb
       or jsonb_typeof(s->'id') is distinct from 'string'
       or (s->>'id') !~ '^[A-Za-z0-9_-]{1,80}$'
       or jsonb_typeof(s->'personId') is distinct from 'string'
       or s->>'kind' is distinct from 'work'
       or not coalesce((s->>'date') ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$', false)
       or not coalesce((s->>'start') ~ '^([01][0-9]|2[0-3]):[0-5][0-9]$', false)
       or not coalesce((s->>'end') ~ '^([01][0-9]|2[0-3]):[0-5][0-9]$', false)
       or jsonb_typeof(s->'pause') is distinct from 'number'
       or not coalesce((s->>'pause') ~ '^[0-9]{1,4}$', false)
       or not exists (
         select 1 from jsonb_array_elements(ws.snapshot->'people') p where p->>'id' = s->>'personId'
       )
  ) then
    raise exception using errcode = 'PT400', message = 'Revisa el empleado, la fecha, la entrada, la salida y el descanso.';
  end if;
  if exists (
    select 1
    from jsonb_array_elements(p_shifts) s
    where not pg_input_is_valid(s->>'date','date')
       or s->>'date' < '1900-01-01'
       or (s->>'pause')::integer >= mod(
         extract(epoch from ((s->>'end')::time - (s->>'start')::time))::integer / 60 + 1440, 1440)
  ) then
    raise exception using errcode = 'PT400', message = 'La fecha o duración de uno de los registros no es válida.';
  end if;
  if exists (
    with reserved as (
      select value->>'id' as id from jsonb_array_elements(ws.snapshot->'products')
      union all select value->>'id' from jsonb_array_elements(ws.snapshot->'people')
      union all select value->>'id' from jsonb_array_elements(ws.snapshot->'moves')
      union all select value->>'id' from jsonb_array_elements(ws.snapshot->'shifts') where value->>'kind' = 'plan'
    ), all_ids as (
      select id from reserved
      union all select value->>'id' from jsonb_array_elements(p_shifts)
    )
    select 1 from all_ids group by id having count(*) > 1
  ) then
    raise exception using errcode = 'PT400', message = 'Hay registros con un identificador repetido.';
  end if;
  if exists (
    with intervals as (
      select s->>'personId' as employee,
             (s->>'date')::date + (s->>'start')::time as starts_at,
             (s->>'date')::date + (s->>'end')::time +
               case when s->>'end' < s->>'start' then interval '1 day' else interval '0 days' end as ends_at
      from jsonb_array_elements(p_shifts) s
    ), ordered as (
      select starts_at, lag(ends_at) over (partition by employee order by starts_at, ends_at) as previous_end
      from intervals
    )
    select 1 from ordered where starts_at < previous_end
  ) then
    raise exception using errcode = 'PT400', message = 'Hay registros de horas que se cruzan para el mismo empleado.';
  end if;

  with original as (
    select value as shift from jsonb_array_elements(ws.snapshot->'shifts')
  ), records as (
    select sh.value || jsonb_build_object('note',coalesce(old.shift->>'note','')) as shift
    from jsonb_array_elements(p_shifts) sh(value)
    left join original old on old.shift->>'id' = sh.value->>'id'
    union all
    select shift from original where shift->>'kind' = 'plan'
  )
  select coalesce(jsonb_agg(shift order by shift->>'date',shift->>'start',shift->>'id'),'[]'::jsonb)
  into merged_shifts from records;

  saved_at := clock_timestamp();
  update oro_private.workspace
  set snapshot = jsonb_set(ws.snapshot,'{shifts}',merged_shifts),
      revision = ws.revision + 1,
      updated_at = saved_at
  where owner_id = ws.owner_id;
  return jsonb_build_object('revision',ws.revision + 1,'updated_at',saved_at);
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
    ) order by s->>'date',s->>'start') from jsonb_array_elements(w.snapshot->'shifts') s where s->>'kind' = 'work'), '[]'::jsonb)
  ) into packet
  from oro_private.workspace w
  where w.owner_id = auth.uid()
     or w.owner_id = (select a.owner_id from oro_private.workspace_accounts a
                      where a.user_id = auth.uid() and a.role = 'admin_hours');
  if not found then raise exception using errcode = 'PT403', message = 'Esta cuenta no puede ver las horas.'; end if;
  return packet;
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
       where s->>'personId' = account.employee_id and s->>'kind' = 'work'),'[]'::jsonb)
  ) into packet from oro_private.workspace w where w.owner_id = account.owner_id;
  if not found or jsonb_array_length(packet->'people') = 0 then
    raise exception using errcode = 'PT403', message = 'El perfil del empleado ya no está activo.';
  end if;
  return packet;
end;
$fn$;

create or replace function oro_private.shared_schedule(p_token text, p_week date)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp
as $fn$
declare
  week_start date := date_trunc('week', coalesce(p_week, (now() at time zone 'America/Puerto_Rico')::date)::timestamp)::date;
  saved jsonb;
  saved_at timestamptz;
begin
  if p_token is null or p_token !~ '^[a-f0-9]{64}$' then
    raise exception using errcode = 'PT404', message = 'Este enlace de horarios no está disponible.';
  end if;
  select snapshot, updated_at into saved, saved_at
  from oro_private.workspace where schedule_token = p_token;
  if not found then
    raise exception using errcode = 'PT404', message = 'Este enlace de horarios no está disponible.';
  end if;

  return (
    with shifts as (
      select s->>'personId' as person_id, s->>'kind' as kind, s->>'date' as day,
             s->>'start' as starts_at, s->>'end' as ends_at, s->'pause' as pause
      from jsonb_array_elements(saved->'shifts') as shift(s)
      where s->>'kind' = 'work'
        and s->>'date' between to_char(week_start, 'YYYY-MM-DD') and to_char(week_start + 6, 'YYYY-MM-DD')
    ),
    people as (
      select p->>'id' as id, p->>'name' as display_name
      from jsonb_array_elements(saved->'people') as person(p)
      where p->'active' = 'true'::jsonb or exists (select 1 from shifts where person_id = p->>'id')
    )
    select jsonb_build_object(
      'week', to_char(week_start, 'YYYY-MM-DD'),
      'updated_at', saved_at,
      'people', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'name', display_name) order by lower(display_name), id) from people), '[]'::jsonb),
      'shifts', coalesce((select jsonb_agg(jsonb_build_object(
        'personId', person_id, 'kind', kind, 'date', day, 'start', starts_at, 'end', ends_at, 'pause', pause
      ) order by day, starts_at, person_id, kind) from shifts), '[]'::jsonb)
    )
  );
end;
$fn$;

commit;


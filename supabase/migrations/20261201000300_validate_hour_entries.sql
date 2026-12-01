begin;
create or replace function oro_private.save_hours(p_expected_revision bigint, p_shifts jsonb)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp
as $fn$
declare ws oro_private.workspace%rowtype; is_owner boolean;
begin
  is_owner := exists (select 1 from oro_private.workspace where owner_id = auth.uid());
  if not is_owner and not exists (
    select 1 from oro_private.workspace_accounts where user_id = auth.uid() and role = 'admin_hours'
  ) then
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
  if exists(select 1 from jsonb_array_elements(p_shifts) s where jsonb_typeof(s) is distinct from 'object') then
    raise exception using errcode = 'PT400', message = 'Uno de los horarios tiene datos inválidos.';
  end if;
  if exists(select 1 from jsonb_array_elements(p_shifts) s
      where jsonb_object_length(s) <> 7
         or not (s ?& array['id','personId','kind','date','start','end','pause'])
         or jsonb_typeof(s->'id') is distinct from 'string'
         or jsonb_typeof(s->'personId') is distinct from 'string'
         or s->>'kind' not in ('plan','work')
         or s->>'date' !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
         or s->>'start' !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$'
         or s->>'end' !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$'
         or coalesce(s->>'pause','') !~ '^[0-9]{1,4}$'
         or not exists(select 1 from jsonb_array_elements(ws.snapshot->'people') p where p->>'id'=s->>'personId')) then
    raise exception using errcode = 'PT400', message = 'Uno de los horarios tiene datos inválidos.';
  end if;
  if exists(select 1 from jsonb_array_elements(p_shifts) s
      where to_char((s->>'date')::date,'YYYY-MM-DD') is distinct from s->>'date'
         or (s->>'pause')::integer >= mod(
           (split_part(s->>'end',':',1)::integer*60+split_part(s->>'end',':',2)::integer) -
           (split_part(s->>'start',':',1)::integer*60+split_part(s->>'start',':',2)::integer) + 1440,1440)) then
    raise exception using errcode = 'PT400', message = 'La fecha o duración de un horario no es válida.';
  end if;
  if exists(select 1 from jsonb_array_elements(p_shifts) s group by s->>'id' having count(*) > 1) then
    raise exception using errcode = 'PT400', message = 'El registro contiene horarios repetidos.';
  end if;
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
commit;


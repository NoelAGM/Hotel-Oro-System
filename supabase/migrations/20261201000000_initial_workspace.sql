begin;

create schema if not exists oro_private;
revoke all on schema oro_private from public, anon, authenticated, service_role;
grant usage on schema oro_private to anon, authenticated, service_role;

create table if not exists oro_private.workspace (
  singleton boolean primary key default true check (singleton),
  owner_id uuid not null references auth.users (id),
  snapshot jsonb not null default '{"schema":1,"products":[],"people":[],"moves":[],"shifts":[],"settings":{"weeklyMinutes":2400}}'::jsonb,
  revision bigint not null default 0 check (revision >= 0),
  updated_at timestamptz not null default now(),
  schedule_token text unique check (schedule_token ~ '^[a-f0-9]{64}$')
);
create table if not exists oro_private.owner_activation (
  singleton boolean primary key default true check (singleton),
  proof_hash text not null check (proof_hash ~ '^[a-f0-9]{64}$'),
  expires_at timestamptz not null,
  lease_id uuid,
  lease_until timestamptz,
  check ((lease_id is null) = (lease_until is null))
);
alter table oro_private.workspace enable row level security;
alter table oro_private.owner_activation enable row level security;
revoke all on all tables in schema oro_private from public, anon, authenticated, service_role;

create or replace function oro_private.owner_state()
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp
as $fn$
declare
  result jsonb;
begin
  select jsonb_build_object('state', snapshot || jsonb_build_object('revision', revision), 'updated_at', updated_at)
    into result
  from oro_private.workspace
  where owner_id = auth.uid();
  if not found then
    raise exception using errcode = 'PT403', message = 'Esta cuenta no tiene acceso de administración.';
  end if;
  return result;
end;
$fn$;

create or replace function oro_private.save_state(p_expected_revision bigint, p_state jsonb)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp
as $fn$
declare
  result jsonb;
begin
  if not exists (select 1 from oro_private.workspace where owner_id = auth.uid()) then
    raise exception using errcode = 'PT403', message = 'Esta cuenta no tiene acceso de administración.';
  end if;
  if p_state->>'schema' is distinct from '1'
     or jsonb_typeof(p_state->'products') is distinct from 'array'
     or jsonb_typeof(p_state->'people') is distinct from 'array'
     or jsonb_typeof(p_state->'moves') is distinct from 'array'
     or jsonb_typeof(p_state->'shifts') is distinct from 'array'
     or jsonb_typeof(p_state->'settings') is distinct from 'object'
     or pg_column_size(p_state) > 20000000 then
    raise exception using errcode = 'PT400', message = 'Los registros tienen un formato inesperado o superan el tamaño permitido.';
  end if;

  update oro_private.workspace
  set snapshot = p_state - 'revision', revision = revision + 1, updated_at = clock_timestamp()
  where owner_id = auth.uid() and revision = p_expected_revision
  returning jsonb_build_object('state', snapshot || jsonb_build_object('revision', revision), 'updated_at', updated_at)
    into result;
  if not found then
    raise exception using errcode = 'PT409', message = 'Los registros cambiaron en otro dispositivo. Vuelve a intentar.';
  end if;
  return result;
end;
$fn$;

create or replace function oro_private.manage_schedule_link(p_action text)
returns text language plpgsql security definer set search_path = pg_catalog, pg_temp
as $fn$
declare
  token text;
begin
  if not exists (select 1 from oro_private.workspace where owner_id = auth.uid()) then
    raise exception using errcode = 'PT403', message = 'Esta cuenta no tiene acceso de administración.';
  end if;
  case p_action
    when 'read' then
      select schedule_token into token from oro_private.workspace where owner_id = auth.uid();
    when 'create', 'rotate' then
      update oro_private.workspace
      set schedule_token = case
        when p_action = 'create' and schedule_token is not null then schedule_token
        else replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '')
      end
      where owner_id = auth.uid()
      returning schedule_token into token;
    when 'revoke' then
      update oro_private.workspace set schedule_token = null where owner_id = auth.uid();
    else
      raise exception using errcode = 'PT400', message = 'Acción de enlace desconocida.';
  end case;
  return token;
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
      where s->>'kind' in ('plan', 'work')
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

create or replace function oro_private.setup_status()
returns boolean language sql stable security definer set search_path = pg_catalog, pg_temp
as $fn$ select exists (select 1 from oro_private.workspace); $fn$;

create or replace function public.oro_owner_state()
returns jsonb language sql set search_path = pg_catalog, pg_temp
as $fn$ select oro_private.owner_state(); $fn$;

create or replace function public.oro_save_state(p_expected_revision bigint, p_state jsonb)
returns jsonb language sql set search_path = pg_catalog, pg_temp
as $fn$ select oro_private.save_state(p_expected_revision, p_state); $fn$;

create or replace function public.oro_manage_schedule_link(p_action text default 'read')
returns text language sql set search_path = pg_catalog, pg_temp
as $fn$ select oro_private.manage_schedule_link(p_action); $fn$;

create or replace function public.oro_shared_schedule(p_token text, p_week date default null)
returns jsonb language sql set search_path = pg_catalog, pg_temp
as $fn$ select oro_private.shared_schedule(p_token, p_week); $fn$;

create or replace function public.oro_setup_status()
returns boolean language sql stable set search_path = pg_catalog, pg_temp
as $fn$ select oro_private.setup_status(); $fn$;

grant select, insert on oro_private.workspace to service_role;
grant select, update, delete on oro_private.owner_activation to service_role;
create policy workspace_activation_service on oro_private.workspace for all to service_role using (true) with check (true);
create policy owner_activation_service on oro_private.owner_activation for all to service_role using (true) with check (true);

create or replace function public.oro_reserve_owner_setup(p_proof_hash text, p_lease_id uuid)
returns boolean language plpgsql set search_path = pg_catalog, pg_temp
as $fn$
begin
  update oro_private.owner_activation
  set lease_id = p_lease_id, lease_until = clock_timestamp() + interval '90 seconds'
  where singleton and p_lease_id is not null and proof_hash = p_proof_hash and expires_at > clock_timestamp()
    and (lease_until is null or lease_until < clock_timestamp())
    and not exists (select 1 from oro_private.workspace);
  return found;
end;
$fn$;

create or replace function public.oro_finish_owner_setup(p_lease_id uuid, p_user_id uuid)
returns boolean language plpgsql set search_path = pg_catalog, pg_temp
as $fn$
begin
  delete from oro_private.owner_activation
  where singleton and lease_id = p_lease_id and lease_until > clock_timestamp() and expires_at > clock_timestamp();
  if not found then return false; end if;
  insert into oro_private.workspace (owner_id) values (p_user_id);
  return true;
end;
$fn$;

create or replace function public.oro_release_owner_setup(p_lease_id uuid)
returns void language sql set search_path = pg_catalog, pg_temp
as $fn$
  update oro_private.owner_activation set lease_id = null, lease_until = null where lease_id = p_lease_id;
$fn$;

revoke execute on all functions in schema oro_private from public, anon, authenticated, service_role;
revoke all on function public.oro_owner_state(), public.oro_save_state(bigint, jsonb), public.oro_manage_schedule_link(text),
  public.oro_shared_schedule(text, date), public.oro_setup_status(), public.oro_reserve_owner_setup(text, uuid),
  public.oro_finish_owner_setup(uuid, uuid), public.oro_release_owner_setup(uuid)
  from public, anon, authenticated, service_role;

grant execute on function oro_private.owner_state(), oro_private.save_state(bigint, jsonb),
  oro_private.manage_schedule_link(text), public.oro_owner_state(), public.oro_save_state(bigint, jsonb),
  public.oro_manage_schedule_link(text) to authenticated;
grant execute on function oro_private.shared_schedule(text, date), oro_private.setup_status(),
  public.oro_shared_schedule(text, date), public.oro_setup_status() to anon, authenticated;
grant execute on function public.oro_reserve_owner_setup(text, uuid), public.oro_finish_owner_setup(uuid, uuid),
  public.oro_release_owner_setup(uuid) to service_role;

commit;


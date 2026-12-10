begin;

-- Keep BioTouch shifts out of legacy unauthenticated hours links.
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
        and not starts_with(s->>'id', 'biotouch-')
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

-- Reuse the private hours transaction and its authorization, optimistic revision,
-- overlap validation and replay receipt. No raw file or filename goes to the server.
create function public.oro_import_biotouch_hours(
  p_expected_revision bigint, p_rows jsonb, p_batch_id uuid
)
returns jsonb language plpgsql set search_path=pg_catalog,pg_temp
as $fn$
begin
  if jsonb_typeof(p_rows) is distinct from 'array' then
    raise exception using errcode='PT400', message='BioTouch shifts must be an array.';
  end if;
  if jsonb_array_length(p_rows) not between 1 and 300 or exists (
    select 1 from jsonb_array_elements(p_rows) row
    where not coalesce((row->>'id') ~ '^biotouch-[a-zA-Z0-9_-]{1,70}$', false)
       or row->'pause' is null or row->'pause' not in ('0'::jsonb, '30'::jsonb)
       or not coalesce((row->>'note') in ('BioTouch Time Card', 'BioTouch Punch Report'), false)
  ) then
    raise exception using errcode='PT400', message='The BioTouch batch is invalid or too large.';
  end if;

  return oro_private.import_paper_hours(
    p_expected_revision, p_rows, p_batch_id, '', 'BioTouch attendance'
  );
end;
$fn$;

revoke all on function public.oro_import_biotouch_hours(bigint,jsonb,uuid) from public,anon,authenticated;
grant execute on function public.oro_import_biotouch_hours(bigint,jsonb,uuid) to authenticated;

commit;

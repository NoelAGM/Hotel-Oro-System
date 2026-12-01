begin;
grant execute on function oro_private.owner_state(),oro_private.save_state(bigint,jsonb),
  oro_private.manage_schedule_link(text),public.oro_owner_state(),
  public.oro_save_state(bigint,jsonb),public.oro_manage_schedule_link(text)
  to authenticated;
grant execute on function oro_private.shared_schedule(text,date),oro_private.setup_status(),
  public.oro_shared_schedule(text,date),public.oro_setup_status()
  to anon,authenticated;
commit;


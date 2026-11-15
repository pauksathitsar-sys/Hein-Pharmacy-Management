-- Register one stable device identity per app installation and signed-in user.
create or replace function public.register_pharmacy_device(
  p_pharmacy_id uuid,
  p_device_id uuid,
  p_device_label text,
  p_platform text default 'android'
)
returns uuid
language plpgsql
security definer
set search_path = public, pg_temp, auth
as $$
declare
  v_device_id uuid;
begin
  if auth.uid() is null
     or p_pharmacy_id is null
     or p_device_id is null
     or length(trim(coalesce(p_device_label, ''))) = 0
     or p_platform not in ('android', 'web', 'windows') then
    raise exception 'invalid_device_registration' using errcode = '22023';
  end if;

  if not public.is_pharmacy_member(p_pharmacy_id) then
    raise exception 'not_authorized' using errcode = '42501';
  end if;

  insert into public.devices(id, pharmacy_id, user_id, label, platform, last_seen_at)
  values (p_device_id, p_pharmacy_id, auth.uid(), trim(p_device_label), p_platform, now())
  on conflict (id) do update
    set label = excluded.label,
        platform = excluded.platform,
        last_seen_at = now()
    where public.devices.pharmacy_id = excluded.pharmacy_id
      and public.devices.user_id = excluded.user_id
  returning id into v_device_id;

  if v_device_id is null then
    raise exception 'device_id_belongs_to_another_identity' using errcode = '42501';
  end if;

  return v_device_id;
end;
$$;

revoke all on function public.register_pharmacy_device(uuid, uuid, text, text) from public, anon;
grant execute on function public.register_pharmacy_device(uuid, uuid, text, text) to authenticated;

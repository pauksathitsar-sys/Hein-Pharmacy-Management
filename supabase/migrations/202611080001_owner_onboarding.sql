-- Self-service first-device onboarding.
-- An authenticated user may create a pharmacy they own; membership is never
-- granted to another user's account by this function.
create or replace function public.create_pharmacy_for_current_user(
  p_name text,
  p_device_id uuid,
  p_device_label text,
  p_platform text default 'android'
)
returns uuid
language plpgsql
security definer
set search_path = public, auth
as $$
declare
  v_user uuid := auth.uid();
  v_pharmacy uuid;
begin
  if v_user is null then
    raise exception 'Authentication required';
  end if;
  if length(trim(coalesce(p_name, ''))) < 2 then
    raise exception 'Pharmacy name must contain at least 2 characters';
  end if;
  if p_platform not in ('android', 'web', 'windows') then
    raise exception 'Unsupported device platform';
  end if;
  if p_device_id is null or length(trim(coalesce(p_device_label, ''))) = 0 then
    raise exception 'Device identity and label are required';
  end if;

  insert into public.pharmacies(name)
  values (trim(p_name))
  returning id into v_pharmacy;

  insert into public.pharmacy_members(pharmacy_id, user_id, role, active)
  values (v_pharmacy, v_user, 'owner', true);

  insert into public.devices(id, pharmacy_id, user_id, label, platform, last_seen_at)
  values (p_device_id, v_pharmacy, v_user, trim(p_device_label), p_platform, now());

  return v_pharmacy;
end;
$$;

revoke all on function public.create_pharmacy_for_current_user(text, uuid, text, text) from public;
grant execute on function public.create_pharmacy_for_current_user(text, uuid, text, text) to authenticated;

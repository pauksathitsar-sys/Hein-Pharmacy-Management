-- Safe metadata-only batch update for multi-device synchronization.
-- This RPC deliberately never accepts or writes batch quantity.
create or replace function public.update_pharmacy_batch_selling_price(
  p_pharmacy_id uuid,
  p_device_id uuid,
  p_batch_id uuid,
  p_selling_price numeric,
  p_updated_at timestamptz default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp, auth
as $$
declare
  v_batch public.batches%rowtype;
begin
  if auth.uid() is null
     or p_pharmacy_id is null
     or p_device_id is null
     or p_batch_id is null
     or p_selling_price is null
     or p_selling_price < 0 then
    raise exception 'invalid_batch_price_request' using errcode = '22023';
  end if;

  if not public.is_pharmacy_member(p_pharmacy_id) then
    raise exception 'not_authorized' using errcode = '42501';
  end if;

  if not exists (
    select 1 from public.devices d
    where d.id = p_device_id
      and d.pharmacy_id = p_pharmacy_id
      and d.user_id = auth.uid()
  ) then
    raise exception 'invalid_device' using errcode = '42501';
  end if;

  select * into v_batch
  from public.batches
  where id = p_batch_id
    and pharmacy_id = p_pharmacy_id
    and deleted_at is null
  for update;

  if not found then
    return jsonb_build_object(
      'status', 'conflict',
      'reason', 'batch_not_found_or_deleted',
      'batch_id', p_batch_id
    );
  end if;

  -- Intentionally update only price and metadata. Never write qty from a
  -- potentially stale offline device snapshot.
  update public.batches
  set selling_price = p_selling_price,
      updated_at = now(),
      version = version + 1
  where id = p_batch_id
    and pharmacy_id = p_pharmacy_id;

  return jsonb_build_object(
    'status', 'accepted',
    'batch_id', p_batch_id,
    'selling_price', p_selling_price
  );
end;
$$;

revoke all on function public.update_pharmacy_batch_selling_price(uuid, uuid, uuid, numeric, timestamptz) from public, anon;
grant execute on function public.update_pharmacy_batch_selling_price(uuid, uuid, uuid, numeric, timestamptz) to authenticated;

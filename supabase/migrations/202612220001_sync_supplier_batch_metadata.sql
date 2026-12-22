-- Sync supplier-edited batch metadata without overwriting stock quantity.
-- Quantity changes continue through the audited stock-adjustment RPC.
create or replace function public.update_pharmacy_batch_metadata(
  p_pharmacy_id uuid,
  p_device_id uuid,
  p_batch_id uuid,
  p_buying_cost numeric,
  p_selling_price numeric,
  p_expiry_date date,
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
     or p_buying_cost is null
     or p_selling_price is null
     or p_buying_cost < 0
     or p_selling_price < 0 then
    raise exception 'invalid_batch_metadata_request' using errcode = '22023';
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

  -- Metadata only: quantity remains exclusively controlled by atomic stock RPCs.
  update public.batches
  set buying_cost = p_buying_cost,
      selling_price = p_selling_price,
      expiry_date = p_expiry_date,
      updated_at = coalesce(p_updated_at, now()),
      version = version + 1
  where id = p_batch_id
    and pharmacy_id = p_pharmacy_id;

  return jsonb_build_object(
    'status', 'accepted',
    'batch_id', p_batch_id,
    'buying_cost', p_buying_cost,
    'selling_price', p_selling_price,
    'expiry_date', p_expiry_date
  );
end;
$$;

revoke all on function public.update_pharmacy_batch_metadata(uuid, uuid, uuid, numeric, numeric, date, timestamptz) from public, anon;
grant execute on function public.update_pharmacy_batch_metadata(uuid, uuid, uuid, numeric, numeric, date, timestamptz) to authenticated;

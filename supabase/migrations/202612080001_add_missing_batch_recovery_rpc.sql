-- Recover missing batch catalogue rows without overwriting existing Cloud stock.
-- This is intentionally separate from the one-time initial catalogue seed.
create or replace function public.recover_missing_pharmacy_batches(
  p_pharmacy_id uuid,
  p_device_id uuid,
  p_batches jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_inserted integer := 0;
  v_existing integer := 0;
  v_total integer := 0;
begin
  if auth.uid() is null then
    raise exception 'authentication_required' using errcode = '42501';
  end if;
  if not public.is_pharmacy_member(p_pharmacy_id)
     or not public.is_pharmacy_owner(p_pharmacy_id) then
    raise exception 'pharmacy_owner_required' using errcode = '42501';
  end if;
  if not exists (
    select 1 from public.devices d
    where d.id = p_device_id
      and d.pharmacy_id = p_pharmacy_id
      and d.user_id = auth.uid()
  ) then
    raise exception 'registered_device_required' using errcode = '42501';
  end if;
  if jsonb_typeof(coalesce(p_batches, '[]'::jsonb)) <> 'array'
     or jsonb_array_length(coalesce(p_batches, '[]'::jsonb)) = 0 then
    raise exception 'batch_payload_must_be_nonempty_array' using errcode = '22023';
  end if;

  select count(*) into v_total
  from jsonb_to_recordset(p_batches) as x(
    id uuid, product_id uuid, qty numeric, supplier_id uuid,
    buying_cost numeric, selling_price numeric, expiry_date date,
    supplier_name_snapshot text, source_key text,
    created_at timestamptz, updated_at timestamptz,
    deleted_at timestamptz, version bigint
  );

  if exists (
    select 1
    from jsonb_to_recordset(p_batches) as x(
      id uuid, product_id uuid, qty numeric, supplier_id uuid,
      buying_cost numeric, selling_price numeric, expiry_date date,
      supplier_name_snapshot text, source_key text,
      created_at timestamptz, updated_at timestamptz,
      deleted_at timestamptz, version bigint
    )
    where x.id is null or x.product_id is null or x.qty is null or x.qty < 0
       or (x.buying_cost is not null and x.buying_cost < 0)
       or (x.selling_price is not null and x.selling_price < 0)
       or not exists (
         select 1 from public.products p
         where p.id = x.product_id and p.pharmacy_id = p_pharmacy_id
       )
       or (x.supplier_id is not null and not exists (
         select 1 from public.suppliers s
         where s.id = x.supplier_id and s.pharmacy_id = p_pharmacy_id
       ))
  ) or v_total <> (
    select count(distinct x.id)
    from jsonb_to_recordset(p_batches) as x(id uuid)
  ) then
    raise exception 'invalid_or_duplicate_batch_rows' using errcode = '22023';
  end if;

  if exists (
    select 1
    from jsonb_to_recordset(p_batches) as x(id uuid)
    join public.batches b on b.id = x.id
    where b.pharmacy_id <> p_pharmacy_id
  ) then
    raise exception 'batch_uuid_belongs_to_another_pharmacy' using errcode = '23505';
  end if;

  -- Reject a reused source key belonging to a different Cloud UUID.
  if exists (
    select 1
    from jsonb_to_recordset(p_batches) as x(id uuid, source_key text)
    join public.batches b
      on b.pharmacy_id = p_pharmacy_id
     and nullif(trim(x.source_key), '') is not null
     and b.source_key = x.source_key
     and b.id <> x.id
  ) then
    raise exception 'batch_source_key_conflict' using errcode = '23505';
  end if;

  -- Existing UUIDs are never updated: their live quantities and metadata remain authoritative.
  insert into public.batches(
    id, pharmacy_id, product_id, buying_cost, selling_price, qty,
    expiry_date, supplier_id, supplier_name_snapshot, source_key,
    created_at, updated_at, deleted_at, version
  )
  select x.id, p_pharmacy_id, x.product_id, x.buying_cost, x.selling_price,
         x.qty, x.expiry_date, x.supplier_id, x.supplier_name_snapshot,
         nullif(trim(x.source_key), ''), coalesce(x.created_at, now()),
         coalesce(x.updated_at, x.created_at, now()), x.deleted_at,
         greatest(coalesce(x.version, 1), 1)
  from jsonb_to_recordset(p_batches) as x(
    id uuid, product_id uuid, qty numeric, supplier_id uuid,
    buying_cost numeric, selling_price numeric, expiry_date date,
    supplier_name_snapshot text, source_key text,
    created_at timestamptz, updated_at timestamptz,
    deleted_at timestamptz, version bigint
  )
  on conflict (id) do nothing;
  get diagnostics v_inserted = row_count;

  -- A UUID already present must refer to the same product; do not silently accept a collision.
  if exists (
    select 1
    from jsonb_to_recordset(p_batches) as x(id uuid, product_id uuid)
    join public.batches b on b.id = x.id and b.pharmacy_id = p_pharmacy_id
    where b.product_id <> x.product_id
  ) then
    raise exception 'batch_uuid_product_mismatch' using errcode = '23505';
  end if;

  v_existing := v_total - v_inserted;
  return jsonb_build_object(
    'status', 'accepted',
    'inserted', v_inserted,
    'already_present', v_existing,
    'submitted', v_total
  );
end;
$$;

revoke all on function public.recover_missing_pharmacy_batches(uuid, uuid, jsonb) from public, anon;
grant execute on function public.recover_missing_pharmacy_batches(uuid, uuid, jsonb) to authenticated;

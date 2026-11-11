-- One-time, owner-only initial catalogue seed for the Android local-first app.
-- This deliberately does not create general batch write policies or allow stock snapshots
-- to overwrite a non-empty cloud catalogue.
drop function if exists public.sync_catalogue_bundle(uuid, uuid, uuid, jsonb, jsonb, jsonb);

create or replace function public.sync_catalogue_bundle(
  p_pharmacy_id uuid,
  p_device_id uuid,
  p_operation_id uuid,
  p_suppliers jsonb,
  p_products jsonb,
  p_barcodes jsonb,
  p_batches jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_existing public.sync_operations%rowtype;
  v_suppliers integer := 0;
  v_products integer := 0;
  v_barcodes integer := 0;
  v_batches integer := 0;
  v_result jsonb;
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
  if p_operation_id is null then
    raise exception 'operation_id_required' using errcode = '22023';
  end if;
  if jsonb_typeof(coalesce(p_suppliers, '[]'::jsonb)) <> 'array'
     or jsonb_typeof(coalesce(p_products, '[]'::jsonb)) <> 'array'
     or jsonb_typeof(coalesce(p_barcodes, '[]'::jsonb)) <> 'array'
     or jsonb_typeof(coalesce(p_batches, '[]'::jsonb)) <> 'array' then
    raise exception 'catalogue_payloads_must_be_arrays' using errcode = '22023';
  end if;
  if jsonb_array_length(coalesce(p_products, '[]'::jsonb)) = 0
     or jsonb_array_length(coalesce(p_batches, '[]'::jsonb)) = 0 then
    raise exception 'products_and_batches_required' using errcode = '22023';
  end if;

  select * into v_existing
  from public.sync_operations
  where operation_id = p_operation_id
  for update;
  if found then
    if v_existing.pharmacy_id <> p_pharmacy_id
       or v_existing.device_id is distinct from p_device_id
       or v_existing.entity_type <> 'catalogue_seed' then
      raise exception 'operation_id_reused' using errcode = '23505';
    end if;
    if v_existing.status = 'accepted' then
      return coalesce(v_existing.response, jsonb_build_object('status','already_applied'));
    end if;
    raise exception 'catalogue_seed_operation_already_recorded' using errcode = '23505';
  end if;

  -- This is a one-time bootstrap only. Never overwrite stock or catalogue rows
  -- that may already have been changed by later sales, purchases, or another device.
  if exists (select 1 from public.suppliers where pharmacy_id = p_pharmacy_id)
     or exists (select 1 from public.products where pharmacy_id = p_pharmacy_id)
     or exists (select 1 from public.product_barcodes where pharmacy_id = p_pharmacy_id)
     or exists (select 1 from public.batches where pharmacy_id = p_pharmacy_id) then
    raise exception 'catalogue_seed_requires_empty_cloud_catalogue' using errcode = '55000';
  end if;

  if exists (
    select 1 from jsonb_to_recordset(coalesce(p_suppliers, '[]'::jsonb))
      as x(id uuid, name text)
    where x.id is null or nullif(trim(x.name), '') is null
  ) or (select count(*) from jsonb_to_recordset(coalesce(p_suppliers, '[]'::jsonb))
      as x(id uuid, name text)) <>
      (select count(distinct id) from jsonb_to_recordset(coalesce(p_suppliers, '[]'::jsonb))
      as x(id uuid, name text)) then
    raise exception 'invalid_or_duplicate_supplier_rows' using errcode = '22023';
  end if;

  if exists (
    select 1 from jsonb_to_recordset(coalesce(p_products, '[]'::jsonb))
      as x(id uuid, name text, name_key text)
    where x.id is null or nullif(trim(x.name), '') is null
       or nullif(trim(x.name_key), '') is null
  ) or (select count(*) from jsonb_to_recordset(coalesce(p_products, '[]'::jsonb))
      as x(id uuid, name text, name_key text)) <>
      (select count(distinct id) from jsonb_to_recordset(coalesce(p_products, '[]'::jsonb))
      as x(id uuid, name text, name_key text)) then
    raise exception 'invalid_or_duplicate_product_rows' using errcode = '22023';
  end if;

  if exists (
    select 1 from jsonb_to_recordset(coalesce(p_batches, '[]'::jsonb))
      as x(id uuid, product_id uuid, qty numeric, supplier_id uuid)
    where x.id is null or x.product_id is null or x.qty is null or x.qty < 0
       or not exists (
         select 1 from jsonb_to_recordset(coalesce(p_products, '[]'::jsonb))
           as p(id uuid) where p.id = x.product_id
       )
       or (x.supplier_id is not null and not exists (
         select 1 from jsonb_to_recordset(coalesce(p_suppliers, '[]'::jsonb))
           as s(id uuid) where s.id = x.supplier_id
       ))
  ) or (select count(*) from jsonb_to_recordset(coalesce(p_batches, '[]'::jsonb))
      as x(id uuid)) <>
      (select count(distinct id) from jsonb_to_recordset(coalesce(p_batches, '[]'::jsonb))
      as x(id uuid)) then
    raise exception 'invalid_or_duplicate_batch_rows' using errcode = '22023';
  end if;

  if exists (
    select 1 from jsonb_to_recordset(coalesce(p_barcodes, '[]'::jsonb))
      as x(id uuid, product_id uuid, barcode text)
    where x.id is null or x.product_id is null or nullif(trim(x.barcode), '') is null
       or not exists (
         select 1 from jsonb_to_recordset(coalesce(p_products, '[]'::jsonb))
           as p(id uuid) where p.id = x.product_id
       )
  ) then
    raise exception 'invalid_product_barcode_rows' using errcode = '22023';
  end if;

  insert into public.suppliers(
    id, pharmacy_id, name, phone, address, note, created_at, updated_at
  )
  select x.id, p_pharmacy_id, x.name, x.phone, x.address, x.note,
         coalesce(x.created_at, now()), coalesce(x.updated_at, now())
  from jsonb_to_recordset(coalesce(p_suppliers, '[]'::jsonb))
    as x(id uuid, name text, phone text, address text, note text,
         created_at timestamptz, updated_at timestamptz);
  get diagnostics v_suppliers = row_count;

  insert into public.products(
    id, pharmacy_id, name, name_key, barcode, min_stock,
    created_at, updated_at, deleted_at, version
  )
  select x.id, p_pharmacy_id, x.name, x.name_key, x.barcode,
         coalesce(x.min_stock,0), coalesce(x.created_at,now()),
         coalesce(x.updated_at,now()), x.deleted_at, greatest(coalesce(x.version,1),1)
  from jsonb_to_recordset(coalesce(p_products, '[]'::jsonb))
    as x(id uuid, name text, name_key text, barcode text, min_stock numeric,
         created_at timestamptz, updated_at timestamptz, deleted_at timestamptz,
         version bigint);
  get diagnostics v_products = row_count;

  insert into public.product_barcodes(
    id, pharmacy_id, product_id, barcode, kind, created_at
  )
  select x.id, p_pharmacy_id, x.product_id, x.barcode, coalesce(x.kind,'manufacturer'),
         coalesce(x.created_at,now())
  from jsonb_to_recordset(coalesce(p_barcodes, '[]'::jsonb))
    as x(id uuid, product_id uuid, barcode text, kind text, created_at timestamptz);
  get diagnostics v_barcodes = row_count;

  insert into public.batches(
    id, pharmacy_id, product_id, buying_cost, selling_price, qty, expiry_date,
    supplier_id, supplier_name_snapshot, source_key, created_at, updated_at,
    deleted_at, version
  )
  select x.id, p_pharmacy_id, x.product_id, x.buying_cost, x.selling_price,
         x.qty, x.expiry_date, x.supplier_id, x.supplier_name_snapshot,
         x.source_key, coalesce(x.created_at,now()), coalesce(x.updated_at,now()),
         x.deleted_at, greatest(coalesce(x.version,1),1)
  from jsonb_to_recordset(coalesce(p_batches, '[]'::jsonb))
    as x(id uuid, product_id uuid, buying_cost numeric, selling_price numeric,
         qty numeric, expiry_date date, supplier_id uuid,
         supplier_name_snapshot text, source_key text, created_at timestamptz,
         updated_at timestamptz, deleted_at timestamptz, version bigint);
  get diagnostics v_batches = row_count;

  v_result := jsonb_build_object(
    'status','accepted',
    'suppliers',v_suppliers,
    'products',v_products,
    'barcodes',v_barcodes,
    'batches',v_batches
  );
  insert into public.sync_operations(
    operation_id, pharmacy_id, device_id, entity_type, entity_id,
    operation, status, response
  ) values (
    p_operation_id, p_pharmacy_id, p_device_id, 'catalogue_seed',
    p_operation_id, 'upsert', 'accepted', v_result
  );
  return v_result;
end;
$$;

revoke all on function public.sync_catalogue_bundle(uuid,uuid,uuid,jsonb,jsonb,jsonb,jsonb) from public, anon;
grant execute on function public.sync_catalogue_bundle(uuid,uuid,uuid,jsonb,jsonb,jsonb,jsonb) to authenticated;

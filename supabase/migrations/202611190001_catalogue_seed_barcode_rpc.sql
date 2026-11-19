-- First-time catalogue seed RPC matching the Windows/Android seed payload.
-- Adds barcode mappings without changing the original six-argument catalogue RPC.
-- This migration does not execute a seed or modify pharmacy data.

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
security invoker
set search_path = public
as $$
declare
  v_suppliers integer := 0;
  v_products integer := 0;
  v_barcodes integer := 0;
  v_batches integer := 0;
begin
  if auth.uid() is null then
    raise exception 'Authentication required';
  end if;
  if not public.is_pharmacy_member(p_pharmacy_id) then
    raise exception 'Not a member of this pharmacy';
  end if;
  if not exists (
    select 1 from public.devices d
    where d.id = p_device_id
      and d.pharmacy_id = p_pharmacy_id
      and d.user_id = auth.uid()
  ) then
    raise exception 'Device is not registered to the current user and pharmacy';
  end if;
  if p_operation_id is null then
    raise exception 'Operation ID is required';
  end if;
  if jsonb_typeof(coalesce(p_suppliers, '[]'::jsonb)) <> 'array'
     or jsonb_typeof(coalesce(p_products, '[]'::jsonb)) <> 'array'
     or jsonb_typeof(coalesce(p_barcodes, '[]'::jsonb)) <> 'array'
     or jsonb_typeof(coalesce(p_batches, '[]'::jsonb)) <> 'array' then
    raise exception 'Catalogue payloads must be JSON arrays';
  end if;

  -- A retry after a lost response is successful and remains idempotent.
  if exists (
    select 1 from public.sync_operations
    where operation_id = p_operation_id
      and pharmacy_id = p_pharmacy_id
      and status = 'accepted'
  ) then
    return jsonb_build_object('status','already_applied');
  end if;

  -- This RPC establishes the initial stock baseline only. Never overwrite
  -- existing Cloud stock quantities through a catalogue snapshot.
  if exists (
    select 1 from public.batches
    where pharmacy_id = p_pharmacy_id
  ) then
    raise exception 'Cloud batches already exist; initial catalogue seed is closed';
  end if;

  if exists (
    select 1
    from jsonb_to_recordset(coalesce(p_products, '[]'::jsonb))
      as x(id uuid, name_key text)
    join public.products p
      on p.pharmacy_id = p_pharmacy_id
     and p.name_key = x.name_key
     and p.id <> x.id
  ) then
    raise exception 'Product name key is already assigned to another Cloud UUID';
  end if;

  if exists (
    select 1
    from jsonb_to_recordset(coalesce(p_suppliers, '[]'::jsonb))
      as x(id uuid, name text)
    join public.suppliers s
      on s.pharmacy_id = p_pharmacy_id
     and lower(trim(s.name)) = lower(trim(x.name))
     and s.id <> x.id
  ) then
    raise exception 'Supplier name is already assigned to another Cloud UUID';
  end if;

  insert into public.suppliers(
    id, pharmacy_id, name, phone, address, note, created_at, updated_at
  )
  select x.id, p_pharmacy_id, x.name, x.phone, x.address, x.note,
         coalesce(x.created_at, now()), coalesce(x.updated_at, now())
  from jsonb_to_recordset(coalesce(p_suppliers, '[]'::jsonb))
    as x(id uuid, name text, phone text, address text, note text,
         created_at timestamptz, updated_at timestamptz)
  where x.id is not null and nullif(trim(x.name),'') is not null
  on conflict (id) do update set
    name=excluded.name, phone=excluded.phone, address=excluded.address,
    note=excluded.note, updated_at=excluded.updated_at
  where public.suppliers.pharmacy_id = excluded.pharmacy_id;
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
         version bigint)
  where x.id is not null and nullif(trim(x.name),'') is not null
    and nullif(trim(x.name_key),'') is not null
  on conflict (id) do update set
    name=excluded.name, name_key=excluded.name_key, barcode=excluded.barcode,
    min_stock=excluded.min_stock, updated_at=excluded.updated_at,
    deleted_at=excluded.deleted_at, version=excluded.version
  where public.products.pharmacy_id = excluded.pharmacy_id;
  get diagnostics v_products = row_count;

  insert into public.product_barcodes(
    id, pharmacy_id, product_id, barcode, kind, created_at
  )
  select x.id, p_pharmacy_id, x.product_id, x.barcode,
         coalesce(nullif(trim(x.kind),''),'manufacturer'),
         coalesce(x.created_at, now())
  from jsonb_to_recordset(coalesce(p_barcodes, '[]'::jsonb))
    as x(id uuid, product_id uuid, barcode text, kind text, created_at timestamptz)
  where x.id is not null and x.product_id is not null
    and nullif(trim(x.barcode),'') is not null
  on conflict (id) do update set
    product_id=excluded.product_id, barcode=excluded.barcode,
    kind=excluded.kind
  where public.product_barcodes.pharmacy_id = excluded.pharmacy_id;
  get diagnostics v_barcodes = row_count;

  insert into public.batches(
    id, pharmacy_id, product_id, buying_cost, selling_price, qty, expiry_date,
    supplier_id, supplier_name_snapshot, source_key, created_at, updated_at,
    deleted_at, version
  )
  select x.id, p_pharmacy_id, x.product_id, x.buying_cost, x.selling_price,
         coalesce(x.qty,0), x.expiry_date, x.supplier_id,
         x.supplier_name_snapshot, x.source_key, coalesce(x.created_at,now()),
         coalesce(x.updated_at,now()), x.deleted_at, greatest(coalesce(x.version,1),1)
  from jsonb_to_recordset(coalesce(p_batches, '[]'::jsonb))
    as x(id uuid, product_id uuid, buying_cost numeric, selling_price numeric,
         qty numeric, expiry_date date, supplier_id uuid,
         supplier_name_snapshot text, source_key text, created_at timestamptz,
         updated_at timestamptz, deleted_at timestamptz, version bigint)
  where x.id is not null and x.product_id is not null
  on conflict (id) do update set
    product_id=excluded.product_id, buying_cost=excluded.buying_cost,
    selling_price=excluded.selling_price, qty=excluded.qty,
    expiry_date=excluded.expiry_date, supplier_id=excluded.supplier_id,
    supplier_name_snapshot=excluded.supplier_name_snapshot,
    source_key=excluded.source_key, updated_at=excluded.updated_at,
    deleted_at=excluded.deleted_at, version=excluded.version
  where public.batches.pharmacy_id = excluded.pharmacy_id;
  get diagnostics v_batches = row_count;

  insert into public.sync_operations(
    operation_id, pharmacy_id, device_id, entity_type, entity_id, operation,
    status, response
  ) values (
    p_operation_id, p_pharmacy_id, p_device_id, 'catalogue_bundle',
    p_operation_id, 'upsert', 'accepted',
    jsonb_build_object(
      'suppliers',v_suppliers,'products',v_products,
      'barcodes',v_barcodes,'batches',v_batches
    )
  );

  return jsonb_build_object(
    'status','accepted','suppliers',v_suppliers,
    'products',v_products,'barcodes',v_barcodes,'batches',v_batches
  );
end;
$$;

revoke all on function public.sync_catalogue_bundle(uuid,uuid,uuid,jsonb,jsonb,jsonb,jsonb) from public;
grant execute on function public.sync_catalogue_bundle(uuid,uuid,uuid,jsonb,jsonb,jsonb,jsonb) to authenticated;

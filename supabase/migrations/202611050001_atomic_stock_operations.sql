-- Hein Pharmacy: enforce atomic stock operations on the cloud.
-- Apply after 202611040001_initial_pharmacy_schema.sql on a staging project.
-- Client roles may read transaction history, but cannot write stock ledgers directly.
-- Sale and purchase writes must go through the RPCs below.

do $$
declare t text;
begin
  foreach t in array array[
    'batches','purchase_headers','purchase_items','sales','sale_items',
    'stock_movements','sync_operations'
  ] loop
    execute format('drop policy if exists %I on public.%I', t || '_member_insert', t);
    execute format('drop policy if exists %I on public.%I', t || '_member_update', t);
    execute format('drop policy if exists %I on public.%I', t || '_owner_delete', t);
  end loop;
end $$;

-- Only the authenticated owner/staff member may execute a transaction.
-- SECURITY DEFINER is narrowly scoped and all IDs are checked against the
-- requested pharmacy before any write occurs.

create or replace function public.record_pharmacy_sale(
  p_operation_id uuid,
  p_pharmacy_id uuid,
  p_device_id uuid,
  p_sale jsonb,
  p_items jsonb
) returns jsonb
language plpgsql
security definer
set search_path = public, auth
as $$
declare
  v_existing public.sync_operations%rowtype;
  v_item jsonb;
  v_batch public.batches%rowtype;
  v_sale_id uuid;
  v_item_id uuid;
  v_qty numeric(14,3);
  v_result jsonb;
begin
  if auth.uid() is null or not public.is_pharmacy_member(p_pharmacy_id) then
    raise exception 'not_authorized' using errcode = '42501';
  end if;
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'sale_items_required' using errcode = '22023';
  end if;
  if p_device_id is not null and not exists (
    select 1 from public.devices d
    where d.id = p_device_id and d.pharmacy_id = p_pharmacy_id
      and d.user_id = auth.uid()
  ) then
    raise exception 'invalid_device' using errcode = '42501';
  end if;

  select * into v_existing from public.sync_operations
  where operation_id = p_operation_id;
  if found then
    if v_existing.pharmacy_id <> p_pharmacy_id then
      raise exception 'operation_id_reused' using errcode = '23505';
    end if;
    return coalesce(v_existing.response, jsonb_build_object('status', v_existing.status));
  end if;

  v_sale_id := (p_sale->>'id')::uuid;
  if exists (
    select 1 from jsonb_array_elements(p_items) as item(value)
    group by value->>'batch_id' having count(*) > 1
  ) then
    raise exception 'duplicate_sale_batch' using errcode = '22023';
  end if;

  -- Lock and validate every requested batch before changing any quantity.
  for v_item in select value from jsonb_array_elements(p_items)
  loop
    v_qty := (v_item->>'qty')::numeric;
    if v_qty <= 0 then raise exception 'invalid_sale_quantity' using errcode = '22023'; end if;
    select * into v_batch from public.batches
    where id = (v_item->>'batch_id')::uuid
      and pharmacy_id = p_pharmacy_id
      and product_id = (v_item->>'product_id')::uuid
      and deleted_at is null
    for update;
    if not found or v_batch.qty < v_qty then
      v_result := jsonb_build_object(
        'status','conflict','reason','insufficient_stock',
        'batch_id',v_item->>'batch_id',
        'available',case when found then v_batch.qty else 0 end,
        'requested',v_qty
      );
      insert into public.sync_operations(
        operation_id,pharmacy_id,device_id,entity_type,entity_id,operation,status,response
      ) values (
        p_operation_id,p_pharmacy_id,p_device_id,'sale',v_sale_id,'sale','conflict',v_result
      );
      return v_result;
    end if;
  end loop;

  insert into public.sales(
    id,pharmacy_id,created_at,total,receipt_number,profit,device_id,sync_state
  ) values (
    v_sale_id,p_pharmacy_id,(p_sale->>'created_at')::timestamptz,
    (p_sale->>'total')::numeric,p_sale->>'receipt_number',
    coalesce((p_sale->>'profit')::numeric,0),p_device_id,'confirmed'
  );

  for v_item in select value from jsonb_array_elements(p_items)
  loop
    v_item_id := coalesce(nullif(v_item->>'id','')::uuid,gen_random_uuid());
    v_qty := (v_item->>'qty')::numeric;
    update public.batches set qty = qty - v_qty, updated_at = now(), version = version + 1
    where id = (v_item->>'batch_id')::uuid and pharmacy_id = p_pharmacy_id;
    insert into public.sale_items(
      id,pharmacy_id,sale_id,product_id,batch_id,qty,unit_price,unit_cost
    ) values (
      v_item_id,p_pharmacy_id,v_sale_id,(v_item->>'product_id')::uuid,
      (v_item->>'batch_id')::uuid,v_qty,(v_item->>'unit_price')::numeric,
      (v_item->>'unit_cost')::numeric
    );
    insert into public.stock_movements(
      id,pharmacy_id,product_id,batch_id,kind,qty,created_at,device_id,operation_id
    ) values (
      gen_random_uuid(),p_pharmacy_id,(v_item->>'product_id')::uuid,
      (v_item->>'batch_id')::uuid,'sale_out',v_qty,
      (p_sale->>'created_at')::timestamptz,p_device_id,p_operation_id
    );
  end loop;

  v_result := jsonb_build_object('status','accepted','sale_id',v_sale_id);
  insert into public.sync_operations(
    operation_id,pharmacy_id,device_id,entity_type,entity_id,operation,status,response
  ) values (
    p_operation_id,p_pharmacy_id,p_device_id,'sale',v_sale_id,'sale','accepted',v_result
  );
  return v_result;
end;
$$;

create or replace function public.record_pharmacy_purchase(
  p_operation_id uuid,
  p_pharmacy_id uuid,
  p_device_id uuid,
  p_purchase jsonb,
  p_items jsonb
) returns jsonb
language plpgsql
security definer
set search_path = public, auth
as $$
declare
  v_existing public.sync_operations%rowtype;
  v_item jsonb;
  v_purchase_id uuid;
  v_batch_id uuid;
  v_item_id uuid;
  v_qty numeric(14,3);
  v_result jsonb;
begin
  if auth.uid() is null or not public.is_pharmacy_member(p_pharmacy_id) then
    raise exception 'not_authorized' using errcode = '42501';
  end if;
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'purchase_items_required' using errcode = '22023';
  end if;
  if p_device_id is not null and not exists (
    select 1 from public.devices d
    where d.id = p_device_id and d.pharmacy_id = p_pharmacy_id
      and d.user_id = auth.uid()
  ) then
    raise exception 'invalid_device' using errcode = '42501';
  end if;

  select * into v_existing from public.sync_operations
  where operation_id = p_operation_id;
  if found then
    if v_existing.pharmacy_id <> p_pharmacy_id then
      raise exception 'operation_id_reused' using errcode = '23505';
    end if;
    return coalesce(v_existing.response, jsonb_build_object('status', v_existing.status));
  end if;

  v_purchase_id := (p_purchase->>'id')::uuid;
  insert into public.purchase_headers(
    id,pharmacy_id,supplier_id,supplier_name_snapshot,created_at,total
  ) values (
    v_purchase_id,p_pharmacy_id,nullif(p_purchase->>'supplier_id','')::uuid,
    p_purchase->>'supplier_name',(p_purchase->>'created_at')::timestamptz,
    (p_purchase->>'total')::numeric
  );

  for v_item in select value from jsonb_array_elements(p_items)
  loop
    v_qty := (v_item->>'qty')::numeric;
    if v_qty <= 0 then raise exception 'invalid_purchase_quantity' using errcode = '22023'; end if;
    if not exists (
      select 1 from public.products p
      where p.id = (v_item->>'product_id')::uuid
        and p.pharmacy_id = p_pharmacy_id and p.deleted_at is null
    ) then
      raise exception 'invalid_product' using errcode = '23503';
    end if;

    v_batch_id := coalesce(nullif(v_item->>'batch_id','')::uuid,gen_random_uuid());
    insert into public.batches(
      id,pharmacy_id,product_id,buying_cost,selling_price,qty,expiry_date,
      supplier_id,supplier_name_snapshot,source_key
    ) values (
      v_batch_id,p_pharmacy_id,(v_item->>'product_id')::uuid,
      (v_item->>'cost')::numeric,(v_item->>'selling_price')::numeric,v_qty,
      nullif(v_item->>'expiry_date','')::date,
      nullif(v_item->>'supplier_id','')::uuid,nullif(v_item->>'supplier_name',''),
      nullif(v_item->>'source_key','')
    );

    v_item_id := coalesce(nullif(v_item->>'id','')::uuid,gen_random_uuid());
    insert into public.purchase_items(
      id,pharmacy_id,purchase_id,product_id,batch_id,qty,cost
    ) values (
      v_item_id,p_pharmacy_id,v_purchase_id,(v_item->>'product_id')::uuid,
      v_batch_id,v_qty,(v_item->>'cost')::numeric
    );
    insert into public.stock_movements(
      id,pharmacy_id,product_id,batch_id,kind,qty,created_at,device_id,operation_id
    ) values (
      gen_random_uuid(),p_pharmacy_id,(v_item->>'product_id')::uuid,
      v_batch_id,'purchase_in',v_qty,
      (p_purchase->>'created_at')::timestamptz,p_device_id,p_operation_id
    );
  end loop;

  v_result := jsonb_build_object('status','accepted','purchase_id',v_purchase_id);
  insert into public.sync_operations(
    operation_id,pharmacy_id,device_id,entity_type,entity_id,operation,status,response
  ) values (
    p_operation_id,p_pharmacy_id,p_device_id,'purchase',v_purchase_id,'upsert','accepted',v_result
  );
  return v_result;
end;
$$;

revoke all on function public.record_pharmacy_sale(uuid,uuid,uuid,jsonb,jsonb) from public, anon;
revoke all on function public.record_pharmacy_purchase(uuid,uuid,uuid,jsonb,jsonb) from public, anon;
grant execute on function public.record_pharmacy_sale(uuid,uuid,uuid,jsonb,jsonb) to authenticated;
grant execute on function public.record_pharmacy_purchase(uuid,uuid,uuid,jsonb,jsonb) to authenticated;

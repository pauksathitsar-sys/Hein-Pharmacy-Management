-- Harden atomic sale/purchase RPCs without changing or migrating live data.
-- Apply only after the existing schema migrations have been reviewed on staging.
-- This migration replaces function definitions only; it does not execute transactions
-- or upload any pharmacy records.

create or replace function public.record_pharmacy_sale(
  p_operation_id uuid,
  p_pharmacy_id uuid,
  p_device_id uuid,
  p_sale jsonb,
  p_items jsonb
) returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp, auth
as $$
declare
  v_existing public.sync_operations%rowtype;
  v_item jsonb;
  v_batch public.batches%rowtype;
  v_sale_id uuid;
  v_item_id uuid;
  v_qty numeric(14,3);
  v_total numeric(14,2) := 0;
  v_profit numeric(14,2) := 0;
  v_result jsonb;
  v_missing_batch uuid;
begin
  if auth.uid() is null or p_operation_id is null or p_pharmacy_id is null then
    raise exception 'not_authorized' using errcode = '42501';
  end if;
  if not public.is_pharmacy_member(p_pharmacy_id) then
    raise exception 'not_authorized' using errcode = '42501';
  end if;
  if jsonb_typeof(p_sale) <> 'object'
     or jsonb_typeof(p_items) <> 'array'
     or jsonb_array_length(p_items) = 0 then
    raise exception 'invalid_sale_payload' using errcode = '22023';
  end if;
  if nullif(trim(p_sale->>'id'),'') is null
     or nullif(trim(p_sale->>'receipt_number'),'') is null
     or nullif(trim(p_sale->>'created_at'),'') is null
     or nullif(trim(p_sale->>'total'),'') is null then
    raise exception 'sale_header_fields_required' using errcode = '22023';
  end if;
  if (p_sale->>'total')::numeric < 0 then
    raise exception 'invalid_sale_total' using errcode = '22023';
  end if;
  if p_device_id is not null and not exists (
    select 1 from public.devices d
    where d.id = p_device_id and d.pharmacy_id = p_pharmacy_id
      and d.user_id = auth.uid()
  ) then
    raise exception 'invalid_device' using errcode = '42501';
  end if;

  -- Serialize identical operation UUIDs before checking the idempotency ledger.
  perform pg_advisory_xact_lock(hashtextextended(p_operation_id::text, 0));
  select * into v_existing from public.sync_operations
  where operation_id = p_operation_id;
  if found then
    if v_existing.pharmacy_id <> p_pharmacy_id
       or v_existing.entity_type <> 'sale'
       or v_existing.entity_id <> (p_sale->>'id')::uuid then
      raise exception 'operation_id_reused' using errcode = '23505';
    end if;
    return coalesce(v_existing.response, jsonb_build_object('status',v_existing.status));
  end if;

  v_sale_id := (p_sale->>'id')::uuid;
  if exists (
    select 1 from jsonb_array_elements(p_items) as item(value)
    group by value->>'batch_id' having count(*) > 1
  ) then
    raise exception 'duplicate_sale_batch' using errcode = '22023';
  end if;
  if exists (
    select 1 from jsonb_array_elements(p_items) as item(value)
    where nullif(value->>'id','') is null
       or nullif(value->>'product_id','') is null
       or nullif(value->>'batch_id','') is null
       or nullif(value->>'qty','') is null
       or nullif(value->>'unit_price','') is null
       or nullif(value->>'unit_cost','') is null
       or (value->>'qty')::numeric <= 0
       or (value->>'unit_price')::numeric < 0
       or (value->>'unit_cost')::numeric < 0
  ) then
    raise exception 'invalid_sale_item' using errcode = '22023';
  end if;
  if exists (
    select value->>'id'
    from jsonb_array_elements(p_items) as item(value)
    group by value->>'id' having count(*) > 1
  ) then
    raise exception 'duplicate_sale_item_id' using errcode = '22023';
  end if;

  -- Lock requested batches in a stable UUID order to reduce deadlock risk.
  for v_batch in
    select b.* from public.batches b
    join (
      select distinct (value->>'batch_id')::uuid as batch_id
      from jsonb_array_elements(p_items) as item(value)
    ) requested on requested.batch_id = b.id
    where b.pharmacy_id = p_pharmacy_id
    order by b.id
    for update of b
  loop
    null;
  end loop;

  -- Reject missing, deleted, cross-pharmacy, or mismatched product/batch pairs.
  select (item.value->>'batch_id')::uuid into v_missing_batch
  from jsonb_array_elements(p_items) as item(value)
  left join public.batches b
    on b.id = (item.value->>'batch_id')::uuid
   and b.pharmacy_id = p_pharmacy_id
   and b.product_id = (item.value->>'product_id')::uuid
   and b.deleted_at is null
  where b.id is null
  limit 1;
  if v_missing_batch is not null then
    raise exception 'invalid_sale_batch:%', v_missing_batch using errcode = '23503';
  end if;

  -- Calculate trusted totals from line items; never trust client-supplied totals.
  select round(sum((value->>'qty')::numeric * (value->>'unit_price')::numeric),2),
         round(sum((value->>'qty')::numeric *
           ((value->>'unit_price')::numeric - (value->>'unit_cost')::numeric)),2)
    into v_total, v_profit
  from jsonb_array_elements(p_items) as item(value);
  if abs(v_total - (p_sale->>'total')::numeric) > 0.01 then
    raise exception 'sale_total_mismatch' using errcode = '22023';
  end if;

  -- A stock shortage is a durable conflict response for this operation UUID.
  for v_item in select value from jsonb_array_elements(p_items)
  loop
    v_qty := (v_item->>'qty')::numeric;
    select * into v_batch from public.batches
    where id = (v_item->>'batch_id')::uuid and pharmacy_id = p_pharmacy_id;
    if v_batch.qty < v_qty then
      v_result := jsonb_build_object(
        'status','conflict','reason','insufficient_stock',
        'batch_id',v_item->>'batch_id','available',v_batch.qty,'requested',v_qty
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
    v_total,p_sale->>'receipt_number',v_profit,p_device_id,'confirmed'
  );

  for v_item in select value from jsonb_array_elements(p_items)
  loop
    v_item_id := (v_item->>'id')::uuid;
    v_qty := (v_item->>'qty')::numeric;
    update public.batches set qty = qty - v_qty, updated_at = now(), version = version + 1
    where id = (v_item->>'batch_id')::uuid
      and pharmacy_id = p_pharmacy_id
      and qty >= v_qty;
    if not found then
      raise exception 'insufficient_stock_after_lock' using errcode = '40001';
    end if;
    insert into public.sale_items(
      id,pharmacy_id,sale_id,product_id,batch_id,qty,unit_price,unit_cost
    ) values (
      v_item_id,p_pharmacy_id,v_sale_id,(v_item->>'product_id')::uuid,
      (v_item->>'batch_id')::uuid,v_qty,
      (v_item->>'unit_price')::numeric,(v_item->>'unit_cost')::numeric
    );
    insert into public.stock_movements(
      id,pharmacy_id,product_id,batch_id,kind,qty,created_at,device_id,operation_id
    ) values (
      gen_random_uuid(),p_pharmacy_id,(v_item->>'product_id')::uuid,
      (v_item->>'batch_id')::uuid,'sale_out',v_qty,
      (p_sale->>'created_at')::timestamptz,p_device_id,p_operation_id
    );
  end loop;

  v_result := jsonb_build_object('status','accepted','sale_id',v_sale_id,
    'total',v_total,'profit',v_profit);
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
set search_path = public, pg_temp, auth
as $$
declare
  v_existing public.sync_operations%rowtype;
  v_item jsonb;
  v_purchase_id uuid;
  v_batch_id uuid;
  v_item_id uuid;
  v_qty numeric(14,3);
  v_total numeric(14,2) := 0;
  v_result jsonb;
  v_supplier_id uuid;
begin
  if auth.uid() is null or p_operation_id is null or p_pharmacy_id is null then
    raise exception 'not_authorized' using errcode = '42501';
  end if;
  if not public.is_pharmacy_member(p_pharmacy_id) then
    raise exception 'not_authorized' using errcode = '42501';
  end if;
  if jsonb_typeof(p_purchase) <> 'object'
     or jsonb_typeof(p_items) <> 'array'
     or jsonb_array_length(p_items) = 0 then
    raise exception 'invalid_purchase_payload' using errcode = '22023';
  end if;
  if nullif(trim(p_purchase->>'id'),'') is null
     or nullif(trim(p_purchase->>'created_at'),'') is null
     or nullif(trim(p_purchase->>'total'),'') is null then
    raise exception 'purchase_header_fields_required' using errcode = '22023';
  end if;
  if (p_purchase->>'total')::numeric < 0 then
    raise exception 'invalid_purchase_total' using errcode = '22023';
  end if;
  if p_device_id is not null and not exists (
    select 1 from public.devices d
    where d.id = p_device_id and d.pharmacy_id = p_pharmacy_id
      and d.user_id = auth.uid()
  ) then
    raise exception 'invalid_device' using errcode = '42501';
  end if;

  perform pg_advisory_xact_lock(hashtextextended(p_operation_id::text, 0));
  select * into v_existing from public.sync_operations
  where operation_id = p_operation_id;
  if found then
    if v_existing.pharmacy_id <> p_pharmacy_id
       or v_existing.entity_type <> 'purchase'
       or v_existing.entity_id <> (p_purchase->>'id')::uuid then
      raise exception 'operation_id_reused' using errcode = '23505';
    end if;
    return coalesce(v_existing.response, jsonb_build_object('status',v_existing.status));
  end if;

  v_purchase_id := (p_purchase->>'id')::uuid;
  v_supplier_id := nullif(p_purchase->>'supplier_id','')::uuid;
  if v_supplier_id is not null and not exists (
    select 1 from public.suppliers s
    where s.id = v_supplier_id and s.pharmacy_id = p_pharmacy_id
  ) then
    raise exception 'invalid_purchase_supplier' using errcode = '23503';
  end if;
  if exists (
    select 1 from jsonb_array_elements(p_items) as item(value)
    where nullif(value->>'id','') is null
       or nullif(value->>'product_id','') is null
       or nullif(value->>'qty','') is null
       or nullif(value->>'cost','') is null
       or (value->>'qty')::numeric <= 0
       or (value->>'cost')::numeric < 0
       or nullif(value->>'selling_price','') is null
       or (value->>'selling_price')::numeric < 0
  ) then
    raise exception 'invalid_purchase_item' using errcode = '22023';
  end if;
  if exists (
    select value->>'id'
    from jsonb_array_elements(p_items) as item(value)
    group by value->>'id' having count(*) > 1
  ) then
    raise exception 'duplicate_purchase_item_id' using errcode = '22023';
  end if;
  if exists (
    select value->>'batch_id'
    from jsonb_array_elements(p_items) as item(value)
    where nullif(value->>'batch_id','') is not null
    group by value->>'batch_id' having count(*) > 1
  ) then
    raise exception 'duplicate_purchase_batch_id' using errcode = '22023';
  end if;

  select round(sum((value->>'qty')::numeric * (value->>'cost')::numeric),2)
    into v_total
  from jsonb_array_elements(p_items) as item(value);
  if abs(v_total - (p_purchase->>'total')::numeric) > 0.01 then
    raise exception 'purchase_total_mismatch' using errcode = '22023';
  end if;

  -- Validate all product and optional supplier references before inserting anything.
  if exists (
    select 1
    from jsonb_array_elements(p_items) as item(value)
    left join public.products p
      on p.id = (item.value->>'product_id')::uuid
     and p.pharmacy_id = p_pharmacy_id and p.deleted_at is null
    where p.id is null
  ) then
    raise exception 'invalid_product' using errcode = '23503';
  end if;
  if exists (
    select 1
    from jsonb_array_elements(p_items) as item(value)
    where nullif(item.value->>'supplier_id','') is not null
      and not exists (
        select 1 from public.suppliers s
        where s.id = (item.value->>'supplier_id')::uuid
          and s.pharmacy_id = p_pharmacy_id
      )
  ) then
    raise exception 'invalid_item_supplier' using errcode = '23503';
  end if;

  insert into public.purchase_headers(
    id,pharmacy_id,supplier_id,supplier_name_snapshot,created_at,total
  ) values (
    v_purchase_id,p_pharmacy_id,v_supplier_id,
    p_purchase->>'supplier_name',(p_purchase->>'created_at')::timestamptz,v_total
  );

  for v_item in select value from jsonb_array_elements(p_items)
  loop
    v_qty := (v_item->>'qty')::numeric;
    v_batch_id := coalesce(nullif(v_item->>'batch_id','')::uuid,gen_random_uuid());
    v_item_id := (v_item->>'id')::uuid;
    insert into public.batches(
      id,pharmacy_id,product_id,buying_cost,selling_price,qty,expiry_date,
      supplier_id,supplier_name_snapshot,source_key
    ) values (
      v_batch_id,p_pharmacy_id,(v_item->>'product_id')::uuid,
      (v_item->>'cost')::numeric,(v_item->>'selling_price')::numeric,v_qty,
      nullif(v_item->>'expiry_date','')::date,
      coalesce(nullif(v_item->>'supplier_id','')::uuid,v_supplier_id),
      coalesce(nullif(v_item->>'supplier_name',''),nullif(p_purchase->>'supplier_name','')),
      nullif(v_item->>'source_key','')
    );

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

  v_result := jsonb_build_object('status','accepted','purchase_id',v_purchase_id,
    'total',v_total);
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

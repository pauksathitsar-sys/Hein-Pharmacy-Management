-- Allow a previously rejected stock snapshot to be safely re-evaluated
-- after the client reconstructs the sale-time remaining quantity.
-- Conflict responses are persisted for idempotency; this migration permits
-- only stock_snapshot_mismatch conflicts to retry under the same operation ID.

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
  v_movement_id uuid;
  v_qty numeric(14,3);
  v_remaining_qty numeric(14,3);
  v_total numeric(14,2) := 0;
  v_profit numeric(14,2) := 0;
  v_result jsonb;
  v_missing_batch uuid;
  v_retry_conflict boolean := false;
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

  perform pg_advisory_xact_lock(hashtextextended(p_operation_id::text, 0));
  select * into v_existing from public.sync_operations
  where operation_id = p_operation_id;
  if found then
    if v_existing.pharmacy_id <> p_pharmacy_id
       or v_existing.entity_type <> 'sale'
       or v_existing.entity_id <> (p_sale->>'id')::uuid then
      raise exception 'operation_id_reused' using errcode = '23505';
    end if;
    if v_existing.status = 'conflict'
       and v_existing.response->>'reason' = 'stock_snapshot_mismatch' then
      -- Re-evaluate a stock conflict with the corrected historical snapshot.
      -- The conflict path does not write sale ledger rows.
      v_retry_conflict := true;
    else
      return coalesce(v_existing.response, jsonb_build_object('status',v_existing.status));
    end if;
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
       or nullif(value->>'movement_id','') is null
       or nullif(value->>'product_id','') is null
       or nullif(value->>'batch_id','') is null
       or nullif(value->>'qty','') is null
       or nullif(value->>'remaining_qty','') is null
       or nullif(value->>'unit_price','') is null
       or nullif(value->>'unit_cost','') is null
       or (value->>'qty')::numeric <= 0
       or (value->>'remaining_qty')::numeric < 0
       or (value->>'unit_price')::numeric < 0
       or (value->>'unit_cost')::numeric < 0
  ) then
    raise exception 'invalid_sale_item' using errcode = '22023';
  end if;
  if exists (
    select value->>'id'
    from jsonb_array_elements(p_items) as item(value)
    group by value->>'id' having count(*) > 1
  ) or exists (
    select value->>'movement_id'
    from jsonb_array_elements(p_items) as item(value)
    group by value->>'movement_id' having count(*) > 1
  ) then
    raise exception 'duplicate_sale_item_or_movement_id' using errcode = '22023';
  end if;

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

  select round(sum((value->>'qty')::numeric * (value->>'unit_price')::numeric),2),
         round(sum((value->>'qty')::numeric *
           ((value->>'unit_price')::numeric - (value->>'unit_cost')::numeric)),2)
    into v_total, v_profit
  from jsonb_array_elements(p_items) as item(value);
  if abs(v_total - (p_sale->>'total')::numeric) > 0.01 then
    raise exception 'sale_total_mismatch' using errcode = '22023';
  end if;

  -- Preflight every batch before writing anything. The local final quantity
  -- may already have reached Cloud via catalogue import; otherwise Cloud must
  -- still equal the exact pre-sale quantity. Any other value is a conflict.
  for v_item in select value from jsonb_array_elements(p_items)
  loop
    v_qty := (v_item->>'qty')::numeric;
    v_remaining_qty := (v_item->>'remaining_qty')::numeric;
    select * into v_batch from public.batches
    where id = (v_item->>'batch_id')::uuid and pharmacy_id = p_pharmacy_id;
    if abs(v_batch.qty - v_remaining_qty) > 0.0005
       and abs(v_batch.qty - (v_remaining_qty + v_qty)) > 0.0005 then
      v_result := jsonb_build_object(
        'status','conflict','reason','stock_snapshot_mismatch',
        'batch_id',v_item->>'batch_id','cloud_qty',v_batch.qty,
        'local_remaining_qty',v_remaining_qty,'sale_qty',v_qty
      );
      if v_retry_conflict then
        update public.sync_operations
        set status = 'conflict', response = v_result
        where operation_id = p_operation_id;
      else
        insert into public.sync_operations(
          operation_id,pharmacy_id,device_id,entity_type,entity_id,operation,status,response
        ) values (
          p_operation_id,p_pharmacy_id,p_device_id,'sale',v_sale_id,'sale','conflict',v_result
        );
      end if;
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
    v_movement_id := (v_item->>'movement_id')::uuid;
    v_qty := (v_item->>'qty')::numeric;
    v_remaining_qty := (v_item->>'remaining_qty')::numeric;

    select * into v_batch from public.batches
    where id = (v_item->>'batch_id')::uuid and pharmacy_id = p_pharmacy_id;
    if abs(v_batch.qty - v_remaining_qty) > 0.0005 then
      update public.batches
      set qty = v_remaining_qty, updated_at = now(), version = version + 1
      where id = (v_item->>'batch_id')::uuid
        and pharmacy_id = p_pharmacy_id
        and abs(qty - (v_remaining_qty + v_qty)) <= 0.0005;
      if not found then
        raise exception 'sale_stock_changed_during_commit' using errcode = '40001';
      end if;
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
      v_movement_id,p_pharmacy_id,(v_item->>'product_id')::uuid,
      (v_item->>'batch_id')::uuid,'sale_out',v_qty,
      coalesce(nullif(v_item->>'movement_created_at','')::timestamptz,
        (p_sale->>'created_at')::timestamptz),p_device_id,p_operation_id
    );
  end loop;

  v_result := jsonb_build_object('status','accepted','sale_id',v_sale_id,
    'total',v_total,'profit',v_profit);
  if v_retry_conflict then
    update public.sync_operations
    set status = 'accepted', response = v_result
    where operation_id = p_operation_id;
  else
    insert into public.sync_operations(
      operation_id,pharmacy_id,device_id,entity_type,entity_id,operation,status,response
    ) values (
      p_operation_id,p_pharmacy_id,p_device_id,'sale',v_sale_id,'sale','accepted',v_result
    );
  end if;
  return v_result;
end;
$$;

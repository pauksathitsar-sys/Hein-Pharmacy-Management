-- Return immediately when the same stock-adjustment operation is already in flight.
-- The caller treats "busy" as retryable and keeps its local outbox row pending.
-- This migration changes no existing pharmacy, stock, sale, purchase, or supplier data.

create or replace function public.record_pharmacy_stock_adjustment(
  p_operation_id uuid,
  p_pharmacy_id uuid,
  p_device_id uuid,
  p_adjustment jsonb,
  p_batches jsonb,
  p_movements jsonb
) returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp, auth
as $$
declare
  v_existing public.sync_operations%rowtype;
  v_product_id uuid;
  v_item jsonb;
  v_movement jsonb;
  v_adjustment_id uuid;
  v_expected numeric(14,3);
  v_new numeric(14,3);
  v_result jsonb;
  v_sum numeric(14,3);
  v_movement_difference numeric(14,3) := 0;
begin
  if auth.uid() is null or p_operation_id is null or p_pharmacy_id is null then
    raise exception 'not_authorized' using errcode = '42501';
  end if;
  if not public.is_pharmacy_member(p_pharmacy_id) then
    raise exception 'not_authorized' using errcode = '42501';
  end if;
  if jsonb_typeof(p_adjustment) <> 'object'
     or jsonb_typeof(p_batches) <> 'array'
     or jsonb_typeof(p_movements) <> 'array'
     or jsonb_array_length(p_movements) = 0 then
    raise exception 'invalid_adjustment_payload' using errcode = '22023';
  end if;
  if p_device_id is not null and not exists (
    select 1 from public.devices d
    where d.id = p_device_id and d.pharmacy_id = p_pharmacy_id
      and d.user_id = auth.uid()
  ) then
    raise exception 'invalid_device' using errcode = '42501';
  end if;

  -- Do not queue multiple PostgREST sessions behind one operation lock.
  -- The competing request will keep its local outbox entry pending and retry.
  if not pg_try_advisory_xact_lock(hashtextextended(p_operation_id::text, 0)) then
    return jsonb_build_object(
      'status', 'busy',
      'reason', 'operation_in_progress'
    );
  end if;

  select * into v_existing from public.sync_operations
    where operation_id = p_operation_id;
  if found then
    if v_existing.pharmacy_id <> p_pharmacy_id
       or v_existing.entity_type <> 'stock_adjustment'
       or v_existing.entity_id <> (p_adjustment->>'id')::uuid then
      raise exception 'operation_id_reused' using errcode = '23505';
    end if;
    return coalesce(v_existing.response, jsonb_build_object('status',v_existing.status));
  end if;

  v_adjustment_id := (p_adjustment->>'id')::uuid;
  v_product_id := (p_adjustment->>'product_id')::uuid;
  if v_adjustment_id is null or v_product_id is null
     or nullif(trim(p_adjustment->>'reason'),'') is null
     or nullif(p_adjustment->>'system_qty','') is null
     or nullif(p_adjustment->>'counted_qty','') is null
     or (p_adjustment->>'counted_qty')::numeric < 0
     or abs(((p_adjustment->>'counted_qty')::numeric - (p_adjustment->>'system_qty')::numeric)
            - (p_adjustment->>'difference')::numeric) > 0.001 then
    raise exception 'invalid_adjustment_fields' using errcode = '22023';
  end if;
  perform 1 from public.products
    where id = v_product_id and pharmacy_id = p_pharmacy_id
      and deleted_at is null for update;
  if not found then raise exception 'invalid_product' using errcode = '23503'; end if;

  select coalesce(sum(qty),0) into v_sum from public.batches
    where pharmacy_id = p_pharmacy_id and product_id = v_product_id;
  if abs(v_sum - (p_adjustment->>'system_qty')::numeric) > 0.001 then
    raise exception 'stock_adjustment_stale_system_qty' using errcode = '40001';
  end if;

  for v_item in select value from jsonb_array_elements(p_batches)
  loop
    v_new := (v_item->>'new_qty')::numeric;
    if v_new < 0 then raise exception 'negative_batch_quantity' using errcode = '22023'; end if;
    if nullif(v_item->>'expected_qty','') is null then
      insert into public.batches(
        id,pharmacy_id,product_id,buying_cost,selling_price,qty,expiry_date,
        supplier_id,supplier_name_snapshot,source_key
      ) values (
        (v_item->>'id')::uuid,p_pharmacy_id,v_product_id,
        coalesce(nullif(v_item->>'buying_cost','')::numeric,0),
        coalesce(nullif(v_item->>'selling_price','')::numeric,0),
        v_new,nullif(v_item->>'expiry_date','')::date,
        nullif(v_item->>'supplier_id','')::uuid,
        nullif(v_item->>'supplier_name',''),
        nullif(v_item->>'source_key','')
      );
    else
      v_expected := (v_item->>'expected_qty')::numeric;
      update public.batches set qty = v_new, updated_at = now(), version = version + 1
      where id = (v_item->>'id')::uuid and pharmacy_id = p_pharmacy_id
        and product_id = v_product_id and qty = v_expected;
      if not found then raise exception 'stock_adjustment_batch_stale' using errcode = '40001'; end if;
    end if;
  end loop;

  for v_movement in select value from jsonb_array_elements(p_movements)
  loop
    if nullif(v_movement->>'id','') is null
       or nullif(v_movement->>'batch_id','') is null
       or v_movement->>'kind' not in ('stock_adjustment_in','stock_adjustment_out')
       or (v_movement->>'qty')::numeric <= 0 then
      raise exception 'invalid_adjustment_movement' using errcode = '22023';
    end if;
    if not exists (select 1 from public.batches b
      where b.id = (v_movement->>'batch_id')::uuid
        and b.pharmacy_id = p_pharmacy_id and b.product_id = v_product_id) then
      raise exception 'invalid_adjustment_movement_batch' using errcode = '23503';
    end if;
    v_movement_difference := v_movement_difference +
      case when v_movement->>'kind' = 'stock_adjustment_in'
        then (v_movement->>'qty')::numeric
        else -((v_movement->>'qty')::numeric) end;
    insert into public.stock_movements(
      id,pharmacy_id,product_id,batch_id,kind,qty,created_at,device_id,operation_id
    ) values (
      (v_movement->>'id')::uuid,p_pharmacy_id,v_product_id,
      (v_movement->>'batch_id')::uuid,v_movement->>'kind',
      (v_movement->>'qty')::numeric,
      (v_movement->>'created_at')::timestamptz,p_device_id,p_operation_id
    );
  end loop;

  if abs(v_movement_difference - (p_adjustment->>'difference')::numeric) > 0.001 then
    raise exception 'adjustment_movement_total_mismatch' using errcode = '22023';
  end if;

  insert into public.stock_adjustments(
    id,pharmacy_id,product_id,system_qty,counted_qty,difference,reason,
    created_at,device_id,operation_id
  ) values (
    v_adjustment_id,p_pharmacy_id,v_product_id,
    (p_adjustment->>'system_qty')::numeric,
    (p_adjustment->>'counted_qty')::numeric,
    (p_adjustment->>'difference')::numeric,
    trim(p_adjustment->>'reason'),
    (p_adjustment->>'created_at')::timestamptz,p_device_id,p_operation_id
  );

  v_result := jsonb_build_object('status','accepted',
    'adjustment_id',v_adjustment_id,
    'system_qty',(p_adjustment->>'system_qty')::numeric,
    'counted_qty',(p_adjustment->>'counted_qty')::numeric);
  insert into public.sync_operations(
    operation_id,pharmacy_id,device_id,entity_type,entity_id,operation,status,response
  ) values (p_operation_id,p_pharmacy_id,p_device_id,
    'stock_adjustment',v_adjustment_id,'upsert','accepted',v_result);
  return v_result;
end;
$$;

revoke all on function public.record_pharmacy_stock_adjustment(uuid,uuid,uuid,jsonb,jsonb,jsonb) from public, anon;
grant execute on function public.record_pharmacy_stock_adjustment(uuid,uuid,uuid,jsonb,jsonb,jsonb) to authenticated;

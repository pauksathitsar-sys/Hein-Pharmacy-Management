-- Safe, owner-only cleanup of transaction/test data.
-- Products, barcodes, suppliers, pharmacy membership, devices and audit ledger remain.
create table if not exists public.pharmacy_cleanup_runs (
  operation_id uuid primary key,
  pharmacy_id uuid not null references public.pharmacies(id) on delete cascade,
  created_by uuid not null references auth.users(id),
  deleted_counts jsonb not null,
  created_at timestamptz not null default now()
);
alter table public.pharmacy_cleanup_runs enable row level security;
create policy "owners read cleanup runs" on public.pharmacy_cleanup_runs
for select to authenticated using (public.is_pharmacy_owner(pharmacy_id));
create policy "owners create cleanup runs" on public.pharmacy_cleanup_runs
for insert to authenticated with check (
  public.is_pharmacy_owner(pharmacy_id) and created_by = auth.uid()
);
grant select, insert on public.pharmacy_cleanup_runs to authenticated;

-- The adjustment ledger is normally append-only. Permit deletion only as part
-- of this explicit owner-only cleanup workflow.
create policy "owners delete stock adjustments" on public.stock_adjustments
for delete to authenticated using (public.is_pharmacy_owner(pharmacy_id));

create or replace function public.clear_pharmacy_test_transactions(
  p_pharmacy_id uuid,
  p_operation_id uuid,
  p_confirmation text
) returns jsonb
language plpgsql
set search_path = public, auth
as $$
declare
  v_existing public.pharmacy_cleanup_runs%rowtype;
  v_count integer;
  v_counts jsonb := '{}'::jsonb;
begin
  if auth.uid() is null or p_pharmacy_id is null or p_operation_id is null
     or p_confirmation <> 'CLEAR_TEST_TRANSACTIONS' then
    raise exception 'invalid_cleanup_confirmation' using errcode = '22023';
  end if;
  if not public.is_pharmacy_owner(p_pharmacy_id) then
    raise exception 'owner_required' using errcode = '42501';
  end if;

  perform pg_advisory_xact_lock(hashtextextended(p_pharmacy_id::text, 0));
  select * into v_existing from public.pharmacy_cleanup_runs
   where operation_id = p_operation_id and pharmacy_id = p_pharmacy_id;
  if found then return jsonb_build_object(
    'status','already_completed','operation_id',p_operation_id,
    'deleted_counts',v_existing.deleted_counts
  ); end if;

  if exists (select 1 from public.monthly_closings
      where pharmacy_id = p_pharmacy_id) then
    raise exception 'monthly_closings_exist_cleanup_blocked' using errcode = '55000';
  end if;

  delete from public.sale_items where pharmacy_id = p_pharmacy_id;
  get diagnostics v_count = row_count;
  v_counts := v_counts || jsonb_build_object('sale_items',v_count);

  delete from public.sales where pharmacy_id = p_pharmacy_id;
  get diagnostics v_count = row_count;
  v_counts := v_counts || jsonb_build_object('sales',v_count);

  delete from public.purchase_items where pharmacy_id = p_pharmacy_id;
  get diagnostics v_count = row_count;
  v_counts := v_counts || jsonb_build_object('purchase_items',v_count);

  delete from public.purchase_headers where pharmacy_id = p_pharmacy_id;
  get diagnostics v_count = row_count;
  v_counts := v_counts || jsonb_build_object('purchase_headers',v_count);

  delete from public.stock_adjustments where pharmacy_id = p_pharmacy_id;
  get diagnostics v_count = row_count;
  v_counts := v_counts || jsonb_build_object('stock_adjustments',v_count);

  delete from public.stock_movements where pharmacy_id = p_pharmacy_id;
  get diagnostics v_count = row_count;
  v_counts := v_counts || jsonb_build_object('stock_movements',v_count);

  delete from public.expenses where pharmacy_id = p_pharmacy_id;
  get diagnostics v_count = row_count;
  v_counts := v_counts || jsonb_build_object('expenses',v_count);

  delete from public.batches where pharmacy_id = p_pharmacy_id;
  get diagnostics v_count = row_count;
  v_counts := v_counts || jsonb_build_object('batches',v_count);

  insert into public.pharmacy_cleanup_runs(operation_id,pharmacy_id,created_by,deleted_counts)
  values(p_operation_id,p_pharmacy_id,auth.uid(),v_counts);

  return jsonb_build_object('status','completed','operation_id',p_operation_id,
    'deleted_counts',v_counts);
end;
$$;

revoke all on function public.clear_pharmacy_test_transactions(uuid,uuid,text) from public, anon;
grant execute on function public.clear_pharmacy_test_transactions(uuid,uuid,text) to authenticated;

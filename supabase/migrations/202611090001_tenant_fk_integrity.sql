-- Hein Pharmacy: enforce tenant-consistent relationships.
-- Safe additive migration: no rows are deleted or rewritten.
-- Apply after 202611040001_initial_pharmacy_schema.sql and later parity migrations.

-- Unique composite keys let PostgreSQL prove that every referenced row belongs
-- to the same pharmacy as its child record.
create unique index if not exists pharmacies_id_tenant_uidx on public.pharmacies(id);
create unique index if not exists devices_id_tenant_uidx on public.devices(id, pharmacy_id);
create unique index if not exists suppliers_id_tenant_uidx on public.suppliers(id, pharmacy_id);
create unique index if not exists products_id_tenant_uidx on public.products(id, pharmacy_id);
create unique index if not exists batches_id_tenant_uidx on public.batches(id, pharmacy_id);
create unique index if not exists purchase_headers_id_tenant_uidx on public.purchase_headers(id, pharmacy_id);
create unique index if not exists sales_id_tenant_uidx on public.sales(id, pharmacy_id);

-- Add constraints only once. NOT VALID avoids a table scan during creation;
-- VALIDATE below checks existing rows without blocking ordinary reads/writes.
do $$
declare
  item record;
begin
  for item in
    select * from (values
      ('batches','batches_product_same_pharmacy_fk','product_id','products'),
      ('batches','batches_supplier_same_pharmacy_fk','supplier_id','suppliers'),
      ('purchase_headers','purchase_headers_supplier_same_pharmacy_fk','supplier_id','suppliers'),
      ('purchase_items','purchase_items_purchase_same_pharmacy_fk','purchase_id','purchase_headers'),
      ('purchase_items','purchase_items_product_same_pharmacy_fk','product_id','products'),
      ('purchase_items','purchase_items_batch_same_pharmacy_fk','batch_id','batches'),
      ('sales','sales_device_same_pharmacy_fk','device_id','devices'),
      ('sale_items','sale_items_sale_same_pharmacy_fk','sale_id','sales'),
      ('sale_items','sale_items_product_same_pharmacy_fk','product_id','products'),
      ('sale_items','sale_items_batch_same_pharmacy_fk','batch_id','batches'),
      ('stock_movements','stock_movements_product_same_pharmacy_fk','product_id','products'),
      ('stock_movements','stock_movements_batch_same_pharmacy_fk','batch_id','batches'),
      ('stock_adjustments','stock_adjustments_product_same_pharmacy_fk','product_id','products'),
      ('stock_adjustments','stock_adjustments_device_same_pharmacy_fk','device_id','devices'),
      ('product_barcodes','product_barcodes_product_same_pharmacy_fk','product_id','products')
    ) as v(child_table,constraint_name,child_column,parent_table)
  loop
    if to_regclass('public.' || item.child_table) is null
       or to_regclass('public.' || item.parent_table) is null then
      raise exception 'Required table missing for tenant constraint: % -> %',
        item.child_table, item.parent_table;
    end if;
    if not exists (
      select 1 from pg_constraint
      where conrelid = to_regclass('public.' || item.child_table)
        and conname = item.constraint_name
    ) then
      execute format(
        'alter table public.%I add constraint %I foreign key (%I, pharmacy_id) references public.%I (id, pharmacy_id) not valid',
        item.child_table, item.constraint_name, item.child_column, item.parent_table
      );
    end if;
    execute format(
      'alter table public.%I validate constraint %I',
      item.child_table, item.constraint_name
    );
  end loop;
end $$;

-- A pharmacy's device id is globally unique; the composite FK additionally
-- prevents a sale or movement from referencing another pharmacy's device.

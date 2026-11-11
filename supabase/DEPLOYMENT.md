# Supabase deployment guide — Hein Pharmacy

## Important safety rule

The Android app is local-first. Applying SQL migrations does not upload or delete
the medicine, supplier, stock, sale, or purchase records stored on the phone.
However, transaction RPCs can write cloud transaction rows when the app calls them.

The configured Supabase project is `hein-pharmacy`
(`qlwjhblferrjeoltkawa`). Do not apply migrations to that live project until the
same migration sequence has passed on a separate staging project and a read-only
schema/data check confirms the target state.

Never paste a service-role key, database password, or other secret into the app
or a GitHub issue.

## Migration history and ordering

For a brand-new staging project, apply the repository migrations in this exact
numeric order, one file at a time, waiting for success after each:

1. `202611040001_initial_pharmacy_schema.sql`
2. `202611050001_atomic_stock_operations.sql`
3. `202611060001_local_schema_parity.sql`
4. `202611070001_sync_write_policies.sql`
5. `202611080001_owner_onboarding.sql`
6. `202611090001_tenant_fk_integrity.sql`
7. `202611100001_catalogue_sync_rpc.sql`
8. `202611110001_harden_atomic_transaction_rpcs.sql`
9. `202611120001_atomic_stock_adjustment_rpc.sql`
10. `202611120002_allow_multi_movement_operations.sql`
11. `202611120003_stock_safe_transaction_rpcs.sql`

The Sale/Purchase migration intentionally uses version `202611120003`. Do not
rename it back to `202611120001`: that version is already used by the Stock
Adjustment migration. The multi-movement constraint change is applied by step 10
before the Sale/Purchase functions in step 11.

For an existing project, **do not blindly rerun the full list**. First inspect
which migrations and objects are already present. Apply only the missing,
reviewed migration(s) in order. If the project's migration history is not tracked
because earlier SQL was run manually in the Dashboard, verify the actual schema
and function definitions before deciding what is missing.

If any SQL query reports an error, stop and keep the complete error text. Do not
continue with later migrations.

## Read-only schema checks

Before applying a migration to an existing project, inspect the relevant objects:

```sql
select
  to_regclass('public.pharmacies') as pharmacies,
  to_regclass('public.pharmacy_members') as pharmacy_members,
  to_regclass('public.devices') as devices,
  to_regclass('public.products') as products,
  to_regclass('public.batches') as batches,
  to_regclass('public.suppliers') as suppliers,
  to_regclass('public.sales') as sales,
  to_regclass('public.sale_items') as sale_items,
  to_regclass('public.purchase_headers') as purchase_headers,
  to_regclass('public.purchase_items') as purchase_items,
  to_regclass('public.stock_movements') as stock_movements,
  to_regclass('public.sync_operations') as sync_operations;
```

All expected table names should be non-null. Also inspect the existing unique
constraint before applying the multi-movement migration:

```sql
select conname, pg_get_constraintdef(oid) as definition
from pg_constraint
where conrelid = 'public.stock_movements'::regclass
  and contype = 'u';
```

Step 10 drops only the obsolete unique constraint on
`(pharmacy_id, operation_id)`. This is required because one transaction can
legitimately create multiple stock movement rows; transaction idempotency is
instead protected by `sync_operations.operation_id`.

## Verify the Sale/Purchase RPCs

After step 11 succeeds, run this read-only check:

```sql
select
  p.proname as function_name,
  pg_get_function_identity_arguments(p.oid) as arguments
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'public'
  and p.proname in ('record_pharmacy_sale', 'record_pharmacy_purchase')
order by p.proname;
```

Both functions should appear with these signatures:

- `record_pharmacy_sale(uuid, uuid, uuid, jsonb, jsonb)`
- `record_pharmacy_purchase(uuid, uuid, uuid, jsonb, jsonb)`

Then reload PostgREST's schema cache:

```sql
notify pgrst, 'reload schema';
```

## Staging validation before production

1. Build and install the matching Android APK.
2. Confirm the two RPC signatures above and the user's pharmacy/device membership.
3. Use a separate staging pharmacy with test data; do not use real stock records.
4. Test a multi-line Sale and verify the sale header, every line item, movement UUID,
   and final batch quantity.
5. Test a Purchase and verify the purchase header, every line item, movement UUID,
   supplier reference, batch identity, and final quantity.
6. Replay each exact operation UUID and confirm it creates no duplicate rows and
   does not change stock a second time.
7. Test a deliberate quantity mismatch and confirm the RPC returns a conflict
   without partially writing the transaction.
8. Run read-only diagnostics and confirm there are no orphan references or
   unexplained quantity differences.

Only after staging passes should production deployment be planned. Install the
matching APK and verify RPC availability before considering the existing failed
or pending phone outbox rows. Do not manually delete, reset, or retry those rows
until a fresh read-only diagnostic confirms their stable transaction and movement
UUIDs and the production schema is verified.

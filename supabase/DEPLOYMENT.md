# Supabase deployment guide — Hein Pharmacy

## Current state

The Android app can reach the configured Supabase project, but Cloud Setup requires
`public.pharmacy_members`. The repository contains the migration that creates it;
the migration files have not yet been applied to the Supabase database.

Applying these migrations creates the cloud schema and access controls only. It does
not upload or alter the medicine, supplier, stock, sales, or purchase data stored
locally on any device.

## Before applying

- Confirm the Supabase dashboard is open for project `hein-pharmacy`
  (`qlwjhblferrjeoltkawa`).
- Use the SQL Editor with an account that has database-owner privileges.
- Do not paste any service-role key, database password, or other secret into the app.
- If this project already contains pharmacy data or custom tables, stop and review
  the existing schema before applying these migrations.

## Apply in this exact order

Open each file in this repository, copy its complete contents into a new SQL Editor
query, and run it. Wait for success before proceeding to the next file.

1. `202611040001_initial_pharmacy_schema.sql`
2. `202611060001_local_schema_parity.sql`
3. `202611070001_sync_write_policies.sql`
4. `202611080001_owner_onboarding.sql`
5. `202611090001_tenant_fk_integrity.sql`

The transaction RPC migration below is a separate final step. Apply it only after
the app update containing the matching transaction payload has been built and
installed on the test device.

6. `202611120001_stock_safe_transaction_rpcs.sql`

This final migration installs the atomic Sale/Purchase RPCs, removes the old
one-movement-per-transaction uniqueness rule, and uses the stable local stock
movement UUIDs. It does not upload or rewrite existing transaction records.

Do not skip or reorder files. If any query reports an error, stop there and keep
the full error text; do not continue with later migrations.

## Verify the required schema

After the first five schema migrations succeed, run:

```sql
select
  to_regclass('public.pharmacies') as pharmacies,
  to_regclass('public.pharmacy_members') as pharmacy_members,
  to_regclass('public.devices') as devices,
  to_regclass('public.products') as products,
  to_regclass('public.batches') as batches,
  to_regclass('public.sync_operations') as sync_operations;
```

The first six results should be non-null table names. Then refresh PostgREST's schema
cache:

```sql
notify pgrst, 'reload schema';
```

## Verify transaction RPCs

After migration 6 succeeds, run this read-only check:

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

Both functions should appear with the arguments
`p_operation_id uuid, p_pharmacy_id uuid, p_device_id uuid, p_sale jsonb, p_items jsonb`
and
`p_operation_id uuid, p_pharmacy_id uuid, p_device_id uuid, p_purchase jsonb, p_items jsonb`.
Then refresh PostgREST's schema cache:

```sql
notify pgrst, 'reload schema';
```

## After migration

Install the matching updated app build before retrying the failed Sale/Purchase
outbox rows. First test with a backup and a controlled test transaction. Do not
manually delete, reset, or replay the existing failed/pending rows until the
diagnostic confirms the new RPC signatures and the local movement UUIDs are present.

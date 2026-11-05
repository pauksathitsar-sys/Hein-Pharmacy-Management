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

Do not skip or reorder files. If any query reports an error, stop there and keep
the full error text; do not continue with later migrations.

## Verify the required schema

After all five migrations succeed, run:

```sql
select
  to_regclass('public.pharmacies') as pharmacies,
  to_regclass('public.pharmacy_members') as pharmacy_members,
  to_regclass('public.devices') as devices,
  to_regclass('public.products') as products,
  to_regclass('public.batches') as batches,
  to_regclass('public.sync_outbox') as remote_sync_operations;
```

The first six results should be non-null table names. Then refresh PostgREST's schema
cache:

```sql
notify pgrst, 'reload schema';
```

## After migration

Return to Hein Pharmacy's Cloud Setup screen and retry the account check. This only
checks membership. It does not transfer local SQLite records. Data synchronization
must be implemented and separately tested before any local business data is sent
to the cloud.

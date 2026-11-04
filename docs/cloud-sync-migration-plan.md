# Hein Pharmacy Cloud Sync Migration Plan

## Scope

Add cloud synchronization without replacing the working Android SQLite application or changing existing sales, purchase, stock, supplier, expiry, or reporting calculations.

Implementation work is isolated on the `cloud-sync` branch. The `android` branch remains the working baseline until the migration is validated.

## Current repository findings

- Flutter app currently depends on `sqflite`, `path_provider`, `excel`, and `file_picker`.
- Current local database is SQLite schema version 5.
- Existing tables: `products`, `batches`, `purchase_headers`, `purchase_items`, `sales`, `sale_items`, `stock_movements`, `suppliers`, `expenses`, and local `users`.
- Current product/batch/operation primary keys are local integer IDs. They are not safe as cross-device identifiers.
- Android is the only configured platform in the current workflow. There are no `web/` or `windows/` platform folders in the `android` branch tree.
- No Supabase SDK or cloud sync implementation exists yet.
- Sales deduct stock inside a local SQLite transaction using expiry-first batch allocation. This behavior must be preserved.

## Non-negotiable safety rules

1. Never replace or clear the existing SQLite database during cloud setup.
2. Make a verified local backup before any schema migration or first cloud upload.
3. Do not upload live production data until a staging schema and import validation are complete.
4. Do not put a Supabase service-role key in Flutter code, Git, APKs, or browser bundles.
5. Do not treat Realtime notifications as the source of truth; use versioned pull/push synchronization.
6. Make uploads idempotent with stable UUIDs and operation IDs.
7. Preserve historical sales, purchase costs, batch expiry dates, supplier references, and stock movements.
8. Keep the existing Android workflow and working branch unchanged until tests pass.

## Target architecture

- Android: existing SQLite local database.
- Windows: SQLite local database using a Windows-compatible FFI implementation.
- Web: browser-compatible local persistence (IndexedDB-backed implementation); do not assume `sqflite` works on Web.
- Cloud: Supabase PostgreSQL, Auth, Row Level Security, and Realtime as a change-notification channel.
- Sync: local outbox queue, retry/backoff, server acknowledgements, versioned pull, conflict records, and idempotent operation handling.
- Files: optional Google Drive or Supabase Storage backup/export; not the transactional database.

## Data model migration

Add stable UUIDs to every synchronized entity. Keep existing integer IDs locally for compatibility during migration. Required entities include products, batches, suppliers, purchases and purchase items, sales and sale items, expenses, and stock movements.

Sync metadata should include:
- `uuid`
- `created_at` and `updated_at`
- `deleted_at` for tombstones where deletion is allowed
- `version` or server revision
- local `sync_status` and `sync_error`
- `device_id` / origin device
- operation UUID in the outbox

Cloud writes must be authenticated and protected by Row Level Security. Use database transactions or server-side RPC for stock-affecting operations.

## Stock conflict policy

A sale recorded offline is locally pending and must not be silently discarded. On reconnect, the server must validate available stock atomically. If multiple devices sold the same remaining stock while offline, accept only operations that can be fulfilled under the defined policy and mark the others as conflicts requiring staff review. Never blindly merge quantities or permit negative stock.

## Monthly closing

Monthly closing should be a separate phase after core synchronization is stable. It must create an immutable month-end snapshot of sales, purchases, expenses, batch-level stock quantities/values, expiry details, and supplier totals. The Excel workbook must be generated from that frozen snapshot, not from mutable current tables. Reopening a closed period requires owner authorization and an audit reason.

## Delivery phases

1. Inspect and document current schema and existing calculations.
2. Add backup/export and a repeatable local migration with UUIDs and sync metadata.
3. Create Supabase SQL migrations, constraints, indexes, Auth setup, and RLS policies.
4. Implement local outbox, idempotent push, versioned pull, retries, and conflict UI.
5. Add Android sync controls and VPN/network-aware retry behavior without blocking offline sales.
6. Add Web and Windows platform support with their own local persistence adapters.
7. Add monthly closing snapshots and complete multi-sheet Excel export.
8. Validate data counts/totals, duplicate prevention, offline concurrency, and cross-device behavior before merging.

## Validation baseline

The previously recorded import baseline is 671 products, 673 batch rows, 6,247 total units, and 84 suppliers. Re-check the live local database before migration; these figures are validation targets, not permission to overwrite current data.

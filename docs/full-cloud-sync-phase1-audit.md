# Full Cloud Sync Phase 1 — Schema Audit and Safe Implementation Plan

## Status
This is the first implementation checkpoint on `full-cloud-sync-phase1`. No production data is uploaded, no Supabase migration is applied, and no local database rows are changed by this phase.

## Target
The same pharmacy records must be available on Android devices and Laptop/Web, while preserving offline operation and preventing duplicate transactions or negative cloud stock.

## Local SQLite entities observed

| Local table | Purpose | Cloud table / handling |
|---|---|---|
| products | Medicine catalogue and minimum stock | public.products |
| product_barcodes | Manufacturer/internal barcode values | public.product_barcodes |
| batches | Batch price, quantity, expiry, supplier snapshot | public.batches |
| suppliers | Supplier master | public.suppliers |
| purchase_headers | Purchase transaction header | public.purchase_headers |
| purchase_items | Purchase line items | public.purchase_items |
| sales | Sale receipt, total, profit | public.sales |
| sale_items | Sale line items and cost basis | public.sale_items |
| expenses | Expense ledger | public.expenses |
| stock_movements | Stock in/out audit trail | public.stock_movements |
| stock_adjustments | Physical-count adjustment audit | public.stock_adjustments |
| monthly_closings / monthly_closing_stock | Month-end frozen snapshots | Cloud schema has corresponding tables; verify local creation/version |
| users | Local app login records | Do NOT copy password hashes; use Supabase Auth and pharmacy membership |

## Existing sync infrastructure observed
- SQLite adds cloud_uuid, sync_version, sync_status, sync_updated_at, and deleted_at to synchronized tables.
- sync_outbox, sync_state, and sync_conflicts exist locally.
- _queueSyncRow() records a JSON snapshot and stable operation UUID inside the caller's SQLite transaction.
- Product creation, stock receiving, sales, multi-item sales, stock adjustments, supplier changes, and expense creation enqueue some records.
- Supabase has authenticated pharmacy membership/device checks, RLS, catalogue bundle upload, and atomic sale/purchase RPCs.
- Cloud schema already includes monthly closing snapshot tables.

## Gaps before enabling automatic Full Sync
1. No complete outbox dispatcher/acknowledgement loop is demonstrated in the current app service.
2. No complete versioned pull/down-sync path exists for another device.
3. A sale must be sent through record_pharmacy_sale as one atomic operation. It must not be replayed as unrelated sales, sale_items, batches, and stock_movements upserts.
4. A purchase must be sent through record_pharmacy_purchase as one atomic operation. Stable UUIDs must be mapped consistently into the RPC payload.
5. Generic batch quantity upserts can overwrite stock changed by another device. Batch catalogue fields and stock ledger effects must be separated; cloud stock quantity must change only through atomic transaction operations.
6. The cloud schema has no complete authenticated RPC for expenses, stock adjustments, barcode writes, and safe tombstone propagation.
7. Conflict outcomes need durable local state, visible review, and retry rules. A recorded conflict must not be blindly retried with a new operation UUID.
8. Purchase supplier identity is local text in the inspected SQLite path, while the cloud header has supplier_id plus supplier_name_snapshot. Mapping must preserve historical snapshots.
9. Web cannot assume sqflite works in a browser. It needs browser-compatible persistence (for example IndexedDB) behind a shared repository/sync interface.
10. Catalogue Upload remains a separate first-phase tool and must not be represented as Full Sync.

## Required identity and ordering rules
- Keep local integer primary keys for compatibility. Use cloud_uuid as cross-device identity.
- Each stock-changing user action gets exactly one stable operation UUID, persisted locally before transmission.
- A sale/purchase/stock adjustment is one business operation with header, lines, stock effect, and movement ledger committed atomically on the server.
- Replaying the same operation UUID returns the original result and never applies stock twice.
- Parent records must exist before dependent rows: pharmacy/device and supplier/product before batches; header before lines; product/batch before movements.
- Never upload a local batch quantity snapshot after a transaction has already been applied on the server.
- Server versions/revisions determine pull ordering. Realtime is a notification channel, not the source of truth.
- Offline sales remain visible locally as pending. If cloud stock cannot satisfy them after reconnect, store a conflict for staff review; never silently discard the sale or allow negative cloud stock.
- Use tombstones for allowed deletions. Preserve transaction history rather than hard-deleting ledger rows.

## Implementation sequence

### Phase 1A — Complete and test server transaction contracts
- Add/verify atomic RPCs for sale, purchase, and stock adjustment.
- Add authenticated RPCs for expenses and barcode changes.
- Check membership, registered device, tenant ownership of referenced UUIDs, payload validity, and operation replay in every RPC.
- Stock adjustments must lock affected batches and write adjustment + movement rows in one transaction.

### Phase 1B — Android outbox worker
- Build a single-flight worker with retry/backoff and stable operation UUIDs.
- Group business transaction rows into their atomic RPC payloads.
- Mark queue rows synced only after confirmed server acknowledgement.
- Preserve conflict/rejected responses and surface them in the app.
- Keep local writes available while offline.

### Phase 1C — Versioned pull and multi-device merge
- Add a server change cursor/revision and paginated pull RPC.
- Apply pulled rows in one local transaction with UUID-to-local-ID mapping.
- Do not echo downloaded rows back into the outbox.
- Reconcile stock only from server-confirmed ledger results.

### Phase 1D — Web/Laptop support
- Separate business logic from SQLite-specific storage.
- Add a Web persistence adapter and verify Flutter Web build separately.
- Share Supabase RPC and pull protocol across Android and Web.

### Phase 1E — Month-end closing
- Freeze sales, purchases, expenses, batch-level stock, expiry, and supplier totals into an immutable snapshot.
- Require owner authorization and an audit reason to reopen a closed month.
- Generate reports from the frozen snapshot, not mutable live tables.

## Safety and release gates
- Do not apply migrations to the live Supabase project until reviewed and explicitly scheduled.
- Do not run Catalogue Upload as a substitute for Full Sync.
- Back up local SQLite before any migration or import.
- Validate row counts, totals, and stock quantities against a read-only baseline.
- Test duplicate replay, interrupted network, two devices selling the last units, concurrent purchases, pull after reconnect, and backup restore.
- Do not merge to the Android production branch or enable automatic sync until tests and APK/Web builds pass.

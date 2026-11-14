# Stock cleanup and supplier audit

This staging branch adds a safe stock cleanup workflow for testing.

## Included
- Inventory batch list with search by medicine, supplier, barcode, or batch ID.
- Filter for batches with missing supplier names.
- Batch soft-delete is allowed only when no purchase item, sale item, or stock movement references the batch.
- Referenced batches are protected; transaction history is never hard-deleted.
- Batch tombstones are sent through the sync outbox to Supabase.
- Active product stock totals and supplier medicine views exclude soft-deleted batches.

## Test checklist
- Search batches by medicine, supplier, barcode, and ID.
- Filter missing-supplier batches.
- Attempt to remove an unreferenced batch and confirm it disappears from active inventory.
- Attempt to remove a referenced batch and confirm the app blocks it.
- Verify the tombstone reaches Supabase and is reflected on another device after pull.
- Confirm sales and purchase history remains intact.

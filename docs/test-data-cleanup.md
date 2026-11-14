# Test data cleanup

The Test Data Cleanup screen is an owner-only maintenance workflow.

- Preview Local SQLite and Cloud counts before action.
- Refuse cleanup while this device has pending/failed/in-progress outbox rows, sync conflicts, or when monthly closing records exist.
- Create a complete local JSON backup before calling the Cloud RPC.
- The Cloud RPC checks active pharmacy ownership and performs the delete in one transaction.
- The same operation UUID is persisted locally so a retry can complete the local side if the app closes after the Cloud transaction.
- Clear transaction children before parents, then clear matching local outbox entries.
- Preserve products, product barcodes, suppliers, pharmacy membership, devices, sync operation ledger, and local conflict history.

The action clears all transaction data in the selected pharmacy, not only rows tagged as test data. The schema does not currently distinguish test rows from real rows. Use only on a pharmacy whose transaction data has been verified as disposable test data. Monthly closing history blocks the action.

Migration: `202611140001_safe_test_data_cleanup.sql`. Apply to staging only after reviewing it; do not apply to production as part of APK testing.

# Release-ready full app workstream

Branch: `release-ready-full-app`
Base: `full-cloud-sync-phase1` at `441bb2bd70eedfa45654b42aac56a219f332232d`

## Mission

Finish the Hein Pharmacy app as a dependable daily-use product, not as a sequence of APK-only fixes. Keep this branch isolated from `cloud-sync` and do not merge to production without the owner's explicit approval.

## Operating rules

- Preserve all existing local and Cloud data. No reset, destructive repair, blind replay, or live schema migration.
- Keep stock quantities ledger-driven. Never sync a stale batch quantity snapshot over concurrent device activity.
- Sales and purchases must be atomic, idempotent server operations with stable operation UUIDs.
- Treat cloud reachability, successful upload, and completed bidirectional sync as three different states.
- Diagnostics are read-only by default. A repair action must explain the proposed change, show a preview, make a backup where relevant, and require explicit confirmation.
- Avoid frequent APK releases. Use CI, static analysis, unit/integration tests, and targeted diagnostics first; deliver a user-test APK only at meaningful stable milestones.

## In-app diagnostic system

The existing Cloud Sync status screen already contains a consolidated diagnostic action. Extend it into a safe "System Health & Error Center":

1. **App / device** — app version/build, OS, database schema version, device registration, auth state.
2. **Local database** — integrity check, foreign-key violations with table/row references, required tables/columns, duplicate/missing UUIDs, invalid quantities/prices/dates.
3. **Business invariants** — sale/purchase header-line totals, orphan line items, stock batch totals versus stock ledger, negative stock, missing product/batch/supplier links.
4. **Sync outbox** — counts by entity/status/attempts, stable operation ID checks, sanitized error classification, oldest pending age, retry exhaustion.
5. **Cloud checks** — auth and tenant access, per-entity read-only counts, actual Cloud FK existence checks, server RPC availability/version, cursor/revision status.
6. **Cross-device checks** — last pull/push per device, remote changes awaiting pull, stale local revisions, conflicts grouped by cause.
7. **Export** — copyable text report and optional JSON export, with secrets, tokens, personal data, and full transaction payloads excluded.
8. **Repair workflow** — safe suggestions only. No automatic mutation from "Run diagnostics"; each repair is a separate preview + confirmation + audit entry.

## Completion gates

### A. Core local app
- Product and barcode management, suppliers, purchase, sales, batch/expiry, stock adjustments, expenses, dashboard, profit, reports, Excel import/export, backup/restore.
- Validate calculations and transaction rollback on failure.
- Validate Burmese text, date picker, search, barcode scanner, empty states, and large catalogue performance.

### B. Sync correctness
- Complete outbox dispatch for each supported entity with parent-before-child dependencies.
- Atomic purchase and sale operations; stable idempotency on replay.
- Stock adjustment and movement ledger consistency.
- Versioned pull/down-sync for all supported entities.
- Conflict review/resolution that never silently discards a transaction.
- Multi-device tests: offline edits, reconnect, simultaneous sales of last units, concurrent purchases, duplicate replay, interrupted network, device re-registration.

### C. Data safety
- Backup and restore tested against real-sized local data.
- Migration tests from each supported installed schema version.
- No destructive SQL in release migrations without explicit review.
- Compare counts, quantities, sales totals, purchase totals, and profit against a read-only baseline.

### D. Release
- CI format/analyze/test/build all green.
- No known critical/high severity defects.
- Full diagnostic report passes on a clean install and an upgraded install.
- APK install/upgrade test only at stable release candidate.
- Production branch remains untouched until owner approval.

## Current known risks to resolve

- Previous Build #195 report: 674 products, 677 batches, 83 suppliers; 757 unresolved conflicts; 1,434 pending/failed outbox rows; 31 failed catalogue rows. These are historical test values, not current live measurements.
- Batch preview must distinguish actual Cloud foreign-key orphans from Local UUID mapping mismatches.
- The catalogue bundle RPC currently writes batch `qty` snapshots. This is unsafe for concurrent stock and must not be used for live stock synchronization without redesign.
- Existing dispatcher defers batch rows and does not provide complete entity coverage or complete pull/down-sync.
- Review and classify old conflicts before any retry/replay.

## Next implementation sequence

1. Expand safe diagnostics and error classification (read-only).
2. Inspect and fix diagnostic correctness; add tests for local UUID vs Cloud FK identity.
3. Audit local business flows and add regression tests.
4. Design stock-safe batch identity/catalogue sync separately from quantity ledger operations.
5. Complete atomic transaction dispatch and server idempotency tests.
6. Implement revision/cursor based pull and conflict handling.
7. Build the System Health & Error Center UI and safe repair previews.
8. Complete release gates before producing a release candidate APK.

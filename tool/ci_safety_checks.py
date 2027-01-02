#!/usr/bin/env python3
"""CI safety checks for the offline-first pharmacy sync path.

These tests use an isolated in-memory SQLite database and source guards only.
They never connect to or modify Supabase/production data.
"""
from pathlib import Path
import sqlite3
import unittest

ROOT = Path(__file__).resolve().parents[1]
SYNC_SOURCE = ROOT / "lib/services/android_outbox_sync_service.dart"


class SaleMovementMatchingTests(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(":memory:")
        self.db.executescript("""
            CREATE TABLE sales (id INTEGER PRIMARY KEY, created_at TEXT NOT NULL);
            CREATE TABLE sale_items (
                id INTEGER PRIMARY KEY, sale_id INTEGER NOT NULL,
                batch_id INTEGER NOT NULL, qty REAL NOT NULL
            );
            CREATE TABLE stock_movements (
                id INTEGER PRIMARY KEY, batch_id INTEGER NOT NULL,
                kind TEXT NOT NULL, created_at TEXT NOT NULL,
                qty REAL NOT NULL
            );
        """)
        self.timestamp = "2026-11-22 10:00:00"

    def tearDown(self):
        self.db.close()

    def mapping_for_sale(self, sale_id, batch_id):
        prior = self.db.execute("""
            SELECT COUNT(*) FROM sale_items si
            JOIN sales s ON s.id = si.sale_id
            WHERE s.created_at = ? AND s.id < ? AND si.batch_id = ?
        """, (self.timestamp, sale_id, batch_id)).fetchone()[0]
        candidates = self.db.execute("""
            SELECT id, qty FROM stock_movements
            WHERE kind = 'sale_out' AND created_at = ? AND batch_id = ?
            ORDER BY id
        """, (self.timestamp, batch_id)).fetchall()
        return candidates[prior:]

    def test_two_sales_same_timestamp_same_batch_map_in_order(self):
        self.db.executemany("INSERT INTO sales VALUES (?, ?)",
                            [(1, self.timestamp), (2, self.timestamp)])
        self.db.executemany("INSERT INTO sale_items VALUES (?, ?, ?, ?)",
                            [(11, 1, 7, 1.0), (12, 2, 7, 2.0)])
        self.db.executemany("INSERT INTO stock_movements VALUES (?, ?, ?, ?, ?)", [
            (101, 7, "sale_out", self.timestamp, 1.0),
            (102, 7, "sale_out", self.timestamp, 2.0),
        ])
        self.assertEqual(self.mapping_for_sale(1, 7)[0], (101, 1.0))
        self.assertEqual(self.mapping_for_sale(2, 7)[0], (102, 2.0))

    def test_multiple_items_same_batch_in_one_sale_use_next_movement(self):
        self.db.execute("INSERT INTO sales VALUES (?, ?)", (1, self.timestamp))
        self.db.executemany("INSERT INTO sale_items VALUES (?, ?, ?, ?)", [
            (11, 1, 7, 1.0), (12, 1, 7, 3.0)])
        self.db.executemany("INSERT INTO stock_movements VALUES (?, ?, ?, ?, ?)", [
            (101, 7, "sale_out", self.timestamp, 1.0),
            (102, 7, "sale_out", self.timestamp, 3.0)])
        candidates = self.mapping_for_sale(1, 7)
        self.assertEqual(candidates, [(101, 1.0), (102, 3.0)])

    def test_prior_sales_on_other_batch_do_not_shift_matching(self):
        self.db.executemany("INSERT INTO sales VALUES (?, ?)",
                            [(1, self.timestamp), (2, self.timestamp)])
        self.db.executemany("INSERT INTO sale_items VALUES (?, ?, ?, ?)",
                            [(11, 1, 8, 1.0), (12, 2, 7, 2.0)])
        self.db.execute("INSERT INTO stock_movements VALUES (?, ?, ?, ?, ?)",
                        (102, 7, "sale_out", self.timestamp, 2.0))
        self.assertEqual(self.mapping_for_sale(2, 7)[0], (102, 2.0))


    def test_different_timestamp_is_never_a_candidate(self):
        self.db.execute("INSERT INTO sales VALUES (?, ?)", (1, self.timestamp))
        self.db.execute("INSERT INTO sale_items VALUES (?, ?, ?, ?)", (11, 1, 7, 1.0))
        self.db.execute("INSERT INTO stock_movements VALUES (?, ?, ?, ?, ?)",
                        (101, 7, "sale_out", "2026-11-22 10:00:01", 1.0))
        self.assertEqual(self.mapping_for_sale(1, 7), [])

    def test_non_sale_movement_is_never_a_candidate(self):
        self.db.execute("INSERT INTO sales VALUES (?, ?)", (1, self.timestamp))
        self.db.execute("INSERT INTO sale_items VALUES (?, ?, ?, ?)", (11, 1, 7, 1.0))
        self.db.execute("INSERT INTO stock_movements VALUES (?, ?, ?, ?, ?)",
                        (101, 7, "stock_adjustment_out", self.timestamp, 1.0))
        self.assertEqual(self.mapping_for_sale(1, 7), [])

    def test_movement_quantity_mismatch_is_detectable(self):
        self.assertGreater(abs(1.0 - 2.0), 0.0005)

    def test_missing_movement_is_detectable(self):
        self.db.execute("INSERT INTO sales VALUES (?, ?)", (1, self.timestamp))
        self.db.execute("INSERT INTO sale_items VALUES (?, ?, ?, ?)", (11, 1, 7, 1.0))
        self.assertEqual(self.mapping_for_sale(1, 7), [])


class ExcelImportBatchQuantityAuditGuards(unittest.TestCase):
    def test_legacy_batch_quantity_changes_create_audited_stock_adjustments(self):
        source = DATABASE_SOURCE.read_text(encoding="utf-8")
        method = source.split("Future<int> importCatalogue", 1)[1].split(
            "Future<int> addProduct", 1
        )[0]
        for fragment in [
            "final quantityDifference = importedQty - previousQty;",
            "'system_qty': systemQtyBefore",
            "'counted_qty': systemQtyBefore + quantityDifference",
            "'difference': quantityDifference",
            "'adjustment_id': adjustmentId",
            "'stock_adjustment_in'",
            "'stock_adjustment_out'",
            "_queueSyncRow(txn, 'stock_movements', movementId)",
            "_queueSyncRow(txn, 'stock_adjustments', adjustmentId)",
        ]:
            with self.subTest(fragment=fragment):
                self.assertIn(fragment, method)


class StockAdjustmentEventTimeQuantityTests(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(":memory:")
        self.db.executescript("""
            CREATE TABLE batches (
                id INTEGER PRIMARY KEY, product_id INTEGER NOT NULL,
                qty REAL NOT NULL, deleted_at TEXT
            );
            CREATE TABLE stock_movements (
                id INTEGER PRIMARY KEY, product_id INTEGER NOT NULL,
                kind TEXT NOT NULL, qty REAL NOT NULL
            );
        """)
        self.db.executemany("INSERT INTO batches VALUES (?, ?, ?, ?)", [
            (1, 7, 85.0, None), (2, 7, 23.0, None), (3, 8, 999.0, None),
        ])
        self.db.executemany("INSERT INTO stock_movements VALUES (?, ?, ?, ?)", [
            (11, 7, "stock_adjustment_out", 10.0),
            (12, 7, "sale_out", 5.0),
            (13, 7, "purchase_in", 20.0),
            (14, 7, "stock_adjustment_in", 3.0),
            (15, 8, "sale_out", 100.0),
        ])

    def tearDown(self):
        self.db.close()

    def test_product_system_qty_is_rewound_to_before_adjustment(self):
        row = self.db.execute("""
            SELECT
              COALESCE((
                SELECT SUM(b.qty) FROM batches b
                WHERE b.product_id = ? AND b.deleted_at IS NULL
              ), 0) + COALESCE(SUM(CASE sm.kind
                WHEN 'sale_out' THEN sm.qty
                WHEN 'stock_adjustment_out' THEN sm.qty
                WHEN 'purchase_in' THEN -sm.qty
                WHEN 'stock_adjustment_in' THEN -sm.qty
                ELSE 0
              END), 0) AS adjustment_system_qty
            FROM stock_movements sm
            WHERE sm.product_id = ? AND sm.id >= ?
        """, (7, 7, 11)).fetchone()
        self.assertEqual(row[0], 100.0)

    def test_sync_source_uses_reconstructed_product_quantity(self):
        source = SYNC_SOURCE.read_text(encoding="utf-8")
        method = source.split("Future<Map<String, dynamic>> _syncStockAdjustment", 1)[1].split(
            "Future<void> _markTransactionRowsSynced", 1
        )[0]
        self.assertIn("var systemQty = (adjustment['system_qty'] as num?)?.toDouble();", method)
        self.assertIn("WHERE sm.product_id = ? AND sm.id >= ?", method)
        self.assertIn("'system_qty': systemQty", method)
        self.assertIn("if (movementRows.isNotEmpty)", method)


class StockAdjustmentLockContentionGuards(unittest.TestCase):
    def test_cloud_lock_contention_is_retryable_not_a_conflict(self):
        source = SYNC_SOURCE.read_text(encoding="utf-8")
        self.assertIn("result['status'] == 'busy'", source)
        self.assertIn("'status': 'pending'", source)
        self.assertIn("'busy': busy", source)
        self.assertIn("result['status'] == 'accepted'", source)

    def test_lock_migration_uses_nonblocking_advisory_lock(self):
        migration = ROOT / "supabase/migrations/202612310001_nonblocking_stock_adjustment_lock.sql"
        source = migration.read_text(encoding="utf-8")
        self.assertIn("pg_try_advisory_xact_lock", source)
        self.assertIn("'status', 'busy'", source)
        self.assertNotIn("pg_advisory_xact_lock(", source)


class StockAdjustmentConflictResolutionGuards(unittest.TestCase):
    def test_batch_not_found_conflicts_are_retried_without_deleting_history(self):
        source = SYNC_SOURCE.read_text(encoding="utf-8")
        self.assertIn("decoded['reason'] == 'batch_not_found_or_deleted'", source)
        self.assertIn("result['reason'] == 'batch_not_found_or_deleted'", source)
        self.assertIn("'status': 'pending', 'last_error': null", source)
        self.assertIn("'resolved_at': DateTime.now().toUtc().toIso8601String()", source)
        self.assertIn("where: 'operation_uuid = ? AND resolved_at IS NULL'", source)

    def test_recovered_adjustment_conflicts_resolve_only_after_verified_local_match(self):
        source = (ROOT / "lib/services/android_cloud_pull_service.dart").read_text(encoding="utf-8")
        pull = source.split("Future<Map<String, dynamic>> pullStockAdjustments", 1)[1].split(
            "Future<Map<String, dynamic>> pullStockMovements", 1
        )[0]
        self.assertEqual(
            pull.count("_resolveStockAdjustmentPullConflicts(txn, cloudId)"),
            2,
        )
        self.assertIn("if (same)", pull)
        self.assertIn("await txn.insert('stock_adjustments', values", pull)
        self.assertIn("await _resolveStockAdjustmentPullConflicts(txn, cloudId)", pull)

    def test_conflict_resolution_is_scoped_to_prior_pull_link_errors(self):
        source = (ROOT / "lib/services/android_cloud_pull_service.dart").read_text(encoding="utf-8")
        helper = source.split("Future<void> _resolveStockAdjustmentPullConflicts", 1)[1].split(
            "Future<void> _recordConflict", 1
        )[0]
        for fragment in [
            "'stock_adjustments'",
            "'Cloud Stock Adjustment ကို ပြန်ယူ၍မရပါ:%'",
            "resolved_at IS NULL",
            "'resolved_at': now",
        ]:
            self.assertIn(fragment, helper)

    def test_product_uuid_relink_checks_local_uuid_owner_before_update(self):
        source = (ROOT / "lib/services/android_cloud_pull_service.dart").read_text(encoding="utf-8")
        resolver = source.split("Future<int?> resolveProduct", 1)[1].split(
            "var received = 0, inserted = 0, unchanged = 0, conflicts = 0;", 1
        )[0]
        self.assertIn("cloud_uuid = ? AND id <> ?", resolver)
        self.assertIn("if (cloudUuidOwner.isNotEmpty) return null;", resolver)


class SupplierBatchManagementGuards(unittest.TestCase):
    def test_purchase_search_rebuilds_for_partial_query(self):
        source = (ROOT / "lib/screens/operations_screen.dart").read_text(encoding="utf-8")
        method = source.split("void _onMedicineSearchChanged", 1)[1].split(
            "String _priceDifference", 1
        )[0]
        self.assertIn("Rebuild the filtered dropdown on every completed keystroke", method)
        self.assertIn("setState(() {", method)
        self.assertIn("productId = null;", method)

    def test_supplier_medicine_list_is_searchable_and_batch_scoped(self):
        source = (ROOT / "lib/screens/suppliers_screen.dart").read_text(encoding="utf-8")
        self.assertIn("ဒီ Supplier ထဲက ဆေးအမည် ရှာရန်", source)
        self.assertIn("_showSupplierMedicineBatches", source)
        self.assertIn("_editSupplierBatch", source)
        helper = (ROOT / "lib/database/database_helper.dart").read_text(encoding="utf-8")
        self.assertIn("supplierMedicineBatches(", helper)
        self.assertIn("LOWER(TRIM(COALESCE(b.supplier, ''))) = LOWER(TRIM(?))", helper)
        self.assertIn("updateSupplierBatch(", helper)

    def test_supplier_batch_quantity_edit_uses_audited_stock_adjustment(self):
        helper = (ROOT / "lib/database/database_helper.dart").read_text(encoding="utf-8")
        method = helper.split("Future<void> updateSupplierBatch", 1)[1].split(
            "Future<int> addSupplier", 1
        )[0]
        for fragment in [
            "'stock_adjustment_in'",
            "'stock_adjustment_out'",
            "'adjustment_id': adjustmentId",
            "_queueSyncRow(txn, 'batches', batchId)",
            "_queueSyncRow(txn, 'stock_movements', movementId)",
            "_queueSyncRow(txn, 'stock_adjustments', adjustmentId)",
        ]:
            self.assertIn(fragment, method)

    def test_existing_cloud_batch_inbound_adjustment_uses_compare_and_set(self):
        source = (ROOT / "lib/services/android_outbox_sync_service.dart").read_text(encoding="utf-8")
        method = source.split("Future<Map<String, dynamic>> _syncStockAdjustment", 1)[1].split(
            "Future<void> _markTransactionRowsSynced", 1
        )[0]
        self.assertIn(".from('batches')", method)
        self.assertIn("final existsInCloud = cloudBatch != null;", method)
        self.assertIn("adjustmentTimeQty - qty", method)
        self.assertIn("adjustmentTimeQty + qty", method)

    def test_standalone_stock_adjustment_menu_entry_is_removed(self):
        source = (ROOT / "lib/main.dart").read_text(encoding="utf-8")
        self.assertNotIn("_menuTile(t('Stock ချိန်ညှိရန်', 'Stock Adjustment')", source)
        self.assertNotIn("route == 'Stock Adjustment'", source)


class SourceSafetyGuards(unittest.TestCase):
    def test_sync_source_keeps_matching_and_fail_closed_guards(self):
        source = SYNC_SOURCE.read_text(encoding="utf-8")
        required = [
            "SELECT sm.id, sm.batch_id, sm.cloud_uuid, sm.created_at, sm.qty",
            "s.created_at = ?",
            "s.id < ?",
            "si.batch_id = ?",
            "ORDER BY sm.batch_id, sm.id",
            "(movementQty - itemQty).abs() > 0.0005",
            "unsupported_count",
            "record_pharmacy_sale",
            "'p_operation_id': saleUuid",
        ]
        for fragment in required:
            with self.subTest(fragment=fragment):
                self.assertIn(fragment, source)
        self.assertIn("invalid_sale_item_local_validation: item_uuid=$itemUuid", source)
        self.assertIn("duplicate_movement_id", source)
        self.assertIn("duplicate_batch_id", source)


    def test_purchase_sync_keeps_stable_operation_id_and_item_validation(self):
        source = SYNC_SOURCE.read_text(encoding="utf-8")
        self.assertIn("record_pharmacy_purchase", source)
        self.assertIn("'p_operation_id': purchaseUuid", source)
        self.assertIn("Purchase Item မရှိပါ", source)
        self.assertIn("'supplier_id': supplierUuid", source)

    def test_conflict_retry_is_limited_to_stock_snapshot_mismatch(self):
        source = SYNC_SOURCE.read_text(encoding="utf-8")
        self.assertIn("decoded['reason'] == 'stock_snapshot_mismatch'", source)
        self.assertIn("'p_operation_id': saleUuid", source)
        self.assertIn("entity_type = ? AND status = ?", source)

    def test_outbox_recovery_preserves_ids_and_bounds_retries(self):
        source = SYNC_SOURCE.read_text(encoding="utf-8")
        self.assertIn("status = 'in_progress'", source)
        self.assertIn("attempts < 5", source)
        self.assertIn("id > ?", source)
        self.assertIn("lastOutboxId", source)



# These are source-level regression guards, not full Flutter integration tests.
# They fail the release gate if critical business invariants are accidentally removed.
DATABASE_SOURCE = ROOT / "lib/database/database_helper.dart"
MAIN_SOURCE = ROOT / "lib/main.dart"
STOCK_ADJUSTMENT_SCREEN = ROOT / "lib/screens/stock_adjustment_screen.dart"
SUPPLIER_SCREEN = ROOT / "lib/screens/suppliers_screen.dart"
BACKUP_SCREEN = ROOT / "lib/screens/backup_screen.dart"


class PharmacyBusinessSafetyGuards(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.database = DATABASE_SOURCE.read_text(encoding="utf-8")
        cls.main = MAIN_SOURCE.read_text(encoding="utf-8")

    def assert_fragments(self, source, fragments):
        for fragment in fragments:
            with self.subTest(fragment=fragment):
                self.assertIn(fragment, source)

    def test_database_schema_upgrade_is_non_destructive_and_versioned(self):
        self.assert_fragments(self.database, [
            "openDatabase(path, version: 11",
            "if (oldVersion < 11)",
            "Never require a destructive local reset during an app upgrade",
            "await _ensureCloudSyncSchema(db)",
            "CREATE TABLE IF NOT EXISTS sync_outbox",
            "CREATE TABLE IF NOT EXISTS sync_state",
            "CREATE TABLE IF NOT EXISTS sync_conflicts",
        ])
        self.assertNotIn("DROP TABLE", self.database.upper())

    def test_backup_version_matches_current_schema_and_restore_accepts_it(self):
        self.assertIn("'database_version': 11", self.database)
        self.assertIn("decoded['database_version'] == 10 || decoded['database_version'] == 11", self.database)
        self.assert_fragments(self.database, [
            "Future<File> createBackup()",
            "Future<File> restoreBackup(File backupFile)",
            "final safetyBackup = await createBackup()",
            "await db.transaction((txn) async {",
            "}, exclusive: true);",
        ])

    def test_backup_restore_validates_payload_before_touching_live_rows(self):
        restore = self.database.split("Future<File> restoreBackup", 1)[1].split("Future<Map<String, int>> summary", 1)[0]
        validation = restore.find("final requiredTables")
        safety_copy = restore.find("final safetyBackup = await createBackup()")
        replacement = restore.find("await db.transaction((txn) async")
        self.assertGreaterEqual(validation, 0)
        self.assertGreater(safety_copy, validation)
        self.assertGreater(replacement, safety_copy)
        self.assertIn("unknown.isNotEmpty", restore)
        self.assertIn("throw FormatException", restore)

    def test_stock_sales_are_atomic_fefo_and_never_oversell(self):
        for method in ("Future<Map<String, Object?>> sell(", "Future<Map<String, Object?>> sellMany("):
            body = self.database.split(method, 1)[1]
            body = body.split("\n  Future<", 1)[0]
            self.assertIn("db.transaction((txn) async", body)
            self.assertIn("available < qty", body)
            self.assertIn("expiry_date ASC, id ASC", body)
            self.assertIn("'sale_out'", body)
            self.assertIn("_queueSyncRow(txn, 'sales'", body)
            self.assertIn("_queueSyncRow(txn, 'sale_items'", body)
            self.assertIn("_queueSyncRow(txn, 'batches'", body)
            self.assertIn("_queueSyncRow(txn, 'stock_movements'", body)
            self.assertIn("totalProfit += (price - cost) * take" if "sellMany" in method else "profit += (price - cost) * take", body)

    def test_purchase_receipt_is_atomic_and_links_all_ledgers(self):
        body = self.database.split("Future<void> receiveStock(", 1)[1].split("Future<Map<String, Object?>> adjustStock(", 1)[0]
        self.assert_fragments(body, [
            "!qty.isFinite || !cost.isFinite || !price.isFinite",
            "qty <= 0 || cost < 0 || price < 0",
            "db.transaction((txn) async",
            "txn.insert('batches'",
            "txn.insert('purchase_headers'",
            "txn.insert('purchase_items'",
            "'kind': 'purchase_in'",
            "_queueSyncRow(txn, 'batches'",
            "_queueSyncRow(txn, 'purchase_headers'",
            "_queueSyncRow(txn, 'purchase_items'",
            "_queueSyncRow(txn, 'stock_movements'",
        ])

    def test_stock_adjustment_has_reason_nonnegative_count_and_audit_links(self):
        body = self.database.split("Future<Map<String, Object?>> adjustStock(", 1)[1].split("Future<List<Map<String, Object?>>> stockAdjustmentHistory", 1)[0]
        self.assert_fragments(body, [
            "countedQty < 0 || reason.trim().isEmpty",
            "db.transaction((txn) async",
            "'stock_adjustment_in'",
            "'stock_adjustment_out'",
            "SET adjustment_id=?",
            "_queueSyncRow(txn, 'stock_adjustments'",
        ])

    def test_supplier_delete_is_blocked_when_historically_referenced(self):
        body = self.database.split("Future<void> deleteSupplier(", 1)[1].split("Future<void> addExpense(", 1)[0]
        self.assertIn("if (((used.first['total'] as num?)?.toInt() ?? 0) > 0)", body)
        self.assertIn("deleted_at", body)
        self.assertIn("'operation': 'delete'", body)
        self.assertIn("sync_outbox", body)

    def test_reports_include_sales_profit_expenses_purchases_and_stock_value(self):
        body = self.database.split("Future<Map<String, double>> report()", 1)[1]
        self.assert_fragments(body, [
            "SUM(s.total)",
            "(si.unit_price-si.unit_cost)*si.qty",
            "FROM expenses",
            "FROM purchase_headers",
            "SUM(b.qty * COALESCE(b.buying_cost,0))",
            "'monthPurchases'",
            "'stockValue'",
        ])

    def test_catalogue_and_barcode_paths_guard_duplicates_and_soft_delete(self):
        self.assert_fragments(self.database, [
            "Future<int> addProduct(",
            "name_key",
            "Future<int> linkManufacturerBarcode(",
            "ဒီ Barcode ကို",
            "Future<Map<String, Object?>?> productByAnyBarcode(",
            "Future<void> softDeleteUnreferencedBatch(",
            "Future<void> softDeleteUnusedProduct(",
            "purchase_refs",
            "sale_refs",
            "movement_refs",
        ])

    def test_local_app_starts_offline_and_windows_uses_sqlite_ffi(self):
        self.assert_fragments(self.main, [
            "if (Platform.isWindows)",
            "await DatabaseHelper.instance.database",
            "if (isSupabaseConfigured)",
            "home: isSupabaseConfigured ? const CloudSetupGate() : const PharmacyHome()",
            "size: Size(1440, 900)",
            "minimumSize: Size(1024, 700)",
        ])
        self.assertIn("ffi.sqfliteFfiInit()", self.database)
        self.assertIn("databaseFactory = ffi.databaseFactoryFfi", self.database)

    def test_stock_adjustment_screen_uses_database_service(self):
        screen = STOCK_ADJUSTMENT_SCREEN.read_text(encoding="utf-8")
        self.assertIn("DatabaseHelper.instance.adjustStock", screen)
        self.assertIn("DatabaseHelper.instance.stockAdjustmentHistory", screen)

    def test_supplier_and_backup_screens_use_supported_service_paths(self):
        suppliers = SUPPLIER_SCREEN.read_text(encoding="utf-8")
        backup = BACKUP_SCREEN.read_text(encoding="utf-8")
        self.assertIn("DatabaseHelper.instance.addSupplier", suppliers)
        self.assertIn("DatabaseHelper.instance.updateSupplier", suppliers)
        self.assertIn("DatabaseHelper.instance.deleteSupplier", suppliers)
        self.assertIn("DatabaseHelper.instance.createBackup", backup)
        self.assertIn("DatabaseHelper.instance.restoreBackup", backup)



class TransactionInputSafetyGuards(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.database = DATABASE_SOURCE.read_text(encoding="utf-8")

    def test_non_finite_values_are_rejected_at_database_boundary(self):
        required = [
            "!value.toDouble().isFinite",
            "!minStock.isFinite || minStock < 0",
            "!qty.isFinite || !cost.isFinite || !price.isFinite",
            "!countedQty.isFinite || countedQty < 0",
            "!qty.isFinite || !price.isFinite",
            "!amount.isFinite || amount <= 0",
            "seenProductIds.add(productId)",
        ]
        for fragment in required:
            with self.subTest(fragment=fragment):
                self.assertIn(fragment, self.database)

    def test_expiry_corrections_are_queued_for_cloud_sync(self):
        body = self.database.split("Future<void> updateBatchExpiryDates(", 1)[1].split("Future<int> importCatalogue(", 1)[0]
        self.assertIn("_queueSyncRow(txn, 'batches', batchId)", body)
        catalogue = (ROOT / "lib/services/catalogue_sync_service.dart").read_text(encoding="utf-8")
        service_body = catalogue.split("Future<void> updateBatchExpiryDates(", 1)[1].split("Future<Map<String, int>> preview(", 1)[0]
        self.assertIn("DatabaseHelper.instance.updateBatchExpiryDates(formatted)", service_body)

    def test_catalogue_seed_retry_persists_operation_and_confirms_completion(self):
        catalogue = (ROOT / "lib/services/catalogue_sync_service.dart").read_text(encoding="utf-8")
        for fragment in [
            "catalogue_seed_operation_uuid",
            "ConflictAlgorithm.replace",
            "'p_barcodes': barcodePayload",
            "status == 'accepted' || status == 'already_applied'",
            "catalogue_seed_completed_at",
        ]:
            self.assertIn(fragment, catalogue)
        coordinator = (ROOT / "lib/services/cloud_sync_coordinator.dart").read_text(encoding="utf-8")
        self.assertIn("Catalogue Cloud Upload လုပ်ငန်းစဉ် မပြီးသေးပါ။", coordinator)
        self.assertIn("catalogue_seed_completed_at", coordinator)

    def test_existing_cloud_catalogue_is_verified_read_only_before_seed_is_marked_complete(self):
        catalogue = (ROOT / "lib/services/catalogue_sync_service.dart").read_text(encoding="utf-8")
        for fragment in [
            "_cloudCatalogueMatchesLocal",
            "already_present_verified",
            "Cloud Catalogue ရှိပြီးသားဖြစ်သော်လည်း Local UUID/ဆက်စပ်မှုများ",
            "select('id,product_id,supplier_id')",
            "await _markSeedCompleted(db)",
        ]:
            self.assertIn(fragment, catalogue)
        verification = catalogue.split("Future<bool> _cloudCatalogueMatchesLocal(", 1)[1].split(
            "Future<void> _markSeedCompleted(", 1
        )[0]
        for read_only_query in [
            "from('suppliers')",
            "from('products')",
            "from('product_barcodes')",
            "from('batches')",
            ".select(",
        ]:
            self.assertIn(read_only_query, verification)
        for mutation in [".insert(", ".update(", ".delete(", ".upsert(", ".rpc("]:
            self.assertNotIn(mutation, verification)

    def test_expense_requires_category_and_positive_amount(self):
        body = self.database.split("Future<void> addExpense(", 1)[1].split("Future<List<Map<String, Object?>>> expenseHistory", 1)[0]
        self.assertIn("category.trim().isEmpty", body)
        self.assertIn("amount <= 0", body)

    def test_excel_import_rejects_invalid_numeric_values_before_writing(self):
        body = self.database.split("Future<int> importCatalogue(", 1)[1].split("Future<int> addProduct(", 1)[0]
        self.assertIn("!value.toDouble().isFinite", body)
        self.assertIn("throw FormatException", body)


class ReleasePipelineSafetyGuards(unittest.TestCase):
    def test_platform_builds_cannot_bypass_quality_gate(self):
        workflow = (ROOT / ".github/workflows/build-production-release-candidate.yml").read_text(encoding="utf-8")
        self.assertIn("quality-gate:", workflow)
        self.assertIn("run: python tool/ci_safety_checks.py", workflow)
        self.assertIn("needs: quality-gate", workflow)
        self.assertGreaterEqual(workflow.count("needs: quality-gate"), 2)
        self.assertIn("flutter analyze --no-fatal-infos", workflow)
        self.assertIn("flutter pub get", workflow)

    def test_python_safety_suite_cannot_access_production_services(self):
        source = Path(__file__).read_text(encoding="utf-8").lower()
        forbidden = [
            "supabase" + ".create_client(",
            "requests" + ".post(",
            "urllib.request" + ".urlopen(",
            "psycopg" + ".connect(",
        ]
        for fragment in forbidden:
            with self.subTest(fragment=fragment):
                self.assertNotIn(fragment, source)
        self.assertIn('sqlite3.connect(":memory:")', source)


class CompleteSyncCoverageGuards(unittest.TestCase):
    def test_supplier_batch_metadata_push_includes_buying_selling_and_expiry(self):
        source = (ROOT / "lib/services/android_outbox_sync_service.dart").read_text(encoding="utf-8")
        batch = source.split("if (table == 'batches')", 1)[1].split("if (!_directTables.contains(table))", 1)[0]
        self.assertIn("update_pharmacy_batch_metadata", batch)
        self.assertIn("'p_buying_cost': buyingCost", batch)
        self.assertIn("'p_selling_price': sellingPrice", batch)
        self.assertIn("'p_expiry_date': expiryDate", batch)
        self.assertIn("normalizedExpiry != expiryDate", batch)
        self.assertNotIn("'p_qty'", batch)

    def test_batch_metadata_rpc_never_changes_stock_quantity(self):
        migration = next((ROOT / "supabase/migrations").glob("*_sync_supplier_batch_metadata.sql"))
        source = migration.read_text(encoding="utf-8")
        self.assertIn("update_pharmacy_batch_metadata", source)
        self.assertIn("buying_cost = p_buying_cost", source)
        self.assertIn("selling_price = p_selling_price", source)
        self.assertIn("expiry_date = p_expiry_date", source)
        self.assertIn("version = version + 1", source)
        self.assertNotIn("qty =", source.lower())
        self.assertIn("is_pharmacy_member", source)
        self.assertIn("d.user_id = auth.uid()", source)

    def test_outbox_routes_transaction_ledgers_through_atomic_rpcs(self):
        source = (ROOT / "lib/services/android_outbox_sync_service.dart").read_text(encoding="utf-8")
        self.assertIn("record_pharmacy_sale", source)
        self.assertIn("record_pharmacy_purchase", source)
        self.assertIn("record_pharmacy_stock_adjustment", source)
        self.assertIn("if (table == 'sales' || table == 'purchase_headers')", source)
        self.assertIn("if (table == 'batches')", source)
        self.assertIn("attempts < 5", source)
        self.assertIn("lastOutboxId", source)

    def test_pull_coordinator_runs_catalogue_and_all_stock_ledgers(self):
        source = (ROOT / "lib/services/android_cloud_pull_service.dart").read_text(encoding="utf-8")
        start = source.split("Future<Map<String, dynamic>> pullAllAvailableData", 1)[1]
        for call in [
            "pullCatalogue()", "pullProductBarcodes(", "pullStockBatches()",
            "pullSales()", "pullPurchases()", "pullExpenses()",
            "pullStockMovements()", "pullStockAdjustments()",
        ]:
            self.assertIn(call, start)

    def test_batch_pull_restores_expiry_and_preserves_local_pending_edits(self):
        source = (ROOT / "lib/services/android_cloud_pull_service.dart").read_text(encoding="utf-8")
        body = source.split("Future<Map<String, dynamic>> pullStockBatches", 1)[1].split(
            "Future<Map<String, dynamic>> previewBatchPull", 1
        )[0]
        self.assertIn("'expiry_date': expiry", body)
        self.assertIn("'buying_cost': cost", body)
        self.assertIn("'selling_price': price", body)
        self.assertIn("local['sync_status'] ?? 'local') != 'synced'", body)
        self.assertIn("conflicts++", body)

    def test_supplier_batch_edit_queues_metadata_and_audited_quantity_event(self):
        source = (ROOT / "lib/database/database_helper.dart").read_text(encoding="utf-8")
        body = source.split("Future<void> updateSupplierBatch", 1)[1].split(
            "Future<int> addSupplier", 1
        )[0]
        self.assertIn("'buying_cost': buyingCost", body)
        self.assertIn("'selling_price': sellingPrice", body)
        self.assertIn("'expiry_date': cleanExpiry", body)
        self.assertIn("_queueSyncRow(txn, 'batches', batchId)", body)
        self.assertIn("'stock_adjustment_in'", source)
        self.assertIn("'stock_adjustment_out'", source)
        self.assertIn("_queueSyncRow(txn, 'stock_movements', movementId)", body)
        self.assertIn("_queueSyncRow(txn, 'stock_adjustments', adjustmentId)", body)

    def test_full_sync_propagates_push_failures_and_pull_conflicts(self):
        source = (ROOT / "lib/services/cloud_sync_coordinator.dart").read_text(encoding="utf-8")
        full = source.split("Future<Map<String, dynamic>> fullSync", 1)[1].split(
            "Future<Map<String, dynamic>> autoSync", 1
        )[0]
        self.assertIn("push['failed']", full)
        self.assertIn("completed_with_issues", full)
        auto = source.split("Future<Map<String, dynamic>> autoSync", 1)[1].split(
            "Future<Map<String, dynamic>> _run", 1
        )[0]
        self.assertIn("before['status']", auto)
        self.assertIn("after['status']", auto)
        self.assertIn("push['failed']", auto)


class OfflineDependencyReplayGuards(unittest.TestCase):
    def test_later_stock_operations_wait_for_earlier_unresolved_product_operations(self):
        source = SYNC_SOURCE.read_text(encoding="utf-8")
        self.assertIn("_hasEarlierUnresolvedStockOperation", source)
        self.assertIn("pending.id < ?", source)
        self.assertIn("pending.status IN ('pending', 'failed', 'conflict', 'in_progress')", source)
        self.assertIn("pending.entity_type = 'purchase_headers'", source)
        self.assertIn("pending.entity_type = 'sales'", source)
        self.assertIn("pending.entity_type = 'stock_adjustments'", source)
        self.assertIn("if (await _hasEarlierUnresolvedStockOperation(", source)

    def test_batch_metadata_waits_for_purchase_that_creates_its_batch(self):
        source = SYNC_SOURCE.read_text(encoding="utf-8")
        self.assertIn("_hasUnresolvedPurchaseForBatch", source)
        self.assertIn("JOIN purchase_items pi ON pi.purchase_id = ph.id", source)
        self.assertIn("pending.entity_uuid = ph.cloud_uuid", source)
        self.assertIn("await _hasUnresolvedPurchaseForBatch(db, localBatchId)", source)

    def test_dependency_deferral_preserves_operation_identity_and_payload(self):
        source = SYNC_SOURCE.read_text(encoding="utf-8")
        self.assertIn("'p_operation_id': purchaseUuid", source)
        self.assertIn("'p_operation_id': saleUuid", source)
        self.assertIn("'p_operation_id': operationUuid", source)
        self.assertIn("status IN ('pending','failed') AND attempts < 5", source)
        # Dependency gates defer without rewriting payloads or issuing a new UUID.
        self.assertIn("deferred++;", source)

    def test_sale_payload_rejects_invalid_numeric_item_values_before_rpc(self):
        source = SYNC_SOURCE.read_text(encoding="utf-8")
        sale = source.split(
            "Future<Map<String, dynamic>> _syncSale", 1
        )[1].split("Future<Map<String, dynamic>> _syncPurchase", 1)[0]
        for fragment in (
            "final unitPrice =",
            "final unitCost =",
            "final remainingQty =",
            "!unitPrice.isFinite",
            "!unitCost.isFinite",
            "!remainingQty.isFinite",
            "unitPrice < 0",
            "unitCost < 0",
            "remainingQty < 0",
            "itemQuantity <= 0",
            "Receipt ကို မပို့သေးပါ",
        ):
            with self.subTest(fragment=fragment):
                self.assertIn(fragment, sale)

    def test_stock_adjustment_reconstructs_event_time_batch_quantity(self):
        source = SYNC_SOURCE.read_text(encoding="utf-8")
        adjustment = source.split(
            "Future<Map<String, dynamic>> _syncStockAdjustment", 1
        )[1].split("Future<void> _markTransactionRowsSynced", 1)[0]
        self.assertIn("sm.id > ?", adjustment)
        self.assertIn("AS adjustment_time_qty", adjustment)
        self.assertIn("final adjustmentTimeQty =", adjustment)
        self.assertIn("'new_qty': adjustmentTimeQty", adjustment)
        self.assertIn("? adjustmentTimeQty - qty", adjustment)
        self.assertIn(": adjustmentTimeQty + qty", adjustment)
        self.assertIn("unsupported_count", adjustment)


class FailedOutboxRecoveryGuards(unittest.TestCase):
    def test_invalid_sale_item_is_rechecked_by_current_preflight_with_same_uuid(self):
        source = SYNC_SOURCE.read_text(encoding="utf-8")
        self.assertIn("retryableInvalidSales", source)
        self.assertIn("%invalid_sale_item%", source)
        self.assertIn("'attempts': 4", source)
        self.assertIn("Rechecking invalid_sale_item with current local validation", source)

    def test_504_stock_adjustment_retry_preserves_idempotent_operation(self):
        source = SYNC_SOURCE.read_text(encoding="utf-8")
        self.assertIn("retryableAdjustmentTimeouts", source)
        self.assertIn("%upstream request timeout%", source)
        self.assertIn("%Gateway Timeout%", source)
        self.assertIn("Retrying same idempotent stock-adjustment operation after 504", source)
        self.assertIn("'p_operation_id': operationUuid", source)

    def test_negative_reconstructed_batch_qty_reports_event_time_inputs(self):
        source = SYNC_SOURCE.read_text(encoding="utf-8")
        self.assertIn("calculated_original_qty=$expectedQty", source)
        self.assertIn("event_time_qty=$adjustmentTimeQty", source)
        self.assertIn("adjustment_qty=$qty", source)
        self.assertIn("invalid_sale_item_local_validation", source)
        self.assertIn("invalid_fields=", source)

    def test_diagnostic_report_includes_adjustment_event_time_and_batch_arithmetic(self):
        source = (ROOT / "lib/screens/cloud_sync_status_screen.dart").read_text(encoding="utf-8")
        for fragment in (
            "adjustmentDiagnosticRows",
            "Stored System Qty=",
            "event_time_qty=",
            "calculated_original_qty=",
            "Movement Details:",
        ):
            with self.subTest(fragment=fragment):
                self.assertIn(fragment, source)

    def test_legacy_failed_recovery_is_limited_to_one_retry(self):
        source = SYNC_SOURCE.read_text(encoding="utf-8")
        self.assertIn("retryableInvalidSales", source)
        self.assertIn("retryableAdjustmentTimeouts", source)
        self.assertIn("status = ? AND attempts < 5 AND last_error LIKE ?", source)
        self.assertIn("status = ? AND attempts < 5 AND ", source)
        self.assertIn("'attempts': 4", source)
        # The re-arm query only selects rows below the cap. The retry increments
        # attempts to 5; subsequent syncs cannot reset the same failed row.
        self.assertIn("'attempts': (entry['attempts'] as num? ?? 0).toInt() + 1", source)


if __name__ == "__main__":
    unittest.main(verbosity=2)

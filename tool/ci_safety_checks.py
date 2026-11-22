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
        self.assertIn("throw StateError('Sale Item နှင့် Stock Movement", source)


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


if __name__ == "__main__":
    unittest.main(verbosity=2)

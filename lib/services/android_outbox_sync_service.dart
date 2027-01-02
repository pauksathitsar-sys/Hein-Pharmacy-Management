import 'dart:convert';

import 'package:sqflite/sqflite.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../database/database_helper.dart';

/// First Android outbox dispatcher.
///
/// Only reference/catalogue rows are written directly. Stock batches and
/// transaction ledgers are intentionally held until their grouped RPC
/// dispatchers are enabled; they must never be uploaded as ordinary row
/// snapshots because that could overwrite concurrent stock quantities.
class AndroidOutboxSyncService {
  AndroidOutboxSyncService._();
  static final instance = AndroidOutboxSyncService._();
  bool _running = false;

  // Local transaction timestamps are stored as device-local wall time.
  // Convert them to an explicit UTC instant only at the Cloud boundary.
  String? _toUtcIso8601(Object? value) {
    final raw = (value ?? '').toString().trim();
    if (raw.isEmpty) return null;
    final parsed = DateTime.tryParse(raw);
    if (parsed == null) return raw;
    return parsed.toUtc().toIso8601String();
  }

  static const _directTables = <String>{'suppliers', 'products', 'expenses', 'product_barcodes'};


  Future<Map<String, dynamic>> _syncSale(
    SupabaseClient client, dynamic db, String pharmacyId, String deviceId,
    String saleUuid,
  ) async {
    final headers = await db.query('sales',
        where: 'cloud_uuid = ?', whereArgs: [saleUuid], limit: 1);
    if (headers.isEmpty) throw StateError('Local Sale မတွေ့ပါ');
    final sale = headers.first;
    final rows = await db.rawQuery('''
      SELECT si.*, p.cloud_uuid AS product_uuid, b.cloud_uuid AS batch_uuid
      FROM sale_items si
      JOIN products p ON p.id = si.product_id
      JOIN batches b ON b.id = si.batch_id
      WHERE si.sale_id = ? ORDER BY si.id
    ''', [sale['id']]);
    if (rows.isEmpty) throw StateError('Sale Item မရှိပါ');
    // Avoid SQLite window functions so this also works with older Android
    // system SQLite versions. Sale and movement rows share the sale timestamp.
    final movementRows = await db.rawQuery('''
      SELECT sm.id, sm.batch_id, sm.cloud_uuid, sm.created_at, sm.qty
      FROM stock_movements sm
      WHERE sm.kind = 'sale_out'
        AND sm.created_at = ?
        AND sm.batch_id IN (SELECT batch_id FROM sale_items WHERE sale_id = ?)
      ORDER BY sm.batch_id, sm.id
    ''', [sale['created_at'], sale['id']]);
    final movementsByBatch = <int, List<Map<String, Object?>>>{};
    for (final movement in movementRows) {
      final batchId = (movement['batch_id'] as num).toInt();
      movementsByBatch.putIfAbsent(batchId, () => <Map<String, Object?>>[])
          .add(Map<String, Object?>.from(movement));
    }
    final movementIndexes = <int, int>{};
    final items = <Map<String, dynamic>>[];
    final related = <Map<String, String>>[];
    final seenItemUuids = <String>{};
    final seenMovementUuids = <String>{};
    final seenBatchUuids = <String>{};
    for (final row in rows) {
      final productUuid = (row['product_uuid'] ?? '').toString();
      final batchUuid = (row['batch_uuid'] ?? '').toString();
      final itemUuid = (row['cloud_uuid'] ?? '').toString();
      final batchLocalId = (row['batch_id'] as num).toInt();
      final candidates = movementsByBatch[batchLocalId] ?? const [];
      var movementIndex = movementIndexes[batchLocalId];
      if (movementIndex == null) {
        // Several receipts can share the exact same SQLite timestamp. The
        // movement query contains every sale_out for this timestamp/batch,
        // so skip movements belonging to earlier receipts before matching
        // this sale's item. Sale and movement rows are inserted in the same
        // local transaction order; the stable local sale ID preserves that
        // order even when timestamps are identical.
        final priorRows = await db.rawQuery('''
          SELECT COUNT(*) AS prior_count
          FROM sale_items si
          JOIN sales s ON s.id = si.sale_id
          WHERE s.created_at = ?
            AND s.id < ?
            AND si.batch_id = ?
        ''', [sale['created_at'], sale['id'], batchLocalId]);
        movementIndex =
            (priorRows.first['prior_count'] as num?)?.toInt() ?? 0;
      }
      final movement = movementIndex < candidates.length
          ? candidates[movementIndex] : null;
      movementIndexes[batchLocalId] = movementIndex + 1;
      final movementUuid = (movement?['cloud_uuid'] ?? '').toString();
      final movementLocalId = (movement?['id'] as num?)?.toInt();
      final movementQty = (movement?['qty'] as num?)?.toDouble();
      final itemQty = (row['qty'] as num?)?.toDouble();
      final linkErrors = <String>[];
      if (productUuid.isEmpty) linkErrors.add('product_id');
      if (batchUuid.isEmpty) linkErrors.add('batch_id');
      if (itemUuid.isEmpty) linkErrors.add('id');
      if (movementUuid.isEmpty || movementLocalId == null) {
        linkErrors.add('movement_id');
      }
      if (movementQty == null || itemQty == null ||
          (movementQty != null && itemQty != null &&
           (movementQty - itemQty).abs() > 0.0005)) {
        linkErrors.add('movement_qty_link');
      }
      if (itemUuid.isNotEmpty && !seenItemUuids.add(itemUuid)) {
        linkErrors.add('duplicate_id');
      }
      if (movementUuid.isNotEmpty && !seenMovementUuids.add(movementUuid)) {
        linkErrors.add('duplicate_movement_id');
      }
      if (batchUuid.isNotEmpty && !seenBatchUuids.add(batchUuid)) {
        linkErrors.add('duplicate_batch_id');
      }
      if (linkErrors.isNotEmpty) {
        throw StateError(
          'invalid_sale_item_local_validation: item_uuid=$itemUuid, '
          'invalid_fields=${linkErrors.join(',')}. Receipt ကို မပို့သေးပါ',
        );
      }

      // b.qty is the batch's current quantity, not the quantity immediately
      // after this historical sale. Reverse all later stock movements to
      // reconstruct the sale-time snapshot expected by record_pharmacy_sale.
      final snapshotRows = await db.rawQuery('''
        SELECT
          b.qty + COALESCE(SUM(CASE sm.kind
            WHEN 'sale_out' THEN sm.qty
            WHEN 'stock_adjustment_out' THEN sm.qty
            WHEN 'purchase_in' THEN -sm.qty
            WHEN 'stock_adjustment_in' THEN -sm.qty
            ELSE 0
          END), 0) AS remaining_qty,
          COALESCE(SUM(CASE WHEN sm.kind NOT IN (
            'sale_out', 'stock_adjustment_out',
            'purchase_in', 'stock_adjustment_in'
          ) THEN 1 ELSE 0 END), 0) AS unsupported_count
        FROM batches b
        LEFT JOIN stock_movements sm
          ON sm.batch_id = b.id AND sm.id > ?
        WHERE b.id = ?
        GROUP BY b.id, b.qty
      ''', [movementLocalId, batchLocalId]);
      if (snapshotRows.isEmpty ||
          ((snapshotRows.first['unsupported_count'] as num?)?.toInt() ?? 0) > 0 ||
          snapshotRows.first['remaining_qty'] == null) {
        throw StateError('Sale အချိန် Stock Snapshot ကို movement history မှ ပြန်တွက်မရပါ။ Sync ကို ရပ်ထားပါ');
      }
      final saleRemainingQty = snapshotRows.first['remaining_qty'];
      final unitPrice = (row['unit_price'] as num?)?.toDouble();
      final unitCost = (row['unit_cost'] as num?)?.toDouble();
      final remainingQty = (saleRemainingQty as num?)?.toDouble();
      final itemQuantity = (row['qty'] as num?)?.toDouble();
      final invalidFields = <String>[];
      if (unitPrice == null || !unitPrice.isFinite || unitPrice < 0) {
        invalidFields.add('unit_price');
      }
      if (unitCost == null || !unitCost.isFinite || unitCost < 0) {
        invalidFields.add('unit_cost');
      }
      if (remainingQty == null || !remainingQty.isFinite || remainingQty < 0) {
        invalidFields.add('remaining_qty');
      }
      if (itemQuantity == null || !itemQuantity.isFinite || itemQuantity <= 0) {
        invalidFields.add('qty');
      }
      if (invalidFields.isNotEmpty) {
        throw StateError(
          'invalid_sale_item_local_validation: item_uuid=$itemUuid, '
          'invalid_fields=${invalidFields.join(',')}. Receipt ကို မပို့သေးပါ',
        );
      }
      items.add({
        'id': itemUuid, 'movement_id': movementUuid,
        'movement_created_at': _toUtcIso8601(movement?['created_at']),
        'product_id': productUuid, 'batch_id': batchUuid,
        'qty': row['qty'], 'unit_price': row['unit_price'],
        'unit_cost': row['unit_cost'], 'remaining_qty': saleRemainingQty,
      });
      related.add({'table': 'sale_items', 'uuid': itemUuid});
      related.add({'table': 'stock_movements', 'uuid': movementUuid});
      related.add({'table': 'batches', 'uuid': batchUuid});
    }
    final response = await client.rpc('record_pharmacy_sale', params: {
      'p_operation_id': saleUuid, 'p_pharmacy_id': pharmacyId,
      'p_device_id': deviceId,
      'p_sale': {
        'id': saleUuid, 'receipt_number': sale['receipt_number'],
        'created_at': _toUtcIso8601(sale['created_at']), 'total': sale['total'],
        'profit': sale['profit'] ?? 0,
      },
      'p_items': items,
    });
    final result = Map<String, dynamic>.from(response as Map);
    if (result['status'] == 'accepted') {
      related.add({'table': 'sales', 'uuid': saleUuid});
      await _markTransactionRowsSynced(db, related);
      // Keep the conflict history, but mark this sale conflict resolved only
      // after the same sale UUID has been accepted by the Cloud transaction.
      await db.update(
        'sync_conflicts',
        {'resolved_at': DateTime.now().toUtc().toIso8601String()},
        where: "entity_type = ? AND entity_uuid = ? AND resolved_at IS NULL",
        whereArgs: ['sales', saleUuid],
      );
    }
    return result;
  }

  Future<Map<String, dynamic>> _syncPurchase(
    SupabaseClient client, dynamic db, String pharmacyId, String deviceId,
    String purchaseUuid,
  ) async {
    final headers = await db.query('purchase_headers',
        where: 'cloud_uuid = ?', whereArgs: [purchaseUuid], limit: 1);
    if (headers.isEmpty) throw StateError('Local Purchase မတွေ့ပါ');
    final purchase = headers.first;
    final rows = await db.rawQuery('''
      SELECT pi.*, p.cloud_uuid AS product_uuid, b.cloud_uuid AS batch_uuid,
        b.qty AS remaining_qty, b.selling_price, b.expiry_date,
        b.supplier AS batch_supplier, b.source_key,
        (SELECT sm.cloud_uuid FROM stock_movements sm
          WHERE sm.batch_id = b.id AND sm.kind = 'purchase_in'
          ORDER BY sm.id LIMIT 1) AS movement_uuid,
        (SELECT sm.created_at FROM stock_movements sm
          WHERE sm.batch_id = b.id AND sm.kind = 'purchase_in'
          ORDER BY sm.id LIMIT 1) AS movement_created_at
      FROM purchase_items pi
      JOIN products p ON p.id = pi.product_id
      JOIN batches b ON b.id = pi.batch_id
      WHERE pi.purchase_id = ? ORDER BY pi.id
    ''', [purchase['id']]);
    if (rows.isEmpty) throw StateError('Purchase Item မရှိပါ');
    final supplierName = (purchase['supplier'] ?? '').toString().trim();
    String? supplierUuid;
    if (supplierName.isNotEmpty) {
      final suppliers = await db.query('suppliers', columns: ['cloud_uuid'],
          where: 'LOWER(TRIM(name)) = LOWER(?)',
          whereArgs: [supplierName], limit: 1);
      if (suppliers.isNotEmpty) {
        final value = (suppliers.first['cloud_uuid'] ?? '').toString();
        if (value.isNotEmpty) supplierUuid = value;
      }
      if (supplierUuid == null) {
        throw StateError('Purchase Supplier UUID မတွေ့ပါ: $supplierName');
      }
    }
    final items = <Map<String, dynamic>>[];
    final related = <Map<String, String>>[];
    for (final row in rows) {
      final productUuid = (row['product_uuid'] ?? '').toString();
      final batchUuid = (row['batch_uuid'] ?? '').toString();
      final itemUuid = (row['cloud_uuid'] ?? '').toString();
      final movementUuid = (row['movement_uuid'] ?? '').toString();
      if (productUuid.isEmpty || batchUuid.isEmpty || itemUuid.isEmpty ||
          movementUuid.isEmpty || row['remaining_qty'] == null) {
        throw StateError('Purchase Item တွင် Product/Batch/Item/Movement UUID သို့မဟုတ် လက်ကျန် မပြည့်စုံပါ');
      }
      final itemSupplier = (row['batch_supplier'] ?? supplierName).toString().trim();
      items.add({
        'id': itemUuid, 'movement_id': movementUuid,
        'movement_created_at': _toUtcIso8601(row['movement_created_at']),
        'product_id': productUuid, 'batch_id': batchUuid,
        'qty': row['qty'], 'cost': row['cost'],
        'selling_price': row['selling_price'],
        'expiry_date': row['expiry_date'],
        'supplier_id': supplierUuid, 'supplier_name': itemSupplier,
        'source_key': row['source_key'],
        'remaining_qty': row['remaining_qty'],
      });
      related.add({'table': 'purchase_items', 'uuid': itemUuid});
      related.add({'table': 'stock_movements', 'uuid': movementUuid});
      related.add({'table': 'batches', 'uuid': batchUuid});
    }
    final response = await client.rpc('record_pharmacy_purchase', params: {
      'p_operation_id': purchaseUuid, 'p_pharmacy_id': pharmacyId,
      'p_device_id': deviceId,
      'p_purchase': {
        'id': purchaseUuid, 'created_at': _toUtcIso8601(purchase['created_at']),
        'total': purchase['total'], 'supplier_id': supplierUuid,
        'supplier_name': supplierName,
      },
      'p_items': items,
    });
    final result = Map<String, dynamic>.from(response as Map);
    if (result['status'] == 'accepted') {
      related.add({'table': 'purchase_headers', 'uuid': purchaseUuid});
      await _markTransactionRowsSynced(db, related);
    }
    return result;
  }

  Future<Map<String, dynamic>> _syncStockAdjustment(
    SupabaseClient client, dynamic db, String pharmacyId, String deviceId,
    String adjustmentUuid, String operationUuid,
  ) async {
    final rows = await db.query('stock_adjustments',
        where: 'cloud_uuid = ?', whereArgs: [adjustmentUuid], limit: 1);
    if (rows.isEmpty) throw StateError('Local Stock Adjustment မတွေ့ပါ');
    final adjustment = rows.first;
    final productRows = await db.query('products',
        columns: ['cloud_uuid'], where: 'id = ?',
        whereArgs: [adjustment['product_id']], limit: 1);
    final productUuid = productRows.isEmpty
        ? '' : (productRows.first['cloud_uuid'] ?? '').toString();
    if (productUuid.isEmpty) throw StateError('Adjustment Product UUID မရှိပါ');

    final movementRows = await db.query('stock_movements',
        where: 'adjustment_id = ? AND product_id = ? AND kind IN (?, ?)',
        whereArgs: [adjustment['id'], adjustment['product_id'],
          'stock_adjustment_in', 'stock_adjustment_out'],
        orderBy: 'id ASC');
    // The stored system_qty is the correct event-time value, but later
    // sales, purchases, and adjustments may have changed today's batch totals.
    // Rewind every product movement from this adjustment onward to recover
    // the product-wide quantity immediately before this adjustment.
    var systemQty = (adjustment['system_qty'] as num?)?.toDouble();
    if (systemQty == null || !systemQty.isFinite || systemQty < 0) {
      throw StateError('Adjustment မူလ System Qty မမှန်ပါ');
    }
    if (movementRows.isNotEmpty) {
      final firstMovementId = (movementRows.first['id'] as num?)?.toInt();
      if (firstMovementId == null) {
        throw StateError('Adjustment Movement ID မမှန်ပါ');
      }
      final productSnapshotRows = await db.rawQuery('''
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
          END), 0) AS adjustment_system_qty,
          COALESCE(SUM(CASE WHEN sm.kind NOT IN (
            'sale_out', 'stock_adjustment_out',
            'purchase_in', 'stock_adjustment_in'
          ) THEN 1 ELSE 0 END), 0) AS unsupported_count
        FROM stock_movements sm
        WHERE sm.product_id = ? AND sm.id >= ?
      ''', [adjustment['product_id'], adjustment['product_id'], firstMovementId]);
      if (productSnapshotRows.isEmpty ||
          ((productSnapshotRows.first['unsupported_count'] as num?)?.toInt() ?? 0) > 0 ||
          productSnapshotRows.first['adjustment_system_qty'] == null) {
        throw StateError('Adjustment အချိန် Product လက်ကျန်ကို Movement History မှ ပြန်တွက်မရပါ။ Sync ကို ရပ်ထားပါ');
      }
      systemQty = (productSnapshotRows.first['adjustment_system_qty'] as num).toDouble();
      if (!systemQty.isFinite || systemQty < 0) {
        throw StateError('Adjustment အချိန် Product System Qty မမှန်ပါ');
      }
    }
    final batchChanges = <String, Map<String, dynamic>>{};
    final movements = <Map<String, dynamic>>[];
    final related = <Map<String, String>>[];
    for (final movement in movementRows) {
      final movementUuid = (movement['cloud_uuid'] ?? '').toString();
      final batchId = movement['batch_id'];
      if (movementUuid.isEmpty || batchId == null) {
        throw StateError('Adjustment Movement UUID သို့မဟုတ် Batch ID မရှိပါ');
      }
      final batchRows = await db.query('batches',
          where: 'id = ?', whereArgs: [batchId], limit: 1);
      if (batchRows.isEmpty) throw StateError('Adjustment Batch မတွေ့ပါ');
      final batch = batchRows.first;
      final batchUuid = (batch['cloud_uuid'] ?? '').toString();
      if (batchUuid.isEmpty) throw StateError('Adjustment Batch UUID မရှိပါ');
      final kind = (movement['kind'] ?? '').toString();
      final qty = (movement['qty'] as num?)?.toDouble();
      final localQty = (batch['qty'] as num?)?.toDouble();
      final movementLocalId = (movement['id'] as num?)?.toInt();
      if (qty == null || qty <= 0 || localQty == null || localQty < 0 ||
          movementLocalId == null) {
        throw StateError('Adjustment Movement Qty မမှန်ပါ');
      }

      // The batch row contains today's quantity, which may include sales,
      // purchases, or later stock adjustments performed after this event.
      // Rewind later movements to reconstruct the quantity immediately after
      // this adjustment; never send a future stock snapshot with an older
      // adjustment operation.
      final snapshotRows = await db.rawQuery('''
        SELECT
          b.qty + COALESCE(SUM(CASE sm.kind
            WHEN 'sale_out' THEN sm.qty
            WHEN 'stock_adjustment_out' THEN sm.qty
            WHEN 'purchase_in' THEN -sm.qty
            WHEN 'stock_adjustment_in' THEN -sm.qty
            ELSE 0
          END), 0) AS adjustment_time_qty,
          COALESCE(SUM(CASE WHEN sm.kind NOT IN (
            'sale_out', 'stock_adjustment_out',
            'purchase_in', 'stock_adjustment_in'
          ) THEN 1 ELSE 0 END), 0) AS unsupported_count
        FROM batches b
        LEFT JOIN stock_movements sm
          ON sm.batch_id = b.id AND sm.id > ?
        WHERE b.id = ?
        GROUP BY b.id, b.qty
      ''', [movementLocalId, batchId]);
      if (snapshotRows.isEmpty ||
          ((snapshotRows.first['unsupported_count'] as num?)?.toInt() ?? 0) > 0 ||
          snapshotRows.first['adjustment_time_qty'] == null) {
        throw StateError('Adjustment အချိန် Batch လက်ကျန်ကို Movement History မှ ပြန်တွက်မရပါ။ Sync ကို ရပ်ထားပါ');
      }
      final adjustmentTimeQty =
          (snapshotRows.first['adjustment_time_qty'] as num).toDouble();
      if (!adjustmentTimeQty.isFinite || adjustmentTimeQty < 0) {
        throw StateError('Adjustment အချိန် Batch လက်ကျန် မမှန်ပါ');
      }

      // An inbound adjustment can either create a genuinely new batch
      // (the original stock-count flow) or increase an existing batch
      // (supplier batch editing). Ask Cloud which case applies so the RPC
      // inserts only new batches and compare-and-sets existing ones.
      final cloudBatch = await client
          .from('batches')
          .select('id')
          .eq('id', batchUuid)
          .eq('pharmacy_id', pharmacyId)
          .maybeSingle();
      final existsInCloud = cloudBatch != null;
      double? expectedQty;
      if (existsInCloud) {
        expectedQty = kind == 'stock_adjustment_in'
            ? adjustmentTimeQty - qty
            : adjustmentTimeQty + qty;
        if (expectedQty < 0) {
          throw StateError(
            'Cloud Batch မူလအရေအတွက် မမှန်ပါ'
            ' [adjustment=$adjustmentUuid, batch=$batchUuid, kind=$kind, '
            'movement_id=$movementLocalId, event_time_qty=$adjustmentTimeQty, '
            'adjustment_qty=$qty, calculated_original_qty=$expectedQty]. '
            'Movement History ကို စစ်ဆေးရန်လိုသည်။',
          );
        }
      } else if (kind == 'stock_adjustment_out') {
        throw StateError('လျော့ချမည့် Cloud Batch မတွေ့ပါ');
      }

      batchChanges.putIfAbsent(batchUuid, () => {
        'id': batchUuid,
        'new_qty': adjustmentTimeQty,
        'expected_qty': expectedQty,
        'buying_cost': batch['buying_cost'] ?? 0,
        'selling_price': batch['selling_price'] ?? 0,
        'expiry_date': batch['expiry_date'],
        'supplier_name': batch['supplier'],
        'source_key': batch['source_key'],
      });
      movements.add({
        'id': movementUuid, 'batch_id': batchUuid, 'kind': kind,
        'qty': qty, 'created_at': movement['created_at'],
      });
      related.add({'table': 'stock_movements', 'uuid': movementUuid});
      related.add({'table': 'batches', 'uuid': batchUuid});
    }

    final response = await client.rpc('record_pharmacy_stock_adjustment', params: {
      'p_operation_id': operationUuid,
      'p_pharmacy_id': pharmacyId,
      'p_device_id': deviceId,
      'p_adjustment': {
        'id': adjustmentUuid, 'product_id': productUuid,
        'system_qty': systemQty,
        'counted_qty': adjustment['counted_qty'],
        'difference': adjustment['difference'],
        'reason': adjustment['reason'],
        'created_at': adjustment['created_at'],
      },
      'p_batches': batchChanges.values.toList(),
      'p_movements': movements,
    });
    final result = Map<String, dynamic>.from(response as Map);
    if (result['status'] == 'accepted') {
      related.add({'table': 'stock_adjustments', 'uuid': adjustmentUuid});
      await _markTransactionRowsSynced(db, related);
    }
    return result;
  }

  Future<void> _markTransactionRowsSynced(
    dynamic db, List<Map<String, String>> rows,
  ) async {
    await db.transaction((txn) async {
      for (final row in rows) {
        await txn.update(row['table']!, {'sync_status': 'synced'},
            where: 'cloud_uuid = ?', whereArgs: [row['uuid']]);
        await txn.update('sync_outbox', {
          'status': 'synced', 'last_error': null,
        }, where: 'entity_type = ? AND entity_uuid = ?',
            whereArgs: [row['table'], row['uuid']]);
      }
    });
  }

  /// Prevents later stock operations from being replayed against a Cloud
  /// snapshot that is missing an earlier local operation for the same product.
  /// Operation UUIDs and payloads are never changed by this gate.
  Future<bool> _hasEarlierUnresolvedStockOperation(
    dynamic db, String entityType, String entityUuid, int outboxId,
  ) async {
    final productRows = switch (entityType) {
      'sales' => await db.rawQuery('''
        SELECT DISTINCT product_id FROM sale_items
        WHERE sale_id = (SELECT id FROM sales WHERE cloud_uuid = ? LIMIT 1)
      ''', [entityUuid]),
      'purchase_headers' => await db.rawQuery('''
        SELECT DISTINCT product_id FROM purchase_items
        WHERE purchase_id = (SELECT id FROM purchase_headers WHERE cloud_uuid = ? LIMIT 1)
      ''', [entityUuid]),
      'stock_adjustments' => await db.query(
        'stock_adjustments', columns: ['product_id'],
        where: 'cloud_uuid = ?', whereArgs: [entityUuid], limit: 1),
      _ => <Map<String, Object?>>[],
    };
    final productIds = productRows
        .map((row) => (row['product_id'] as num?)?.toInt())
        .whereType<int>().toSet();
    if (productIds.isEmpty) return false;

    final placeholders = List.filled(productIds.length, '?').join(',');
    final ids = productIds.toList();
    final rows = await db.rawQuery('''
      SELECT 1
      FROM sync_outbox pending
      WHERE pending.id < ?
        AND pending.status IN ('pending', 'failed', 'conflict', 'in_progress')
        AND (
          (pending.entity_type = 'sales' AND EXISTS (
            SELECT 1 FROM sales s JOIN sale_items si ON si.sale_id = s.id
            WHERE s.cloud_uuid = pending.entity_uuid
              AND si.product_id IN ($placeholders)
          ))
          OR
          (pending.entity_type = 'purchase_headers' AND EXISTS (
            SELECT 1 FROM purchase_headers ph
            JOIN purchase_items pi ON pi.purchase_id = ph.id
            WHERE ph.cloud_uuid = pending.entity_uuid
              AND pi.product_id IN ($placeholders)
          ))
          OR
          (pending.entity_type = 'stock_adjustments' AND EXISTS (
            SELECT 1 FROM stock_adjustments a
            WHERE a.cloud_uuid = pending.entity_uuid
              AND a.product_id IN ($placeholders)
          ))
        )
      LIMIT 1
    ''', [outboxId, ...ids, ...ids, ...ids]);
    return rows.isNotEmpty;
  }

  /// A purchase creates its batch through record_pharmacy_purchase. Its
  /// metadata outbox row is deliberately queued earlier, so it must wait for
  /// that purchase operation instead of being sent as if the batch existed.
  Future<bool> _hasUnresolvedPurchaseForBatch(dynamic db, int batchId) async {
    final rows = await db.rawQuery('''
      SELECT 1
      FROM purchase_items pi
      JOIN purchase_headers ph ON ph.id = pi.purchase_id
      JOIN sync_outbox pending
        ON pending.entity_type = 'purchase_headers'
       AND pending.entity_uuid = ph.cloud_uuid
      WHERE pi.batch_id = ?
        AND pending.status IN ('pending', 'failed', 'conflict', 'in_progress')
      LIMIT 1
    ''', [batchId]);
    return rows.isNotEmpty;
  }

  Future<void> _recordOutboxConflict(
    dynamic db,
    Map<String, Object?> entry,
    Map<String, dynamic> serverResult,
  ) async {
    final operationUuid = (entry['operation_uuid'] ?? '').toString();
    final entityType = (entry['entity_type'] ?? '').toString();
    final entityUuid = (entry['entity_uuid'] ?? '').toString();
    await db.insert('sync_conflicts', {
      'operation_uuid': operationUuid,
      'entity_type': entityType,
      'entity_uuid': entityUuid,
      'local_payload': entry['payload']?.toString() ?? '{}',
      'server_payload': jsonEncode(serverResult),
      'reason': (serverResult['reason'] ?? serverResult['status'] ?? 'Cloud rejected operation').toString(),
      'created_at': DateTime.now().toUtc().toIso8601String(),
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
  }

  Future<Map<String, dynamic>> syncPending({int limit = 50}) async {
    if (_running) {
      return {'status': 'busy', 'sent': 0, 'failed': 0, 'deferred': 0};
    }
    _running = true;
    var sent = 0;
    var failed = 0;
    var deferred = 0;
    var busy = 0;
    try {
      final client = Supabase.instance.client;
      final user = client.auth.currentUser;
      if (user == null) {
        throw StateError('Cloud အကောင့် Login ဝင်ထားရန် လိုအပ်သည်');
      }

      final db = await DatabaseHelper.instance.database;
      final stateRows = await db.query(
        'sync_state',
        where: 'key IN (?, ?, ?)',
        whereArgs: ['pharmacy_id', 'device_uuid', 'cloud_enabled'],
      );
      final state = <String, String>{};
      for (final row in stateRows) {
        state[row['key'].toString()] = (row['value'] ?? '').toString();
      }
      final pharmacyId = state['pharmacy_id'] ?? '';
      final deviceId = state['device_uuid'] ?? '';
      if (pharmacyId.isEmpty || deviceId.isEmpty) {
        throw StateError('Pharmacy ID သို့မဟုတ် Device ID မပြည့်စုံပါ');
      }

      final device = await client.from('devices').select('id')
          .eq('id', deviceId).eq('pharmacy_id', pharmacyId)
          .eq('user_id', user.id).maybeSingle();
      if (device == null) {
        throw StateError('ဒီဖုန်း၏ Cloud Device မှတ်ပုံတင်မှု မတွေ့ပါ');
      }

      // Recover rows left in progress by an app close/restart. Operation UUIDs
      // remain unchanged, so a replay is safe for idempotent destinations.
      await db.update(
        'sync_outbox',
        {'status': 'pending', 'last_error': 'Recovered after interrupted sync'},
        where: "status = 'in_progress'",
      );

      // A stock snapshot conflict is retryable after the client reconstructs
      // the sale-time quantity. Requeue only these sales; leave every other
      // conflict untouched. The entity UUID (sale UUID) and operation identity
      // are preserved, allowing record_pharmacy_sale to re-evaluate its
      // existing stock_snapshot_mismatch operation safely.
      final retryableSales = await db.query(
        'sync_outbox',
        columns: ['id', 'last_error'],
        where: "entity_type = ? AND status = ?",
        whereArgs: ['sales', 'conflict'],
      );
      for (final conflict in retryableSales) {
        final rawError = (conflict['last_error'] ?? '').toString();
        try {
          final decoded = jsonDecode(rawError);
          if (decoded is Map &&
              decoded['reason'] == 'stock_snapshot_mismatch') {
            await db.update(
              'sync_outbox',
              {'status': 'pending', 'last_error': null},
              where: "id = ? AND status = 'conflict'",
              whereArgs: [conflict['id']],
            );
          }
        } on FormatException {
          // Unknown or malformed conflict payloads must remain untouched.
        }
      }

      // Batch metadata can be queued before the purchase/adjustment RPC
      // creates that batch in Cloud. Retry only this known ordering conflict;
      // keep the local conflict-history row for audit and resolve it only
      // after the same metadata operation is accepted.
      final retryableBatches = await db.query(
        'sync_outbox',
        columns: ['id', 'last_error'],
        where: "entity_type = ? AND status = ?",
        whereArgs: ['batches', 'conflict'],
      );
      for (final conflict in retryableBatches) {
        final rawError = (conflict['last_error'] ?? '').toString();
        try {
          final decoded = jsonDecode(rawError);
          if (decoded is Map &&
              decoded['reason'] == 'batch_not_found_or_deleted') {
            await db.update(
              'sync_outbox',
              {'status': 'pending', 'last_error': null},
              where: "id = ? AND status = 'conflict'",
              whereArgs: [conflict['id']],
            );
          }
        } on FormatException {
          // Unknown or malformed conflict payloads must remain untouched.
        }
      }

      // Recheck a legacy sale rejected by the RPC's pre-commit item validator.
      // invalid_sale_item is raised before any sale/stock rows are written, so
      // replaying the same operation UUID is safe. Current client-side
      // validation will now report the exact invalid field if it is still bad.
      final retryableInvalidSales = await db.query(
        'sync_outbox',
        columns: ['id', 'last_error', 'attempts'],
        where: "entity_type = ? AND status = ? AND attempts < 5 AND last_error LIKE ?",
        whereArgs: ['sales', 'failed', '%invalid_sale_item%'],
      );
      for (final failedSale in retryableInvalidSales) {
        await db.update(
          'sync_outbox',
          {
            'status': 'pending',
            'attempts': 4,
            'last_error': 'Rechecking invalid_sale_item with current local validation',
          },
          where: "id = ? AND status = 'failed'",
          whereArgs: [failedSale['id']],
        );
      }

      // A 504 may have happened after the RPC committed but before the client
      // received its response. The server checks operation_id first, so the
      // same UUID can safely retrieve the accepted result without double stock.
      final retryableAdjustmentTimeouts = await db.query(
        'sync_outbox',
        columns: ['id', 'last_error', 'attempts'],
        where: "entity_type = ? AND status = ? AND attempts < 5 AND " 
            "(last_error LIKE ? OR last_error LIKE ?)",
        whereArgs: [
          'stock_adjustments', 'failed',
          '%upstream request timeout%', '%Gateway Timeout%',
        ],
      );
      for (final failedAdjustment in retryableAdjustmentTimeouts) {
        await db.update(
          'sync_outbox',
          {
            'status': 'pending',
            'attempts': 4,
            'last_error': 'Retrying same idempotent stock-adjustment operation after 504',
          },
          where: "id = ? AND status = 'failed'",
          whereArgs: [failedAdjustment['id']],
        );
      }

      // Process the complete eligible queue in bounded pages. Advancing by
      // the immutable local outbox ID prevents deferred rows from being
      // selected repeatedly and avoids silently leaving rows beyond page 1.
      var lastOutboxId = 0;
      var checked = 0;
      final pageLimit = limit < 1 ? 1 : limit;
      while (true) {
        final queue = await db.query(
          'sync_outbox',
          where: "id > ? AND status IN ('pending','failed') AND attempts < 5",
          whereArgs: [lastOutboxId],
          orderBy: 'id ASC',
          limit: pageLimit,
        );
        if (queue.isEmpty) break;

        for (final entry in queue) {
          final table = (entry['entity_type'] ?? '').toString();
          final outboxId = (entry['id'] as num).toInt();
          lastOutboxId = outboxId;
          checked++;
        final operation = (entry['operation'] ?? 'upsert').toString();
        if (operation == 'delete') {
          if (!_directTables.contains(table)) {
            deferred++;
            continue;
          }
          await db.update('sync_outbox', {'status': 'in_progress'},
              where: 'id = ?', whereArgs: [outboxId]);
          try {
            final decoded = jsonDecode(entry['payload'].toString());
            if (decoded is! Map) {
              throw const FormatException('Delete outbox payload ပုံစံ မမှန်ပါ');
            }
            final row = Map<String, dynamic>.from(decoded);
            final cloudId = (row['cloud_uuid'] ?? entry['entity_uuid'] ?? '').toString();
            if (cloudId.isEmpty) throw StateError('Delete Cloud UUID မရှိပါ');

            if (table == 'product_barcodes') {
              await client.from('product_barcodes').delete()
                  .eq('id', cloudId).eq('pharmacy_id', pharmacyId);
            } else if (table == 'suppliers') {
              // The deployed suppliers table has no deleted_at column.
              // Hard-delete only when no Cloud stock/purchase record still
              // references this supplier; otherwise retain the queue as failed.
              final supplierName = (row['name'] ?? '').toString().trim();
              final batchIdRefs = await client.from('batches').select('id')
                  .eq('pharmacy_id', pharmacyId).eq('supplier_id', cloudId).limit(1);
              var batchNameReferenced = false;
              if (supplierName.isNotEmpty) {
                final refs = await client.from('batches').select('id')
                    .eq('pharmacy_id', pharmacyId)
                    .eq('supplier_name_snapshot', supplierName).limit(1);
                batchNameReferenced = refs.isNotEmpty;
              }
              final purchaseIdRefs = await client.from('purchase_headers').select('id')
                  .eq('pharmacy_id', pharmacyId).eq('supplier_id', cloudId).limit(1);
              var purchaseNameReferenced = false;
              if (supplierName.isNotEmpty) {
                final refs = await client.from('purchase_headers').select('id')
                    .eq('pharmacy_id', pharmacyId)
                    .eq('supplier_name_snapshot', supplierName).limit(1);
                purchaseNameReferenced = refs.isNotEmpty;
              }
              if (batchIdRefs.isNotEmpty || batchNameReferenced ||
                  purchaseIdRefs.isNotEmpty || purchaseNameReferenced) {
                throw StateError('Cloud မှာ ဒီ Supplier ကို အသုံးပြုထားသော ဝယ်ယူမှု/Stock မှတ်တမ်းရှိနေသေးသည်။');
              }
              await client.from('suppliers').delete()
                  .eq('id', cloudId).eq('pharmacy_id', pharmacyId);
            } else {
              final deletedAt = (row['deleted_at'] ?? DateTime.now().toUtc().toIso8601String()).toString();
              await client.from(table).update({
                'deleted_at': deletedAt,
                'updated_at': row['sync_updated_at'] ?? deletedAt,
              }).eq('id', cloudId).eq('pharmacy_id', pharmacyId);
            }
            await db.transaction((txn) async {
              await txn.update('sync_outbox', {
                'status': 'synced', 'last_error': null,
              }, where: 'id = ?', whereArgs: [outboxId]);
              await txn.update(table, {'sync_status': 'synced'},
                  where: 'cloud_uuid = ?', whereArgs: [cloudId]);
            });
            sent++;
          } catch (e) {
            failed++;
            await db.update('sync_outbox', {
              'status': 'failed',
              'attempts': (entry['attempts'] as num? ?? 0).toInt() + 1,
              'last_error': e.toString(),
            }, where: 'id = ?', whereArgs: [outboxId]);
          }
          continue;
        }
        if (operation != 'upsert') {
          deferred++;
          continue;
        }
        if (table == 'stock_adjustments') {
          if (await _hasEarlierUnresolvedStockOperation(
              db, table, entry['entity_uuid'].toString(), outboxId)) {
            deferred++;
            continue;
          }
          await db.update('sync_outbox', {'status': 'in_progress'},
              where: 'id = ?', whereArgs: [outboxId]);
          try {
            final result = await _syncStockAdjustment(
              client, db, pharmacyId, deviceId,
              entry['entity_uuid'].toString(),
              entry['operation_uuid'].toString(),
            );
            if (result['status'] == 'accepted') {
              sent++;
            } else if (result['status'] == 'busy') {
              // Another device is currently processing this same operation.
              // Leave it retryable; lock contention is not a data conflict.
              busy++;
              await db.update('sync_outbox', {
                'status': 'pending',
                'last_error': null,
              }, where: 'id = ?', whereArgs: [outboxId]);
            } else {
              failed++;
              await db.update('sync_outbox', {
                'status': 'conflict', 'last_error': jsonEncode(result),
              }, where: 'id = ?', whereArgs: [outboxId]);
              await _recordOutboxConflict(db, Map<String, Object?>.from(entry), result);
            }
          } catch (e) {
            failed++;
            await db.update('sync_outbox', {
              'status': 'failed',
              'attempts': (entry['attempts'] as num? ?? 0).toInt() + 1,
              'last_error': e.toString(),
            }, where: 'id = ?', whereArgs: [outboxId]);
          }
          continue;
        }
        if (table == 'sales' || table == 'purchase_headers') {
          if (await _hasEarlierUnresolvedStockOperation(
              db, table, entry['entity_uuid'].toString(), outboxId)) {
            deferred++;
            continue;
          }
          await db.update('sync_outbox', {'status': 'in_progress'},
              where: 'id = ?', whereArgs: [outboxId]);
          try {
            final result = table == 'sales'
                ? await _syncSale(client, db, pharmacyId, deviceId,
                    entry['entity_uuid'].toString())
                : await _syncPurchase(client, db, pharmacyId, deviceId,
                    entry['entity_uuid'].toString());
            if (result['status'] == 'accepted') {
              sent++;
            } else {
              failed++;
              await db.update('sync_outbox', {
                'status': 'conflict',
                'last_error': jsonEncode(result),
              }, where: 'id = ?', whereArgs: [outboxId]);
              await _recordOutboxConflict(db, Map<String, Object?>.from(entry), result);
            }
          } catch (e) {
            failed++;
            await db.update('sync_outbox', {
              'status': 'failed',
              'attempts': (entry['attempts'] as num? ?? 0).toInt() + 1,
              'last_error': e.toString(),
            }, where: 'id = ?', whereArgs: [outboxId]);
          }
          continue;
        }
        if (table == 'batches') {
          final batchRows = await db.query('batches',
              columns: ['id'], where: 'cloud_uuid = ?',
              whereArgs: [entry['entity_uuid']], limit: 1);
          final localBatchId = batchRows.isEmpty
              ? null : (batchRows.first['id'] as num?)?.toInt();
          if (localBatchId != null &&
              await _hasUnresolvedPurchaseForBatch(db, localBatchId)) {
            deferred++;
            continue;
          }
          // Batch outbox entries are price-change events, not initial stock
          // snapshots. Do not dispatch them until the atomic catalogue seed
          // has established every Cloud batch and its baseline quantity.
          final seedState = await db.query('sync_state',
              columns: ['value'], where: 'key = ?',
              whereArgs: ['catalogue_seed_completed_at'], limit: 1);
          if (seedState.isEmpty ||
              (seedState.first['value'] ?? '').toString().isEmpty) {
            deferred++;
            continue;
          }
          await db.update('sync_outbox', {'status': 'in_progress'},
              where: 'id = ?', whereArgs: [outboxId]);
          try {
            final decoded = jsonDecode(entry['payload'].toString());
            if (decoded is! Map) {
              throw const FormatException('Batch outbox payload ပုံစံ မမှန်ပါ');
            }
            final row = Map<String, dynamic>.from(decoded);
            final cloudId = (row['cloud_uuid'] ?? entry['entity_uuid'] ?? '').toString();
            final buyingCost = (row['buying_cost'] as num?)?.toDouble();
            final sellingPrice = (row['selling_price'] as num?)?.toDouble();
            final expiryRaw = (row['expiry_date'] ?? '').toString().trim();
            final expiryDate = expiryRaw.isEmpty ? null : expiryRaw;
            if (cloudId.isEmpty ||
                buyingCost == null || !buyingCost.isFinite || buyingCost < 0 ||
                sellingPrice == null || !sellingPrice.isFinite || sellingPrice < 0) {
              throw StateError('Batch Cloud ID သို့မဟုတ် ဝယ်ဈေး/ရောင်းဈေး မမှန်ပါ');
            }
            final parsedExpiry = expiryDate == null ? null : DateTime.tryParse(expiryDate);
            final normalizedExpiry = parsedExpiry == null ? null :
                '${parsedExpiry.year.toString().padLeft(4, '0')}-'
                '${parsedExpiry.month.toString().padLeft(2, '0')}-'
                '${parsedExpiry.day.toString().padLeft(2, '0')}';
            if (expiryDate != null && normalizedExpiry != expiryDate) {
              throw StateError('Batch သက်တမ်းကုန်ရက် ပုံစံမမှန်ပါ');
            }
            final response = await client.rpc('update_pharmacy_batch_metadata', params: {
              'p_pharmacy_id': pharmacyId,
              'p_device_id': deviceId,
              'p_batch_id': cloudId,
              'p_buying_cost': buyingCost,
              'p_selling_price': sellingPrice,
              'p_expiry_date': expiryDate,
              'p_updated_at': _toUtcIso8601(row['sync_updated_at'] ?? row['created_at']),
            });
            final result = Map<String, dynamic>.from(response as Map);
            if (result['status'] != 'accepted') {
              if (result['reason'] == 'batch_not_found_or_deleted') {
                // A purchase/stock-adjustment operation later in this same
                // queue may create the batch. Defer this metadata update
                // instead of turning a temporary ordering condition into a
                // permanent conflict.
                deferred++;
                await db.update('sync_outbox', {
                  'status': 'pending', 'last_error': null,
                }, where: 'id = ?', whereArgs: [outboxId]);
              } else {
                failed++;
                await db.transaction((txn) async {
                  await txn.update('sync_outbox', {
                    'status': 'conflict', 'last_error': jsonEncode(result),
                  }, where: 'id = ?', whereArgs: [outboxId]);
                  await txn.insert('sync_conflicts', {
                    'operation_uuid': entry['operation_uuid'],
                    'entity_type': 'batches',
                    'entity_uuid': cloudId,
                    'local_payload': entry['payload'],
                    'server_payload': jsonEncode(result),
                    'reason': (result['reason'] ?? 'Batch selling price conflict').toString(),
                    'created_at': DateTime.now().toUtc().toIso8601String(),
                  }, conflictAlgorithm: ConflictAlgorithm.ignore);
                });
              }
            } else {
              await db.transaction((txn) async {
                await txn.update('sync_outbox', {
                  'status': 'synced', 'last_error': null,
                }, where: 'id = ?', whereArgs: [outboxId]);
                await txn.update('batches', {'sync_status': 'synced'},
                    where: 'cloud_uuid = ?', whereArgs: [cloudId]);
                await txn.update('sync_conflicts', {
                  'resolved_at': DateTime.now().toUtc().toIso8601String(),
                }, where: 'operation_uuid = ? AND resolved_at IS NULL',
                    whereArgs: [entry['operation_uuid']]);
              });
              sent++;
            }
          } catch (e) {
            failed++;
            await db.update('sync_outbox', {
              'status': 'failed',
              'attempts': (entry['attempts'] as num? ?? 0).toInt() + 1,
              'last_error': e.toString(),
            }, where: 'id = ?', whereArgs: [outboxId]);
          }
          continue;
        }
        if (!_directTables.contains(table)) {
          deferred++;
          continue;
        }
        await db.update('sync_outbox', {'status': 'in_progress'},
            where: 'id = ?', whereArgs: [outboxId]);
        try {
          final decoded = jsonDecode(entry['payload'].toString());
          if (decoded is! Map) {
            throw const FormatException('Outbox payload ပုံစံ မမှန်ပါ');
          }
          final row = Map<String, dynamic>.from(decoded);
          final cloudId = (row['cloud_uuid'] ?? '').toString();
          if (cloudId.isEmpty) {
            throw StateError('Cloud UUID မရှိပါ');
          }

          final payload = <String, dynamic>{
            'id': cloudId,
            'pharmacy_id': pharmacyId,
          };
          if (table == 'suppliers') {
            final name = (row['name'] ?? '').toString().trim();
            if (name.isEmpty) throw StateError('Supplier အမည် မရှိပါ');
            payload.addAll({
              'name': name,
              'phone': row['phone'],
              'address': row['address'],
              'note': row['note'],
              if ((row['created_at'] ?? '').toString().trim().isNotEmpty)
                'created_at': row['created_at'],
              if ((row['sync_updated_at'] ?? row['created_at'] ?? '').toString().trim().isNotEmpty)
                'updated_at': row['sync_updated_at'] ?? row['created_at'],
              // Production suppliers schema has no deleted_at or version columns.
            });
          } else if (table == 'products') {
            final name = (row['name'] ?? '').toString().trim();
            final nameKey = (row['name_key'] ?? '').toString().trim();
            if (name.isEmpty || nameKey.isEmpty) {
              throw StateError('ဆေးအမည် သို့မဟုတ် Name Key မရှိပါ');
            }
            payload.addAll({
              'name': name,
              'name_key': nameKey,
              'barcode': row['barcode'],
              'min_stock': row['min_stock'] ?? 0,
              if ((row['created_at'] ?? '').toString().trim().isNotEmpty)
                'created_at': row['created_at'],
              if ((row['sync_updated_at'] ?? row['created_at'] ?? '').toString().trim().isNotEmpty)
                'updated_at': row['sync_updated_at'] ?? row['created_at'],
              'deleted_at': row['deleted_at'],
              'version': row['sync_version'] ?? 1,
            });
          } else if (table == 'batches') {
            final productId = (row['product_id'] as num?)?.toInt();
            if (productId == null) throw StateError('Batch Product ID မရှိပါ');
            final products = await db.query('products',
              columns: ['cloud_uuid'], where: 'id=?', whereArgs: [productId], limit: 1);
            final productUuid = (products.isEmpty ? null : products.first['cloud_uuid'])?.toString() ?? '';
            if (productUuid.isEmpty) throw StateError('Batch အတွက် Product Cloud ID မရှိပါ');
            final supplierName = (row['supplier'] ?? '').toString().trim();
            String? supplierUuid;
            if (supplierName.isNotEmpty) {
              final suppliers = await db.query('suppliers',
                columns: ['cloud_uuid'],
                where: "LOWER(TRIM(name))=LOWER(?) AND deleted_at IS NULL",
                whereArgs: [supplierName], limit: 1);
              if (suppliers.isNotEmpty) supplierUuid = suppliers.first['cloud_uuid']?.toString();
            }
            payload.addAll({
              'product_id': productUuid,
              'supplier_id': (supplierUuid == null || supplierUuid.isEmpty) ? null : supplierUuid,
              'supplier_name_snapshot': supplierName.isEmpty ? null : supplierName,
              'source_key': row['source_key'],
              'qty': row['qty'] ?? 0,
              'buying_cost': row['buying_cost'],
              'selling_price': row['selling_price'],
              'expiry_date': row['expiry_date'],
              'created_at': row['created_at'],
              'updated_at': row['sync_updated_at'] ?? row['created_at'],
              'deleted_at': row['deleted_at'],
              'version': row['sync_version'] ?? 1,
            });
          } else if (table == 'product_barcodes') {
            final productId = (row['product_id'] as num?)?.toInt();
            final barcode = (row['barcode'] ?? '').toString().trim();
            if (productId == null || barcode.isEmpty) {
              throw StateError('Product Barcode သို့မဟုတ် Product ID မရှိပါ');
            }
            final products = await db.query('products',
                columns: ['cloud_uuid'], where: 'id = ?',
                whereArgs: [productId], limit: 1);
            final productUuid = products.isEmpty
                ? '' : (products.first['cloud_uuid'] ?? '').toString();
            if (productUuid.isEmpty) {
              throw StateError('Barcode အတွက် Product Cloud ID မရှိပါ');
            }
            payload.addAll({
              'product_id': productUuid,
              'barcode': barcode,
              'kind': row['kind'] ?? 'manufacturer',
              'created_at': row['created_at'],
            });
          } else if (table == 'expenses') {
            final category = (row['category'] ?? '').toString().trim();
            final amount = (row['amount'] as num?)?.toDouble();
            if (category.isEmpty || amount == null || amount < 0) {
              throw StateError('Expense Category သို့မဟုတ် Amount မမှန်ပါ');
            }
            payload.addAll({
              'category': category,
              'amount': amount,
              'description': row['description'],
              // Expense timestamps are local wall time in SQLite; PostgreSQL
              // timestamptz must receive an explicit UTC instant.
              'created_at': _toUtcIso8601(row['created_at']),
              'updated_at': _toUtcIso8601(row['sync_updated_at'] ?? row['created_at']),
              'deleted_at': row['deleted_at'],
              'version': row['sync_version'] ?? 1,
            });
          }

          await client.from(table).upsert(payload, onConflict: 'id');
          await db.transaction((txn) async {
            await txn.update('sync_outbox', {
              'status': 'synced',
              'last_error': null,
            }, where: 'id = ?', whereArgs: [outboxId]);
            await txn.update(table, {
              'sync_status': 'synced',
            }, where: 'cloud_uuid = ?', whereArgs: [cloudId]);
          });
          sent++;
        } catch (e) {
          failed++;
          await db.update('sync_outbox', {
            'status': 'failed',
            'attempts': (entry['attempts'] as num? ?? 0).toInt() + 1,
            'last_error': e.toString(),
          }, where: 'id = ?', whereArgs: [outboxId]);
        }
        }
        if (queue.length < pageLimit) break;
      }

      return {
        'status': busy > 0 ? 'completed_with_issues' : 'completed',
        'sent': sent,
        'failed': failed,
        'deferred': deferred,
        'busy': busy,
        'checked': checked,
      };
    } finally {
      _running = false;
    }
  }
}

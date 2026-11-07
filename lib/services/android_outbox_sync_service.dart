import 'dart:convert';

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

  static const _directTables = <String>{'suppliers', 'products', 'expenses'};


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
    final items = <Map<String, dynamic>>[];
    final related = <Map<String, String>>[];
    for (final row in rows) {
      final productUuid = (row['product_uuid'] ?? '').toString();
      final batchUuid = (row['batch_uuid'] ?? '').toString();
      final itemUuid = (row['cloud_uuid'] ?? '').toString();
      if (productUuid.isEmpty || batchUuid.isEmpty || itemUuid.isEmpty) {
        throw StateError('Sale Item တွင် Product/Batch/Item UUID မပြည့်စုံပါ');
      }
      items.add({
        'id': itemUuid, 'product_id': productUuid, 'batch_id': batchUuid,
        'qty': row['qty'], 'unit_price': row['unit_price'],
        'unit_cost': row['unit_cost'],
      });
      related.add({'table': 'sale_items', 'uuid': itemUuid});
      related.add({'table': 'batches', 'uuid': batchUuid});
    }
    final response = await client.rpc('record_pharmacy_sale', params: {
      'p_operation_id': saleUuid, 'p_pharmacy_id': pharmacyId,
      'p_device_id': deviceId,
      'p_sale': {
        'id': saleUuid, 'receipt_number': sale['receipt_number'],
        'created_at': sale['created_at'], 'total': sale['total'],
        'profit': sale['profit'] ?? 0,
      },
      'p_items': items,
    });
    final result = Map<String, dynamic>.from(response as Map);
    if (result['status'] == 'accepted') {
      related.add({'table': 'sales', 'uuid': saleUuid});
      await _markTransactionRowsSynced(db, related);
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
        b.selling_price, b.expiry_date, b.supplier AS batch_supplier,
        b.source_key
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
      if (productUuid.isEmpty || batchUuid.isEmpty || itemUuid.isEmpty) {
        throw StateError('Purchase Item တွင် Product/Batch/Item UUID မပြည့်စုံပါ');
      }
      final itemSupplier = (row['batch_supplier'] ?? supplierName).toString().trim();
      items.add({
        'id': itemUuid, 'product_id': productUuid, 'batch_id': batchUuid,
        'qty': row['qty'], 'cost': row['cost'],
        'selling_price': row['selling_price'],
        'expiry_date': row['expiry_date'],
        'supplier_id': supplierUuid, 'supplier_name': itemSupplier,
        'source_key': row['source_key'],
      });
      related.add({'table': 'purchase_items', 'uuid': itemUuid});
      related.add({'table': 'batches', 'uuid': batchUuid});
    }
    final response = await client.rpc('record_pharmacy_purchase', params: {
      'p_operation_id': purchaseUuid, 'p_pharmacy_id': pharmacyId,
      'p_device_id': deviceId,
      'p_purchase': {
        'id': purchaseUuid, 'created_at': purchase['created_at'],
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

  Future<Map<String, dynamic>> syncPending({int limit = 50}) async {
    if (_running) {
      return {'status': 'busy', 'sent': 0, 'failed': 0, 'deferred': 0};
    }
    _running = true;
    var sent = 0;
    var failed = 0;
    var deferred = 0;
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

      final queue = await db.query(
        'sync_outbox',
        where: "status IN ('pending','failed') AND attempts < 5",
        orderBy: 'created_at ASC, id ASC',
        limit: limit,
      );

      for (final entry in queue) {
        final table = (entry['entity_type'] ?? '').toString();
        final outboxId = (entry['id'] as num).toInt();
        if ((entry['operation'] ?? 'upsert') != 'upsert') {
          deferred++;
          continue;
        }
        if (table == 'sales' || table == 'purchase_headers') {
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
              'created_at': row['created_at'],
              'updated_at': row['sync_updated_at'] ?? row['created_at'],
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
              'created_at': row['created_at'],
              'updated_at': row['sync_updated_at'] ?? row['created_at'],
              'deleted_at': row['deleted_at'],
              'version': row['sync_version'] ?? 1,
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
              'created_at': row['created_at'],
              'updated_at': row['sync_updated_at'] ?? row['created_at'],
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

      return {
        'status': 'completed',
        'sent': sent,
        'failed': failed,
        'deferred': deferred,
        'checked': queue.length,
      };
    } finally {
      _running = false;
    }
  }
}

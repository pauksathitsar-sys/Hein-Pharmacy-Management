import 'dart:convert';

import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../database/database_helper.dart';

/// Read-only Cloud -> Android catalogue pull.
///
/// This deliberately pulls only suppliers and products. Stock batches and
/// transaction ledgers are excluded until their conflict-safe merge rules are
/// implemented; in particular, this service never overwrites local quantities.
class AndroidCloudPullService {
  AndroidCloudPullService._();
  static final instance = AndroidCloudPullService._();
  bool _running = false;

  Future<Map<String, dynamic>> pullCatalogue({int pageSize = 200}) async {
    if (_running) {
      return {'status': 'busy', 'received': 0, 'updated': 0, 'conflicts': 0};
    }
    _running = true;
    var received = 0;
    var updated = 0;
    var conflicts = 0;
    try {
      final client = Supabase.instance.client;
      final user = client.auth.currentUser;
      if (user == null) {
        throw StateError('Cloud အကောင့် Login ဝင်ထားရန် လိုအပ်သည်');
      }

      final db = await DatabaseHelper.instance.database;
      final stateRows = await db.query(
        'sync_state',
        where: 'key IN (?, ?)',
        whereArgs: ['pharmacy_id', 'device_uuid'],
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

      for (final table in ['suppliers', 'products']) {
        var offset = 0;
        while (true) {
          final List<dynamic> rows = await client
              .from(table)
              .select(table == 'suppliers'
                  ? 'id,name,phone,address,note,created_at,updated_at'
                  : 'id,name,name_key,barcode,min_stock,created_at,updated_at,deleted_at,version')
              .eq('pharmacy_id', pharmacyId)
              .order('updated_at')
              .order('id')
              .range(offset, offset + pageSize - 1);

          for (final remoteValue in rows) {
            received++;
            final remote = Map<String, dynamic>.from(remoteValue as Map);
            final cloudId = (remote['id'] ?? '').toString();
            final name = (remote['name'] ?? '').toString().trim();
            final nameKey = (remote['name_key'] ?? '').toString().trim();
            if (cloudId.isEmpty || name.isEmpty ||
                (table == 'products' && nameKey.isEmpty)) {
              conflicts++;
              continue;
            }

            await db.transaction((txn) async {
              final localRows = await txn.query(
                table,
                where: 'cloud_uuid = ?',
                whereArgs: [cloudId],
                limit: 1,
              );
              final local = localRows.isEmpty ? null : localRows.first;
              final uniqueWhere = table == 'products' ? 'name_key = ?' : 'name = ?';
              final uniqueValue = table == 'products'
                  ? (remote['name_key'] ?? '').toString()
                  : name;
              final duplicateRows = await txn.query(
                table,
                where: uniqueWhere,
                whereArgs: [uniqueValue],
                limit: 1,
              );
              final duplicate = duplicateRows.isEmpty ? null : duplicateRows.first;

              final localSyncStatus = (local?['sync_status'] ?? 'local').toString();
              if (local != null && localSyncStatus != 'synced') {
                await _recordConflict(txn, table, cloudId, local, remote,
                    'Local data သည် $localSyncStatus အခြေအနေဖြစ်သောကြောင့် Cloud data ကို မအစားထိုးပါ');
                conflicts++;
                return;
              }
              if (local == null && duplicate != null) {
                await _recordConflict(txn, table, cloudId, duplicate, remote,
                    'တူညီသောအမည်/Name Key ဖြင့် Local မှတ်တမ်း ရှိနေသည်');
                conflicts++;
                return;
              }
              if (local != null && duplicate != null &&
                  duplicate['id'] != local['id']) {
                await _recordConflict(txn, table, cloudId, local, remote,
                    'Cloud UUID နှင့် Local အမည်ချင်း တိုက်ဆိုင်မှုရှိသည်');
                conflicts++;
                return;
              }

              final values = <String, Object?>{
                'name': name,
                'cloud_uuid': cloudId,
                'sync_version': (remote['version'] as num?)?.toInt() ?? 1,
                'sync_status': 'synced',
                'sync_updated_at': remote['updated_at']?.toString(),
              };
              if (table == 'suppliers') {
                values.addAll({
                  'phone': remote['phone'],
                  'address': remote['address'],
                  'note': remote['note'],
                  'created_at': remote['created_at']?.toString(),
                });
              } else {
                values.addAll({
                  'name_key': nameKey,
                  'barcode': remote['barcode'],
                  'min_stock': remote['min_stock'] ?? 0,
                  'deleted_at': remote['deleted_at']?.toString(),
                });
              }

              if (local == null) {
                await txn.insert(table, values,
                    conflictAlgorithm: ConflictAlgorithm.abort);
              } else {
                await txn.update(table, values,
                    where: 'id = ?', whereArgs: [local['id']]);
              }
              updated++;
            });
          }

          if (rows.length < pageSize) break;
          offset += pageSize;
        }
      }

      return {
        'status': 'completed',
        'received': received,
        'updated': updated,
        'conflicts': conflicts,
      };
    } finally {
      _running = false;
    }
  }


  /// Pull all currently supported Cloud -> Local datasets in dependency order.
  /// Catalogue is restored first so batch and ledger foreign keys can resolve.
  /// Each pull remains idempotent and applies its own conflict safeguards.
  Future<Map<String, dynamic>> pullAllAvailableData() async {
    final results = <String, Map<String, dynamic>>{};
    final errors = <String, String>{};
    Future<void> run(String key, Future<Map<String, dynamic>> Function() action) async {
      try {
        results[key] = await action();
      } catch (e) {
        errors[key] = e.toString();
      }
    }

    await run('catalogue', () => pullCatalogue());
    if (results['catalogue']?['status'] == 'busy') {
      return {'status': 'busy', 'results': results, 'errors': errors};
    }
    await run('batches', () => pullStockBatches());
    await run('sales', () => pullSales());
    await run('purchases', () => pullPurchases());
    await run('expenses', () => pullExpenses());
    await run('movements', () => pullStockMovements());
    await run('adjustments', () => pullStockAdjustments());

    final failed = errors.isNotEmpty ||
        results.values.any((value) => (value['conflicts'] as num? ?? 0) > 0);
    return {
      'status': failed ? 'completed_with_issues' : 'completed',
      'results': results,
      'errors': errors,
    };
  }

  /// Read-only Cloud -> Local expense pull. Never changes stock or ledgers.
  Future<Map<String, dynamic>> pullExpenses({int pageSize = 200}) async {
    final client = Supabase.instance.client;
    final user = client.auth.currentUser;
    if (user == null) throw StateError('Cloud အကောင့် Login ဝင်ထားရန် လိုအပ်သည်');
    final db = await DatabaseHelper.instance.database;
    final stateRows = await db.query('sync_state',
        where: 'key IN (?, ?)', whereArgs: ['pharmacy_id', 'device_uuid']);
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
    if (device == null) throw StateError('ဒီဖုန်း၏ Cloud Device မှတ်ပုံတင်မှု မတွေ့ပါ');

    var received = 0, inserted = 0, updated = 0, conflicts = 0;
    var offset = 0;
    while (true) {
      final List<dynamic> rows = await client.from('expenses')
          .select('id,category,amount,description,created_at,updated_at,deleted_at,version')
          .eq('pharmacy_id', pharmacyId).order('created_at').order('id')
          .range(offset, offset + pageSize - 1);
      for (final value in rows) {
        received++;
        final remote = Map<String, dynamic>.from(value as Map);
        final cloudId = (remote['id'] ?? '').toString();
        final category = (remote['category'] ?? '').toString().trim();
        final amount = (remote['amount'] as num?)?.toDouble();
        if (cloudId.isEmpty || category.isEmpty || amount == null || amount < 0) {
          conflicts++;
          continue;
        }
        await db.transaction((txn) async {
          final found = await txn.query('expenses',
              where: 'cloud_uuid = ?', whereArgs: [cloudId], limit: 1);
          final local = found.isEmpty ? null : found.first;
          if (local != null && (local['sync_status'] ?? 'local') != 'synced') {
            await _recordConflict(txn, 'expenses', cloudId, local, remote,
                'Local Expense သည် Sync မပြီးသေးသောကြောင့် Cloud data ကို မအစားထိုးပါ');
            conflicts++;
            return;
          }
          final values = <String, Object?>{
            'cloud_uuid': cloudId, 'category': category, 'amount': amount,
            'description': remote['description'],
            'created_at': remote['created_at']?.toString(),
            'deleted_at': remote['deleted_at']?.toString(),
            'sync_version': (remote['version'] as num?)?.toInt() ?? 1,
            'sync_status': 'synced',
            'sync_updated_at': remote['updated_at']?.toString(),
          };
          if (local == null) {
            await txn.insert('expenses', values,
                conflictAlgorithm: ConflictAlgorithm.abort);
            inserted++;
          } else {
            await txn.update('expenses', values,
                where: 'id = ?', whereArgs: [local['id']]);
            updated++;
          }
        });
      }
      if (rows.length < pageSize) break;
      offset += pageSize;
    }
    return {'status': 'completed', 'received': received,
      'inserted': inserted, 'updated': updated, 'conflicts': conflicts};
  }

  /// Pulls immutable stock-adjustment history only. It never changes batches,
  /// stock quantities, or applies the adjustment difference a second time.
  Future<Map<String, dynamic>> pullStockAdjustments({int pageSize = 200}) async {
    final client = Supabase.instance.client;
    final user = client.auth.currentUser;
    if (user == null) throw StateError('Cloud အကောင့် Login ဝင်ထားရန် လိုအပ်သည်');
    final db = await DatabaseHelper.instance.database;
    final stateRows = await db.query('sync_state',
        where: 'key IN (?, ?)', whereArgs: ['pharmacy_id', 'device_uuid']);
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
    if (device == null) throw StateError('ဒီဖုန်း၏ Cloud Device မှတ်ပုံတင်မှု မတွေ့ပါ');

    final products = await db.query('products', columns: ['id', 'cloud_uuid']);
    final productIds = <String, int>{};
    for (final row in products) {
      final uuid = (row['cloud_uuid'] ?? '').toString();
      if (uuid.isNotEmpty) productIds[uuid] = (row['id'] as num).toInt();
    }

    var received = 0, inserted = 0, unchanged = 0, conflicts = 0;
    var offset = 0;
    while (true) {
      final List<dynamic> rows = await client.from('stock_adjustments')
          .select('id,product_id,system_qty,counted_qty,difference,reason,created_at')
          .eq('pharmacy_id', pharmacyId).order('created_at').order('id')
          .range(offset, offset + pageSize - 1);
      for (final value in rows) {
        received++;
        final remote = Map<String, dynamic>.from(value as Map);
        final cloudId = (remote['id'] ?? '').toString();
        final productId = productIds[(remote['product_id'] ?? '').toString()];
        final systemQty = (remote['system_qty'] as num?)?.toDouble();
        final countedQty = (remote['counted_qty'] as num?)?.toDouble();
        final difference = (remote['difference'] as num?)?.toDouble();
        final reason = (remote['reason'] ?? '').toString().trim();
        final arithmeticValid = systemQty != null && countedQty != null &&
            difference != null &&
            (difference - (countedQty - systemQty)).abs() < 0.000001;
        if (cloudId.isEmpty || productId == null || !arithmeticValid ||
            reason.isEmpty || (remote['created_at'] ?? '').toString().isEmpty) {
          final problems = <String>[
            if (cloudId.isEmpty) 'Cloud UUID မရှိပါ',
            if (productId == null) 'Product UUID ကို Local Product နှင့် မချိတ်ဆက်နိုင်ပါ',
            if (!arithmeticValid) 'System Qty / Counted Qty / Difference တွက်ချက်မှု မမှန်ပါ',
            if (reason.isEmpty) 'Reason မရှိပါ',
            if ((remote['created_at'] ?? '').toString().isEmpty) 'Created At မရှိပါ',
          ];
          await db.transaction((txn) async {
            await _recordConflict(
              txn, 'stock_adjustments', cloudId.isEmpty
                  ? 'invalid-' + (remote['product_id'] ?? 'unknown').toString()
                      + '-' + (remote['created_at'] ?? 'unknown').toString()
                  : cloudId,
              <String, Object?>{}, remote,
              'Cloud Stock Adjustment ကို ပြန်ယူ၍မရပါ: ' + problems.join('၊ '),
            );
          });
          conflicts++;
          continue;
        }

        await db.transaction((txn) async {
          final found = await txn.query('stock_adjustments',
              where: 'cloud_uuid = ?', whereArgs: [cloudId], limit: 1);
          final local = found.isEmpty ? null : found.first;
          if (local != null) {
            final same = (local['product_id'] as num?)?.toInt() == productId &&
                (((local['system_qty'] as num?)?.toDouble() ?? -1) - systemQty).abs() < 0.000001 &&
                (((local['counted_qty'] as num?)?.toDouble() ?? -1) - countedQty).abs() < 0.000001 &&
                (((local['difference'] as num?)?.toDouble() ?? -1) - difference).abs() < 0.000001 &&
                (local['reason'] ?? '').toString() == reason;
            if (same) {
              unchanged++;
            } else {
              await _recordConflict(txn, 'stock_adjustments', cloudId,
                  Map<String, Object?>.from(local), remote,
                  'Stock Adjustment သည် မှတ်တမ်းအဖြစ် မပြောင်းလဲနိုင်ပါ။ Local/Cloud အချက်အလက် မတူညီပါ');
              conflicts++;
            }
            return;
          }

          final values = <String, Object?>{
            'cloud_uuid': cloudId,
            'product_id': productId,
            'system_qty': systemQty,
            'counted_qty': countedQty,
            'difference': difference,
            'reason': reason,
            'created_at': remote['created_at'].toString(),
            'sync_status': 'synced',
            'sync_updated_at': remote['created_at'].toString(),
          };
          try {
            await txn.insert('stock_adjustments', values,
                conflictAlgorithm: ConflictAlgorithm.abort);
            inserted++;
          } catch (e) {
            await _recordConflict(txn, 'stock_adjustments', cloudId,
                <String, Object?>{}, remote,
                'Stock Adjustment ကို Local တွင် ထည့်မရပါ: $e');
            conflicts++;
          }
        });
      }
      if (rows.length < pageSize) break;
      offset += pageSize;
    }
    return {'status': 'completed', 'received': received,
      'inserted': inserted, 'unchanged': unchanged, 'conflicts': conflicts};
  }

  /// Pulls immutable stock movement history only. It never adjusts batch.qty.
  Future<Map<String, dynamic>> pullStockMovements({int pageSize = 200}) async {
    final client = Supabase.instance.client;
    final user = client.auth.currentUser;
    if (user == null) throw StateError('Cloud အကောင့် Login ဝင်ထားရန် လိုအပ်သည်');
    final db = await DatabaseHelper.instance.database;
    final stateRows = await db.query('sync_state',
        where: 'key IN (?, ?)', whereArgs: ['pharmacy_id', 'device_uuid']);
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
    if (device == null) throw StateError('ဒီဖုန်း၏ Cloud Device မှတ်ပုံတင်မှု မတွေ့ပါ');

    final products = await db.query('products', columns: ['id', 'cloud_uuid']);
    final batches = await db.query('batches', columns: ['id', 'cloud_uuid']);
    final productIds = <String, int>{};
    final batchIds = <String, int>{};
    for (final row in products) {
      final uuid = (row['cloud_uuid'] ?? '').toString();
      if (uuid.isNotEmpty) productIds[uuid] = (row['id'] as num).toInt();
    }
    for (final row in batches) {
      final uuid = (row['cloud_uuid'] ?? '').toString();
      if (uuid.isNotEmpty) batchIds[uuid] = (row['id'] as num).toInt();
    }

    var received = 0, inserted = 0, updated = 0, conflicts = 0;
    var offset = 0;
    while (true) {
      final List<dynamic> rows = await client.from('stock_movements')
          .select('id,product_id,batch_id,kind,qty,created_at')
          .eq('pharmacy_id', pharmacyId).order('created_at').order('id')
          .range(offset, offset + pageSize - 1);
      for (final value in rows) {
        received++;
        final remote = Map<String, dynamic>.from(value as Map);
        final cloudId = (remote['id'] ?? '').toString();
        final productId = productIds[(remote['product_id'] ?? '').toString()];
        final batchUuid = (remote['batch_id'] ?? '').toString();
        final batchId = batchUuid.isEmpty ? null : batchIds[batchUuid];
        final kind = (remote['kind'] ?? '').toString().trim();
        final qty = (remote['qty'] as num?)?.toDouble();
        if (cloudId.isEmpty || productId == null ||
            (batchUuid.isNotEmpty && batchId == null) ||
            kind.isEmpty || qty == null || qty <= 0) {
          conflicts++;
          continue;
        }
        await db.transaction((txn) async {
          final found = await txn.query('stock_movements',
              where: 'cloud_uuid = ?', whereArgs: [cloudId], limit: 1);
          final local = found.isEmpty ? null : found.first;
          if (local != null && (local['sync_status'] ?? 'local') != 'synced') {
            await _recordConflict(txn, 'stock_movements', cloudId, local, remote,
                'Local Stock Movement သည် Sync မပြီးသေးသောကြောင့် Cloud မှတ်တမ်းကို မအစားထိုးပါ');
            conflicts++;
            return;
          }
          final values = <String, Object?>{
            'cloud_uuid': cloudId, 'product_id': productId, 'batch_id': batchId,
            'kind': kind, 'qty': qty,
            'created_at': remote['created_at']?.toString(),
            'sync_status': 'synced',
            'sync_updated_at': remote['created_at']?.toString(),
          };
          if (local == null) {
            await txn.insert('stock_movements', values,
                conflictAlgorithm: ConflictAlgorithm.abort);
            inserted++;
          } else {
            await txn.update('stock_movements', values,
                where: 'id = ?', whereArgs: [local['id']]);
            updated++;
          }
        });
      }
      if (rows.length < pageSize) break;
      offset += pageSize;
    }
    return {'status': 'completed', 'received': received,
      'inserted': inserted, 'updated': updated, 'conflicts': conflicts};
  }


  /// Idempotently restores Cloud stock batches to this device.
  /// Local pending rows and source-key collisions are preserved as conflicts.
  Future<Map<String, dynamic>> pullStockBatches({int pageSize = 200}) async {
    final client = Supabase.instance.client;
    final user = client.auth.currentUser;
    if (user == null) throw StateError('Cloud အကောင့် Login ဝင်ထားရန် လိုအပ်သည်');
    final db = await DatabaseHelper.instance.database;
    final stateRows = await db.query('sync_state',
        where: 'key IN (?, ?)', whereArgs: ['pharmacy_id', 'device_uuid']);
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
    if (device == null) throw StateError('ဒီဖုန်း၏ Cloud Device မှတ်ပုံတင်မှု မတွေ့ပါ');

    final products = await db.query('products', columns: ['id', 'cloud_uuid']);
    final suppliers = await db.query('suppliers', columns: ['cloud_uuid', 'name']);
    final productIds = <String, int>{};
    final supplierNames = <String, String>{};
    for (final row in products) {
      final uuid = (row['cloud_uuid'] ?? '').toString();
      if (uuid.isNotEmpty && row['id'] is num) productIds[uuid] = (row['id'] as num).toInt();
    }
    for (final row in suppliers) {
      final uuid = (row['cloud_uuid'] ?? '').toString();
      if (uuid.isNotEmpty) supplierNames[uuid] = (row['name'] ?? '').toString();
    }

    var received = 0, inserted = 0, updated = 0, unchanged = 0, conflicts = 0;
    var offset = 0;
    while (true) {
      final List<dynamic> rows = await client.from('batches')
          .select('id,product_id,supplier_id,supplier_name_snapshot,source_key,qty,buying_cost,selling_price,expiry_date,created_at,updated_at,deleted_at,version')
          .eq('pharmacy_id', pharmacyId).order('id')
          .range(offset, offset + pageSize - 1);
      for (final value in rows) {
        received++;
        final remote = Map<String, dynamic>.from(value as Map);
        final cloudId = (remote['id'] ?? '').toString();
        final productCloudId = (remote['product_id'] ?? '').toString();
        final supplierCloudId = (remote['supplier_id'] ?? '').toString();
        final productId = productIds[productCloudId];
        final qty = (remote['qty'] as num?)?.toDouble();
        final cost = (remote['buying_cost'] as num?)?.toDouble();
        final price = (remote['selling_price'] as num?)?.toDouble();
        final sourceKey = (remote['source_key'] ?? '').toString().trim();
        if (cloudId.isEmpty || productId == null || qty == null || qty < 0 ||
            (cost != null && cost < 0) || (price != null && price < 0) ||
            (supplierCloudId.isNotEmpty && !supplierNames.containsKey(supplierCloudId))) {
          conflicts++;
          continue;
        }
        final expiry = remote['expiry_date']?.toString();
        final createdAt = remote['created_at']?.toString();
        final updatedAt = remote['updated_at']?.toString();
        await db.transaction((txn) async {
          final found = await txn.query('batches',
              where: 'cloud_uuid = ?', whereArgs: [cloudId], limit: 1);
          final local = found.isEmpty ? null : found.first;
          final sourceMatches = sourceKey.isEmpty ? <Map<String, Object?>>[] :
              await txn.query('batches', where: 'source_key = ?',
                  whereArgs: [sourceKey], limit: 1);
          if (local == null && sourceMatches.isNotEmpty) {
            conflicts++;
            return;
          }
          if (local != null && (local['sync_status'] ?? 'local') != 'synced') {
            conflicts++;
            return;
          }
          final supplierName = supplierCloudId.isEmpty
              ? (remote['supplier_name_snapshot'] ?? '').toString()
              : supplierNames[supplierCloudId]!;
          final values = <String, Object?>{
            'product_id': productId, 'buying_cost': cost,
            'selling_price': price, 'qty': qty, 'expiry_date': expiry,
            'supplier': supplierName, 'source_key': sourceKey.isEmpty ? null : sourceKey,
            'cloud_uuid': cloudId,
            'sync_version': (remote['version'] as num?)?.toInt() ?? 1,
            'sync_status': 'synced', 'sync_updated_at': updatedAt,
            'deleted_at': remote['deleted_at']?.toString(),
            'created_at': createdAt,
          };
          if (local == null) {
            await txn.insert('batches', values, conflictAlgorithm: ConflictAlgorithm.abort);
            inserted++;
          } else {
            final same = (local['product_id'] as num?)?.toInt() == productId &&
                ((local['qty'] as num?)?.toDouble() == qty) &&
                ((local['buying_cost'] as num?)?.toDouble() == cost) &&
                ((local['selling_price'] as num?)?.toDouble() == price) &&
                ((local['expiry_date'] ?? '').toString() == (expiry ?? '')) &&
                ((local['supplier'] ?? '').toString() == supplierName) &&
                ((local['deleted_at'] ?? '').toString() == (values['deleted_at'] ?? '').toString());
            if (same) {
              unchanged++;
            } else {
              await txn.update('batches', values, where: 'id = ?', whereArgs: [local['id']]);
              updated++;
            }
          }
        });
      }
      if (rows.length < pageSize) break;
      offset += pageSize;
    }
    return {'status': 'completed', 'received': received, 'inserted': inserted,
      'updated': updated, 'unchanged': unchanged, 'conflicts': conflicts};
  }

  /// Read-only batch dependency audit. Compares Cloud FK values against
  /// Cloud parent IDs and local cloud_uuid values; never changes local data.
  Future<Map<String, dynamic>> previewBatchPull({int pageSize = 200}) async {
    final client = Supabase.instance.client;
    final user = client.auth.currentUser;
    if (user == null) {
      throw StateError('Cloud အကောင့် Login ဝင်ထားရန် လိုအပ်သည်');
    }
    final db = await DatabaseHelper.instance.database;
    final stateRows = await db.query(
      'sync_state',
      where: 'key IN (?, ?)',
      whereArgs: ['pharmacy_id', 'device_uuid'],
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

    final localProducts = await db.query('products',
        columns: ['id', 'cloud_uuid']);
    final localSuppliers = await db.query('suppliers',
        columns: ['id', 'cloud_uuid', 'name']);
    final localBatches = await db.query('batches',
        columns: ['id', 'cloud_uuid', 'sync_status', 'source_key', 'qty',
          'product_id', 'supplier', 'buying_cost', 'selling_price', 'expiry_date']);
    final localProductIds = localProducts.map((r) => (r['cloud_uuid'] ?? '').toString()).where((v) => v.isNotEmpty).toSet();
    final localSupplierIds = localSuppliers.map((r) => (r['cloud_uuid'] ?? '').toString()).where((v) => v.isNotEmpty).toSet();
    final localProductIdByCloudUuid = <String, int>{};
    for (final row in localProducts) {
      final uuid = (row['cloud_uuid'] ?? '').toString();
      final id = row['id'] as int?;
      if (uuid.isNotEmpty && id != null) localProductIdByCloudUuid[uuid] = id;
    }
    final localSupplierNameByCloudUuid = <String, String>{};
    for (final row in localSuppliers) {
      final uuid = (row['cloud_uuid'] ?? '').toString();
      if (uuid.isNotEmpty) localSupplierNameByCloudUuid[uuid] = (row['name'] ?? '').toString();
    }
    final localBatchIds = localBatches.map((r) => (r['cloud_uuid'] ?? '').toString()).where((v) => v.isNotEmpty).toSet();
    final localBatchSourceKeys = localBatches.map((r) => (r['source_key'] ?? '').toString()).where((v) => v.isNotEmpty).toSet();
    final localBatchesByUuid = <String, Map<String, Object?>>{};
    final localBatchesBySourceKey = <String, List<Map<String, Object?>>>{};
    for (final row in localBatches) {
      final uuid = (row['cloud_uuid'] ?? '').toString();
      final key = (row['source_key'] ?? '').toString();
      if (uuid.isNotEmpty) localBatchesByUuid[uuid] = row;
      if (key.isNotEmpty) (localBatchesBySourceKey[key] ??= []).add(row);
    }
    final localUnlinkedBatches = localBatches.where((r) => (r['cloud_uuid'] ?? '').toString().isEmpty).length;
    final localExplicitUnsynced = localBatches.where((r) {
      final status = (r['sync_status'] ?? '').toString().trim();
      return status.isNotEmpty && status != 'synced';
    }).length;
    final localNullStatus = localBatches.where((r) => (r['sync_status'] ?? '').toString().trim().isEmpty).length;
    final localBatchCount = localBatches.length;
    final localBatchQty = localBatches.fold<double>(
      0,
      (sum, row) => sum + ((row['qty'] as num?)?.toDouble() ?? 0),
    );

    final cloudProductIds = <String>{};
    var cloudProductOffset = 0;
    while (true) {
      final List<dynamic> rows = await client.from('products').select('id')
          .eq('pharmacy_id', pharmacyId).order('id')
          .range(cloudProductOffset, cloudProductOffset + pageSize - 1);
      for (final row in rows) {
        cloudProductIds.add((row['id'] ?? '').toString());
      }
      if (rows.length < pageSize) break;
      cloudProductOffset += pageSize;
    }
    final cloudSupplierIds = <String>{};
    var cloudSupplierOffset = 0;
    while (true) {
      final List<dynamic> rows = await client.from('suppliers').select('id')
          .eq('pharmacy_id', pharmacyId).order('id')
          .range(cloudSupplierOffset, cloudSupplierOffset + pageSize - 1);
      for (final row in rows) {
        cloudSupplierIds.add((row['id'] ?? '').toString());
      }
      if (rows.length < pageSize) break;
      cloudSupplierOffset += pageSize;
    }

    var cloudBatches = 0;
    var productMappedLocal = 0;
    var productMissingLocal = 0;
    var productFkValidCloud = 0;
    var productFkOrphanCloud = 0;
    var supplierMappedLocal = 0;
    var supplierMissingLocal = 0;
    var supplierFkValidCloud = 0;
    var supplierFkOrphanCloud = 0;
    var alreadyPresent = 0;
    var sourceKeyCollisions = 0;
    var sourceKeyMatched = 0;
    var cloudBatchUuidMatched = 0;
    var batchQtyMismatch = 0;
    var batchBuyingCostMismatch = 0;
    var batchSellingPriceMismatch = 0;
    var batchExpiryMismatch = 0;
    var batchProductMismatch = 0;
    var batchSupplierMismatch = 0;
    var batchComparableBySourceKey = 0;
    var batchAmbiguousSourceKey = 0;
    final batchMismatchSamples = <Map<String, String>>[];
    var cloudDeletedBatches = 0;
    var cloudZeroQtyBatches = 0;
    var eligible = 0;
    var safeImportPreview = 0;
    var skippedDeletedOrUnlinked = 0;
    var totalQty = 0.0;
    var totalCostValue = 0.0;
    var totalRetailValue = 0.0;
    var missingExpiry = 0;
    var missingBuyingCost = 0;
    var missingSellingPrice = 0;
    var activeBatches = 0;
    final missingProductSamples = <Map<String, String>>[];
    final missingSupplierSamples = <Map<String, String>>[];
    var offset = 0;
    while (true) {
      final List<dynamic> rows = await client.from('batches')
          .select('id,product_id,supplier_id,supplier_name_snapshot,source_key,qty,buying_cost,selling_price,expiry_date,deleted_at,updated_at')
          .eq('pharmacy_id', pharmacyId).order('id')
          .range(offset, offset + pageSize - 1);
      for (final value in rows) {
        final row = Map<String, dynamic>.from(value as Map);
        cloudBatches++;
        final batchId = (row['id'] ?? '').toString();
        final productId = (row['product_id'] ?? '').toString();
        final supplierId = (row['supplier_id'] ?? '').toString();
        final sourceKey = (row['source_key'] ?? '').toString();
        if (sourceKey.isNotEmpty && localBatchSourceKeys.contains(sourceKey)) {
          sourceKeyMatched++;
          if (!localBatchIds.contains(batchId)) sourceKeyCollisions++;
        }
        if (localBatchIds.contains(batchId)) cloudBatchUuidMatched++;
        if (row['deleted_at'] != null) {
          cloudDeletedBatches++;
        } else {
          activeBatches++;
        }
        final qty = (row['qty'] as num?)?.toDouble() ?? 0;
        final buyingCost = (row['buying_cost'] as num?)?.toDouble();
        final sellingPrice = (row['selling_price'] as num?)?.toDouble();
        totalQty += qty;
        if (buyingCost == null) {
          missingBuyingCost++;
        } else {
          totalCostValue += qty * buyingCost;
        }
        if (sellingPrice == null) {
          missingSellingPrice++;
        } else {
          totalRetailValue += qty * sellingPrice;
        }
        if ((row['expiry_date'] ?? '').toString().trim().isEmpty) missingExpiry++;
        if (qty == 0) cloudZeroQtyBatches++;
        if (cloudProductIds.contains(productId)) {
          productFkValidCloud++;
        } else {
          productFkOrphanCloud++;
        }
        if (localProductIds.contains(productId)) {
          productMappedLocal++;
        } else {
          productMissingLocal++;
          if (missingProductSamples.length < 10) {
            missingProductSamples.add({
              'batch_id': batchId,
              'product_id': productId,
              'cloud_parent_exists': cloudProductIds.contains(productId).toString(),
            });
          }
        }
        if (supplierId.isEmpty) {
          supplierMappedLocal++;
        } else {
          if (cloudSupplierIds.contains(supplierId)) {
            supplierFkValidCloud++;
          } else {
            supplierFkOrphanCloud++;
          }
          if (localSupplierIds.contains(supplierId)) {
            supplierMappedLocal++;
          } else {
            supplierMissingLocal++;
            if (missingSupplierSamples.length < 10) {
              missingSupplierSamples.add({
                'batch_id': batchId,
                'supplier_id': supplierId,
                'supplier_name': (row['supplier_name_snapshot'] ?? '').toString(),
                'cloud_parent_exists': cloudSupplierIds.contains(supplierId).toString(),
              });
            }
          }
        }
        if (localBatchIds.contains(batchId)) alreadyPresent++;
        Map<String, Object?>? localMatch = localBatchesByUuid[batchId];
        if (localMatch == null && sourceKey.isNotEmpty) {
          final sourceMatches = localBatchesBySourceKey[sourceKey] ?? [];
          if (sourceMatches.length == 1) {
            localMatch = sourceMatches.first;
            batchComparableBySourceKey++;
          } else if (sourceMatches.length > 1) {
            batchAmbiguousSourceKey++;
          }
        }
        if (localMatch != null) {
          final localQty = (localMatch['qty'] as num?)?.toDouble() ?? 0;
          final localCost = (localMatch['buying_cost'] as num?)?.toDouble();
          final localPrice = (localMatch['selling_price'] as num?)?.toDouble();
          final localExpiry = (localMatch['expiry_date'] ?? '').toString().trim();
          final cloudExpiry = (row['expiry_date'] ?? '').toString().trim();
          final localProductId = (localMatch['product_id'] as num?)?.toInt();
          final expectedLocalProductId = localProductIdByCloudUuid[productId];
          final localSupplierName = (localMatch['supplier'] ?? '').toString().trim().toLowerCase();
          final cloudSupplierName = supplierId.isEmpty
              ? (row['supplier_name_snapshot'] ?? '').toString().trim().toLowerCase()
              : (localSupplierNameByCloudUuid[supplierId] ?? '').trim().toLowerCase();
          final mismatch = <String>[];
          if ((localQty - qty).abs() > 0.000001) {
            batchQtyMismatch++;
            mismatch.add('qty');
          }
          if (buyingCost != null && localCost != null &&
              (localCost - buyingCost).abs() > 0.000001) {
            batchBuyingCostMismatch++;
            mismatch.add('buying_cost');
          }
          if (sellingPrice != null && localPrice != null &&
              (localPrice - sellingPrice).abs() > 0.000001) {
            batchSellingPriceMismatch++;
            mismatch.add('selling_price');
          }
          if (localExpiry != cloudExpiry) {
            batchExpiryMismatch++;
            mismatch.add('expiry_date');
          }
          if (expectedLocalProductId != null && localProductId != expectedLocalProductId) {
            batchProductMismatch++;
            mismatch.add('product');
          }
          if (cloudSupplierName.isNotEmpty && localSupplierName.isNotEmpty &&
              localSupplierName != cloudSupplierName) {
            batchSupplierMismatch++;
            mismatch.add('supplier');
          }
          if (mismatch.isNotEmpty && batchMismatchSamples.length < 50) {
            batchMismatchSamples.add({
              'cloud_batch_id': batchId,
              'local_batch_id': (localMatch['id'] ?? '').toString(),
              'source_key': sourceKey,
              'fields': mismatch.join(', '),
            });
          }
        }
        final productReady = localProductIds.contains(productId);
        final supplierReady = supplierId.isEmpty || localSupplierIds.contains(supplierId);
        if (productReady && supplierReady) eligible++;
        final isDeleted = row['deleted_at'] != null;
        final hasSourceCollision = sourceKey.isNotEmpty &&
            localBatchSourceKeys.contains(sourceKey) && !localBatchIds.contains(batchId);
        final isAlreadyPresent = localBatchIds.contains(batchId);
        if (!isDeleted && productReady && supplierReady &&
            !hasSourceCollision && !isAlreadyPresent) {
          safeImportPreview++;
        } else {
          skippedDeletedOrUnlinked++;
        }
      }
      if (rows.length < pageSize) break;
      offset += pageSize;
    }

    return {
      'cloud_batches': cloudBatches,
      'mapped_products': productMappedLocal,
      'missing_products': productMissingLocal,
      'cloud_product_fk_valid': productFkValidCloud,
      'cloud_product_fk_orphan': productFkOrphanCloud,
      'mapped_suppliers': supplierMappedLocal,
      'missing_suppliers': supplierMissingLocal,
      'cloud_supplier_fk_valid': supplierFkValidCloud,
      'cloud_supplier_fk_orphan': supplierFkOrphanCloud,
      'already_present': alreadyPresent,
      'source_key_collisions': sourceKeyCollisions,
      'source_key_matched': sourceKeyMatched,
      'cloud_batch_uuid_matched': cloudBatchUuidMatched,
      'batch_comparable_by_source_key': batchComparableBySourceKey,
      'batch_ambiguous_source_key': batchAmbiguousSourceKey,
      'batch_qty_mismatch': batchQtyMismatch,
      'batch_buying_cost_mismatch': batchBuyingCostMismatch,
      'batch_selling_price_mismatch': batchSellingPriceMismatch,
      'batch_expiry_mismatch': batchExpiryMismatch,
      'batch_product_mismatch': batchProductMismatch,
      'batch_supplier_mismatch': batchSupplierMismatch,
      'batch_mismatch_samples': batchMismatchSamples,
      'cloud_deleted_batches': cloudDeletedBatches,
      'cloud_zero_qty_batches': cloudZeroQtyBatches,
      'active_batches': activeBatches,
      'total_qty': totalQty,
      'total_buying_value': totalCostValue,
      'total_selling_value': totalRetailValue,
      'missing_expiry_date': missingExpiry,
      'missing_buying_cost': missingBuyingCost,
      'missing_selling_price': missingSellingPrice,
      'eligible_preview': eligible,
      'local_batch_count': localBatchCount,
      'local_batch_qty': localBatchQty,
      'local_unlinked_batches': localUnlinkedBatches,
      'local_explicit_unsynced_batches': localExplicitUnsynced,
      'local_null_sync_status_batches': localNullStatus,
      'safe_import_preview': safeImportPreview,
      'skipped_deleted_or_unlinked': skippedDeletedOrUnlinked,
      'missing_product_samples': missingProductSamples,
      'missing_supplier_samples': missingSupplierSamples,
    };
  }

  /// Read-only name/barcode identity audit for Cloud catalogue dependencies.
  /// It deliberately does not assign UUIDs or modify any local row.
  Future<Map<String, dynamic>> previewCatalogueIdentityMatches({int pageSize = 200}) async {
    final client = Supabase.instance.client;
    final user = client.auth.currentUser;
    if (user == null) {
      throw StateError('Cloud အကောင့် Login ဝင်ထားရန် လိုအပ်သည်');
    }
    final db = await DatabaseHelper.instance.database;
    final stateRows = await db.query(
      'sync_state',
      where: 'key IN (?, ?)',
      whereArgs: ['pharmacy_id', 'device_uuid'],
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

    String normalize(Object? value) => (value ?? '')
        .toString().trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');

    final localProducts = await db.query('products',
        columns: ['id', 'name', 'name_key', 'barcode', 'cloud_uuid', 'sync_status']);
    final localSuppliers = await db.query('suppliers',
        columns: ['id', 'name', 'cloud_uuid', 'sync_status']);
    final productsByBarcode = <String, List<Map<String, Object?>>>{};
    final productsByName = <String, List<Map<String, Object?>>>{};
    for (final row in localProducts) {
      final barcode = normalize(row['barcode']);
      final name = normalize(row['name_key']).isNotEmpty
          ? normalize(row['name_key']) : normalize(row['name']);
      if (barcode.isNotEmpty) {
        (productsByBarcode[barcode] ??= []).add(row);
      }
      if (name.isNotEmpty) {
        (productsByName[name] ??= []).add(row);
      }
    }
    final suppliersByName = <String, List<Map<String, Object?>>>{};
    for (final row in localSuppliers) {
      final name = normalize(row['name']);
      if (name.isNotEmpty) (suppliersByName[name] ??= []).add(row);
    }

    var cloudProducts = 0;
    var productMatches = 0;
    var productAmbiguous = 0;
    var productMissing = 0;
    var productAlreadyLinked = 0;
    var productLocalPending = 0;
    var productLocalSynced = 0;
    final productCandidates = <Map<String, dynamic>>[];
    var offset = 0;
    while (true) {
      final List<dynamic> rows = await client.from('products')
          .select('id,name,name_key,barcode')
          .eq('pharmacy_id', pharmacyId).order('id')
          .range(offset, offset + pageSize - 1);
      for (final value in rows) {
        final row = Map<String, dynamic>.from(value as Map);
        cloudProducts++;
        final barcode = normalize(row['barcode']);
        final name = normalize(row['name_key']).isNotEmpty
            ? normalize(row['name_key']) : normalize(row['name']);
        final byBarcode = barcode.isEmpty ? <Map<String, Object?>>[] :
            (productsByBarcode[barcode] ?? []);
        final candidates = byBarcode.isNotEmpty
            ? byBarcode : (productsByName[name] ?? []);
        if (candidates.length == 1) {
          productMatches++;
          final localStatus = (candidates.first['sync_status'] ?? 'local').toString();
          final localCloudId = (candidates.first['cloud_uuid'] ?? '').toString();
          if (localCloudId == (row['id'] ?? '').toString()) {
            productAlreadyLinked++;
          } else if (localStatus == 'synced') {
            productLocalSynced++;
          } else {
            productLocalPending++;
          }
          if (productCandidates.length < 100) {
            productCandidates.add({
              'cloud_id': row['id']?.toString() ?? '',
              'cloud_name': row['name']?.toString() ?? '',
              'local_id': candidates.first['id']?.toString() ?? '',
              'local_name': candidates.first['name']?.toString() ?? '',
              'local_sync_status': localStatus,
              'local_cloud_uuid': localCloudId,
              'match_method': byBarcode.isNotEmpty ? 'Barcode' : 'Name',
            });
          }
        } else if (candidates.length > 1) {
          productAmbiguous++;
        } else {
          productMissing++;
        }
      }
      if (rows.length < pageSize) break;
      offset += pageSize;
    }

    var cloudSuppliers = 0;
    var supplierMatches = 0;
    var supplierAmbiguous = 0;
    var supplierMissing = 0;
    var supplierAlreadyLinked = 0;
    var supplierLocalPending = 0;
    var supplierLocalSynced = 0;
    final supplierCandidates = <Map<String, dynamic>>[];
    offset = 0;
    while (true) {
      final List<dynamic> rows = await client.from('suppliers')
          .select('id,name').eq('pharmacy_id', pharmacyId)
          .order('id').range(offset, offset + pageSize - 1);
      for (final value in rows) {
        final row = Map<String, dynamic>.from(value as Map);
        cloudSuppliers++;
        final candidates = suppliersByName[normalize(row['name'])] ?? [];
        if (candidates.length == 1) {
          supplierMatches++;
          final localStatus = (candidates.first['sync_status'] ?? 'local').toString();
          final localCloudId = (candidates.first['cloud_uuid'] ?? '').toString();
          if (localCloudId == (row['id'] ?? '').toString()) {
            supplierAlreadyLinked++;
          } else if (localStatus == 'synced') {
            supplierLocalSynced++;
          } else {
            supplierLocalPending++;
          }
          if (supplierCandidates.length < 100) {
            supplierCandidates.add({
              'cloud_id': row['id']?.toString() ?? '',
              'cloud_name': row['name']?.toString() ?? '',
              'local_id': candidates.first['id']?.toString() ?? '',
              'local_name': candidates.first['name']?.toString() ?? '',
              'local_sync_status': localStatus,
              'local_cloud_uuid': localCloudId,
              'match_method': 'Name',
            });
          }
        } else if (candidates.length > 1) {
          supplierAmbiguous++;
        } else {
          supplierMissing++;
        }
      }
      if (rows.length < pageSize) break;
      offset += pageSize;
    }

    return {
      'cloud_products': cloudProducts,
      'product_name_matches': productMatches,
      'product_ambiguous': productAmbiguous,
      'product_unmatched': productMissing,
      'product_already_linked': productAlreadyLinked,
      'product_local_synced': productLocalSynced,
      'product_local_pending': productLocalPending,
      'cloud_suppliers': cloudSuppliers,
      'supplier_name_matches': supplierMatches,
      'supplier_ambiguous': supplierAmbiguous,
      'supplier_unmatched': supplierMissing,
      'supplier_already_linked': supplierAlreadyLinked,
      'supplier_local_synced': supplierLocalSynced,
      'supplier_local_pending': supplierLocalPending,
      'product_candidates': productCandidates,
      'supplier_candidates': supplierCandidates,
    };
  }


  bool _sameTimestamp(Object? local, Object? remote) {
    final left = (local ?? '').toString().trim();
    final right = (remote ?? '').toString().trim();
    if (left.isEmpty || right.isEmpty) return left == right;
    final leftDate = DateTime.tryParse(left);
    final rightDate = DateTime.tryParse(right);
    if (leftDate != null && rightDate != null) {
      if (leftDate.isAtSameMomentAs(rightDate)) return true;

      // Legacy transactions were sent without a timezone. PostgreSQL
      // interpreted their Myanmar wall-clock digits as UTC. Accept only
      // that exact legacy representation; new writes are explicitly UTC.
      final localTail = left.length > 10 ? left.substring(10) : '';
      final localHasZone = left.contains('Z') ||
          localTail.contains('+') || localTail.contains('-');
      final remoteIsUtc = right.endsWith('Z') || right.endsWith('+00:00');
      if (!localHasZone && remoteIsUtc) {
        final remoteWallTime = right.endsWith('Z')
            ? right.substring(0, right.length - 1)
            : right.substring(0, right.length - 6);
        if (left == remoteWallTime) return true;
      }
      return false;
    }
    return left == right;
  }
  bool _sameNumber(Object? local, Object? remote, {double tolerance = 0.02}) {
    final left = local is num ? local.toDouble() : double.tryParse((local ?? '').toString());
    final right = remote is num ? remote.toDouble() : double.tryParse((remote ?? '').toString());
    if (left == null || right == null) return left == right;
    return (left - right).abs() < tolerance;
  }

  bool _sameText(Object? local, Object? remote) =>
      (local ?? '').toString().trim() == (remote ?? '').toString().trim();

  /// Keep conflict history, but close an old header conflict only after the
  /// current synced local row has been proven equivalent to the Cloud row.
  Future<void> _resolveMatchingHeaderConflicts(
    Transaction txn, {
    required List<String> entityTypes,
    required String cloudId,
    required String reason,
  }) async {
    if (entityTypes.isEmpty || cloudId.isEmpty) return;
    final placeholders = List.filled(entityTypes.length, '?').join(',');
    await txn.rawUpdate(
      'UPDATE sync_conflicts SET resolved_at = ? '
      'WHERE entity_uuid = ? AND resolved_at IS NULL '
      'AND entity_type IN ($placeholders) AND reason = ?',
      [
        DateTime.now().toUtc().toIso8601String(),
        cloudId,
        ...entityTypes,
        reason,
      ],
    );
  }

  /// Restores Cloud sales and their immutable line-item history.
  /// It never changes batch quantities or replays stock movements.
  Future<Map<String, dynamic>> pullSales({int pageSize = 100}) async {
    final client = Supabase.instance.client;
    final user = client.auth.currentUser;
    if (user == null) throw StateError('Cloud အကောင့် Login ဝင်ထားရန် လိုအပ်သည်');
    final db = await DatabaseHelper.instance.database;
    final stateRows = await db.query('sync_state',
        where: 'key IN (?, ?)', whereArgs: ['pharmacy_id', 'device_uuid']);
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
    if (device == null) throw StateError('ဒီဖုန်း၏ Cloud Device မှတ်ပုံတင်မှု မတွေ့ပါ');

    final productRows = await db.query('products', columns: ['id','cloud_uuid']);
    final batchRows = await db.query('batches', columns: ['id','cloud_uuid']);
    final productIds = <String,int>{};
    final batchIds = <String,int>{};
    for (final r in productRows) {
      final id = (r['cloud_uuid'] ?? '').toString();
      if (id.isNotEmpty) productIds[id] = (r['id'] as num).toInt();
    }
    for (final r in batchRows) {
      final id = (r['cloud_uuid'] ?? '').toString();
      if (id.isNotEmpty) batchIds[id] = (r['id'] as num).toInt();
    }

    var received=0, inserted=0, unchanged=0, conflicts=0;
    var offset=0;
    while (true) {
      final List<dynamic> rows = await client.from('sales')
          .select('id,created_at,total,receipt_number,profit,sync_state')
          .eq('pharmacy_id', pharmacyId).order('created_at').order('id')
          .range(offset, offset + pageSize - 1);
      for (final value in rows) {
        received++;
        final remote = Map<String,dynamic>.from(value as Map);
        final cloudId = (remote['id'] ?? '').toString();
        final receipt = (remote['receipt_number'] ?? '').toString().trim();
        final total = (remote['total'] as num?)?.toDouble();
        final profit = (remote['profit'] as num?)?.toDouble();
        final createdAt = (remote['created_at'] ?? '').toString();
        if (cloudId.isEmpty || receipt.isEmpty || total == null || total < 0 ||
            profit == null || createdAt.isEmpty ||
            (remote['sync_state'] ?? 'confirmed') != 'confirmed') {
          conflicts++; continue;
        }
        final List<dynamic> lineRows = await client.from('sale_items')
            .select('id,sale_id,product_id,batch_id,qty,unit_price,unit_cost')
            .eq('pharmacy_id', pharmacyId).eq('sale_id', cloudId).order('id');
        if (lineRows.isEmpty) { conflicts++; continue; }
        final lines = <Map<String,Object?>>[];
        var computedTotal=0.0, computedProfit=0.0;
        var valid=true;
        for (final lineValue in lineRows) {
          final line=Map<String,dynamic>.from(lineValue as Map);
          final itemId=(line['id'] ?? '').toString();
          final productId=productIds[(line['product_id'] ?? '').toString()];
          final batchUuid=(line['batch_id'] ?? '').toString();
          final batchId=batchUuid.isEmpty ? null : batchIds[batchUuid];
          final qty=(line['qty'] as num?)?.toDouble();
          final price=(line['unit_price'] as num?)?.toDouble();
          final cost=(line['unit_cost'] as num?)?.toDouble();
          if(itemId.isEmpty || productId==null || qty==null || qty<=0 ||
              price==null || price<0 || cost==null || cost<0 ||
              (batchUuid.isNotEmpty && batchId==null)) { valid=false; break; }
          lines.add({'cloud_uuid':itemId,'sale_id':null,'product_id':productId,
            'batch_id':batchId,'qty':qty,'unit_price':price,'unit_cost':cost});
          computedTotal += qty*price;
          computedProfit += qty*(price-cost);
        }
        if(!valid || (computedTotal-total).abs()>0.02 ||
            (computedProfit-profit).abs()>0.02) { conflicts++; continue; }

        await db.transaction((txn) async {
          final found=await txn.query('sales',where:'cloud_uuid=?',
              whereArgs:[cloudId],limit:1);
          final local=found.isEmpty ? null : found.first;
          final receiptMatch=await txn.query('sales',where:'receipt_number=?',
              whereArgs:[receipt],limit:1);
          if(local!=null && (local['sync_status'] ?? 'local')!='synced') {
            await _recordConflict(txn,'sales',cloudId,local,remote,
                'Local Sale သည် Sync မပြီးသေးသောကြောင့် Cloud မှတ်တမ်းကို မအစားထိုးပါ');
            conflicts++; return;
          }
          if(local==null && receiptMatch.isNotEmpty) {
            await _recordConflict(txn,'sales',cloudId,receiptMatch.first,remote,
                'Receipt Number တူညီသော Local Sale ရှိနေသည်');
            conflicts++; return;
          }
          int saleId;
          if(local==null) {
            saleId=await txn.insert('sales',{
              'cloud_uuid':cloudId,'created_at':createdAt,'total':total,
              'receipt_number':receipt,'profit':profit,'sync_status':'synced',
              'sync_updated_at':createdAt,
            });
            inserted++;
          } else {
            saleId=(local['id'] as num).toInt();
            final same = _sameTimestamp(local['created_at'], createdAt) &&
                _sameNumber(local['total'], total) &&
                _sameText(local['receipt_number'], receipt) &&
                _sameNumber(local['profit'], profit);
            if (!same) {
              await _recordConflict(txn, 'sales', cloudId, local, remote,
                  'Cloud/Local Sale Header အချက်အလက် မတူညီပါ');
              conflicts++;
              return;
            }
            await _resolveMatchingHeaderConflicts(
              txn,
              entityTypes: const ['sales'],
              cloudId: cloudId,
              reason: 'Cloud/Local Sale Header အချက်အလက် မတူညီပါ',
            );
            unchanged++;
          }
          for(final line in lines) {
            final itemUuid=line['cloud_uuid'] as String;
            final existing=await txn.query('sale_items',where:'cloud_uuid=?',
                whereArgs:[itemUuid],limit:1);
            final itemValues=<String,Object?>{...line,'sale_id':saleId,
              'sync_status':'synced','sync_updated_at':createdAt};
            if(existing.isEmpty) {
              await txn.insert('sale_items',itemValues);
            } else {
              final old=existing.first;
              final same=(old['sale_id'] as num).toInt()==saleId &&
                (old['product_id'] as num).toInt()==line['product_id'] &&
                ((old['qty'] as num).toDouble()-(line['qty'] as num).toDouble()).abs()<0.000001 &&
                ((old['unit_price'] as num).toDouble()-(line['unit_price'] as num).toDouble()).abs()<0.01 &&
                ((old['unit_cost'] as num).toDouble()-(line['unit_cost'] as num).toDouble()).abs()<0.01;
              if(!same) {
                await _recordConflict(txn,'sale_items',itemUuid,old,
                  Map<String,dynamic>.from(line),
                  'Cloud/Local Sale Item အချက်အလက် မတူညီပါ');
                conflicts++;
              }
            }
          }
        });
      }
      if(rows.length<pageSize) break;
      offset+=pageSize;
    }
    return {'status':'completed','received':received,'inserted':inserted,
      'unchanged':unchanged,'conflicts':conflicts};
  }

  /// Restores Cloud purchase vouchers and lines as history only.
  /// Batches are restored separately; this method never adds stock quantity.
  Future<Map<String, dynamic>> pullPurchases({int pageSize = 100}) async {
    final client = Supabase.instance.client;
    final user = client.auth.currentUser;
    if (user == null) throw StateError('Cloud အကောင့် Login ဝင်ထားရန် လိုအပ်သည်');
    final db = await DatabaseHelper.instance.database;
    final stateRows = await db.query('sync_state',
        where: 'key IN (?, ?)', whereArgs: ['pharmacy_id', 'device_uuid']);
    final state = <String,String>{};
    for(final row in stateRows) {
      state[row['key'].toString()] = (row['value'] ?? '').toString();
    }
    final pharmacyId=state['pharmacy_id'] ?? '';
    final deviceId=state['device_uuid'] ?? '';
    if(pharmacyId.isEmpty || deviceId.isEmpty) {
      throw StateError('Pharmacy ID သို့မဟုတ် Device ID မပြည့်စုံပါ');
    }
    final device=await client.from('devices').select('id')
      .eq('id',deviceId).eq('pharmacy_id',pharmacyId)
      .eq('user_id',user.id).maybeSingle();
    if(device==null) throw StateError('ဒီဖုန်း၏ Cloud Device မှတ်ပုံတင်မှု မတွေ့ပါ');

    final productRows=await db.query('products',columns:['id','cloud_uuid']);
    final batchRows=await db.query('batches',columns:['id','cloud_uuid']);
    final supplierRows=await db.query('suppliers',columns:['cloud_uuid','name']);
    final productIds=<String,int>{}, batchIds=<String,int>{};
    final supplierNames=<String,String>{};
    for(final r in productRows) {
      final id=(r['cloud_uuid'] ?? '').toString();
      if(id.isNotEmpty) productIds[id]=(r['id'] as num).toInt();
    }
    for(final r in batchRows) {
      final id=(r['cloud_uuid'] ?? '').toString();
      if(id.isNotEmpty) batchIds[id]=(r['id'] as num).toInt();
    }
    for(final r in supplierRows) {
      final id=(r['cloud_uuid'] ?? '').toString();
      if(id.isNotEmpty) supplierNames[id]=(r['name'] ?? '').toString();
    }

    var received=0, inserted=0, unchanged=0, conflicts=0;
    var offset=0;
    while(true) {
      final List<dynamic> rows=await client.from('purchase_headers')
        .select('id,supplier_id,supplier_name_snapshot,created_at,total,deleted_at,version')
        .eq('pharmacy_id',pharmacyId).order('created_at').order('id')
        .range(offset,offset+pageSize-1);
      for(final value in rows) {
        received++;
        final remote=Map<String,dynamic>.from(value as Map);
        final cloudId=(remote['id'] ?? '').toString();
        final supplierId=(remote['supplier_id'] ?? '').toString();
        final supplierName=supplierId.isEmpty
          ? (remote['supplier_name_snapshot'] ?? '').toString()
          : (supplierNames[supplierId] ?? '');
        final total=(remote['total'] as num?)?.toDouble();
        final createdAt=(remote['created_at'] ?? '').toString();
        if(cloudId.isEmpty || total==null || total<0 || createdAt.isEmpty ||
            (supplierId.isNotEmpty && supplierName.isEmpty)) {
          conflicts++; continue;
        }
        final List<dynamic> lineRows=await client.from('purchase_items')
          .select('id,purchase_id,product_id,batch_id,qty,cost')
          .eq('pharmacy_id',pharmacyId).eq('purchase_id',cloudId).order('id');
        if(lineRows.isEmpty) { conflicts++; continue; }
        final lines=<Map<String,Object?>>[];
        var computedTotal=0.0, valid=true;
        for(final lineValue in lineRows) {
          final line=Map<String,dynamic>.from(lineValue as Map);
          final itemUuid=(line['id'] ?? '').toString();
          final productId=productIds[(line['product_id'] ?? '').toString()];
          final batchUuid=(line['batch_id'] ?? '').toString();
          final batchId=batchUuid.isEmpty ? null : batchIds[batchUuid];
          final qty=(line['qty'] as num?)?.toDouble();
          final cost=(line['cost'] as num?)?.toDouble();
          if(itemUuid.isEmpty || productId==null || qty==null || qty<=0 ||
              cost==null || cost<0 || (batchUuid.isNotEmpty && batchId==null)) {
            valid=false; break;
          }
          lines.add({'cloud_uuid':itemUuid,'product_id':productId,
            'batch_id':batchId,'qty':qty,'cost':cost});
          computedTotal+=qty*cost;
        }
        if(!valid || (computedTotal-total).abs()>0.02) { conflicts++; continue; }

        await db.transaction((txn) async {
          final found=await txn.query('purchase_headers',where:'cloud_uuid=?',
            whereArgs:[cloudId],limit:1);
          final local=found.isEmpty ? null : found.first;
          if(local!=null && (local['sync_status'] ?? 'local')!='synced') {
            await _recordConflict(txn,'purchase_headers',cloudId,local,remote,
              'Local Purchase သည် Sync မပြီးသေးသောကြောင့် Cloud မှတ်တမ်းကို မအစားထိုးပါ');
            conflicts++; return;
          }
          int purchaseId;
          if(local==null) {
            purchaseId=await txn.insert('purchase_headers',{
              'cloud_uuid':cloudId,'supplier':supplierName,'created_at':createdAt,
              'total':total,'sync_status':'synced',
              'sync_version':(remote['version'] as num?)?.toInt() ?? 1,
              'sync_updated_at':createdAt,'deleted_at':remote['deleted_at']?.toString(),
            });
            inserted++;
          } else {
            purchaseId=(local['id'] as num).toInt();
            final same = _sameText(local['supplier'], supplierName) &&
              _sameTimestamp(local['created_at'], createdAt) &&
              _sameNumber(local['total'], total);
            if (!same) {
              await _recordConflict(txn, 'purchase_headers', cloudId, local, remote,
                'Cloud/Local Purchase Header အချက်အလက် မတူညီပါ');
              conflicts++;
              return;
            }
            await _resolveMatchingHeaderConflicts(
              txn,
              entityTypes: const ['purchase_headers', 'purchase_header'],
              cloudId: cloudId,
              reason: 'Cloud/Local Purchase Header အချက်အလက် မတူညီပါ',
            );
            unchanged++;
          }
          for(final line in lines) {
            final itemUuid=line['cloud_uuid'] as String;
            final existing=await txn.query('purchase_items',where:'cloud_uuid=?',
              whereArgs:[itemUuid],limit:1);
            final values=<String,Object?>{...line,'purchase_id':purchaseId,
              'sync_status':'synced','sync_updated_at':createdAt};
            if(existing.isEmpty) {
              await txn.insert('purchase_items',values);
            } else {
              final old=existing.first;
              final same=(old['purchase_id'] as num).toInt()==purchaseId &&
                (old['product_id'] as num).toInt()==line['product_id'] &&
                ((old['qty'] as num).toDouble()-(line['qty'] as num).toDouble()).abs()<0.000001 &&
                ((old['cost'] as num).toDouble()-(line['cost'] as num).toDouble()).abs()<0.01;
              if(!same) {
                await _recordConflict(txn,'purchase_items',itemUuid,old,
                  Map<String,dynamic>.from(line),
                  'Cloud/Local Purchase Item အချက်အလက် မတူညီပါ');
                conflicts++;
              }
            }
          }
        });
      }
      if(rows.length<pageSize) break;
      offset+=pageSize;
    }
    return {'status':'completed','received':received,'inserted':inserted,
      'unchanged':unchanged,'conflicts':conflicts};
  }

  Future<void> _recordConflict(
    Transaction txn,
    String table,
    String cloudId,
    Map<String, Object?> local,
    Map<String, dynamic> remote,
    String reason,
  ) async {
    // Keep one open conflict per entity/reason. Repeated catalogue pulls should
    // not create an unbounded list of identical unresolved conflicts.
    final existing = await txn.query(
      'sync_conflicts',
      columns: ['id'],
      where: 'entity_type = ? AND entity_uuid = ? AND reason = ? AND resolved_at IS NULL',
      whereArgs: [table, cloudId, reason],
      limit: 1,
    );
    if (existing.isNotEmpty) return;

    await txn.insert('sync_conflicts', {
      'operation_uuid': const Uuid().v4(),
      'entity_type': table,
      'entity_uuid': cloudId,
      'local_payload': jsonEncode(local),
      'server_payload': jsonEncode(remote),
      'reason': reason,
      'created_at': DateTime.now().toUtc().toIso8601String(),
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
  }
}
).hasMatch(left);
      final remoteIsUtc = RegExp(r'(?:[zZ]|[+]00:00)
  }

  bool _sameNumber(Object? local, Object? remote, {double tolerance = 0.02}) {
    final left = local is num ? local.toDouble() : double.tryParse((local ?? '').toString());
    final right = remote is num ? remote.toDouble() : double.tryParse((remote ?? '').toString());
    if (left == null || right == null) return left == right;
    return (left - right).abs() < tolerance;
  }

  bool _sameText(Object? local, Object? remote) =>
      (local ?? '').toString().trim() == (remote ?? '').toString().trim();

  /// Keep conflict history, but close an old header conflict only after the
  /// current synced local row has been proven equivalent to the Cloud row.
  Future<void> _resolveMatchingHeaderConflicts(
    Transaction txn, {
    required List<String> entityTypes,
    required String cloudId,
    required String reason,
  }) async {
    if (entityTypes.isEmpty || cloudId.isEmpty) return;
    final placeholders = List.filled(entityTypes.length, '?').join(',');
    await txn.rawUpdate(
      'UPDATE sync_conflicts SET resolved_at = ? '
      'WHERE entity_uuid = ? AND resolved_at IS NULL '
      'AND entity_type IN ($placeholders) AND reason = ?',
      [
        DateTime.now().toUtc().toIso8601String(),
        cloudId,
        ...entityTypes,
        reason,
      ],
    );
  }

  /// Restores Cloud sales and their immutable line-item history.
  /// It never changes batch quantities or replays stock movements.
  Future<Map<String, dynamic>> pullSales({int pageSize = 100}) async {
    final client = Supabase.instance.client;
    final user = client.auth.currentUser;
    if (user == null) throw StateError('Cloud အကောင့် Login ဝင်ထားရန် လိုအပ်သည်');
    final db = await DatabaseHelper.instance.database;
    final stateRows = await db.query('sync_state',
        where: 'key IN (?, ?)', whereArgs: ['pharmacy_id', 'device_uuid']);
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
    if (device == null) throw StateError('ဒီဖုန်း၏ Cloud Device မှတ်ပုံတင်မှု မတွေ့ပါ');

    final productRows = await db.query('products', columns: ['id','cloud_uuid']);
    final batchRows = await db.query('batches', columns: ['id','cloud_uuid']);
    final productIds = <String,int>{};
    final batchIds = <String,int>{};
    for (final r in productRows) {
      final id = (r['cloud_uuid'] ?? '').toString();
      if (id.isNotEmpty) productIds[id] = (r['id'] as num).toInt();
    }
    for (final r in batchRows) {
      final id = (r['cloud_uuid'] ?? '').toString();
      if (id.isNotEmpty) batchIds[id] = (r['id'] as num).toInt();
    }

    var received=0, inserted=0, unchanged=0, conflicts=0;
    var offset=0;
    while (true) {
      final List<dynamic> rows = await client.from('sales')
          .select('id,created_at,total,receipt_number,profit,sync_state')
          .eq('pharmacy_id', pharmacyId).order('created_at').order('id')
          .range(offset, offset + pageSize - 1);
      for (final value in rows) {
        received++;
        final remote = Map<String,dynamic>.from(value as Map);
        final cloudId = (remote['id'] ?? '').toString();
        final receipt = (remote['receipt_number'] ?? '').toString().trim();
        final total = (remote['total'] as num?)?.toDouble();
        final profit = (remote['profit'] as num?)?.toDouble();
        final createdAt = (remote['created_at'] ?? '').toString();
        if (cloudId.isEmpty || receipt.isEmpty || total == null || total < 0 ||
            profit == null || createdAt.isEmpty ||
            (remote['sync_state'] ?? 'confirmed') != 'confirmed') {
          conflicts++; continue;
        }
        final List<dynamic> lineRows = await client.from('sale_items')
            .select('id,sale_id,product_id,batch_id,qty,unit_price,unit_cost')
            .eq('pharmacy_id', pharmacyId).eq('sale_id', cloudId).order('id');
        if (lineRows.isEmpty) { conflicts++; continue; }
        final lines = <Map<String,Object?>>[];
        var computedTotal=0.0, computedProfit=0.0;
        var valid=true;
        for (final lineValue in lineRows) {
          final line=Map<String,dynamic>.from(lineValue as Map);
          final itemId=(line['id'] ?? '').toString();
          final productId=productIds[(line['product_id'] ?? '').toString()];
          final batchUuid=(line['batch_id'] ?? '').toString();
          final batchId=batchUuid.isEmpty ? null : batchIds[batchUuid];
          final qty=(line['qty'] as num?)?.toDouble();
          final price=(line['unit_price'] as num?)?.toDouble();
          final cost=(line['unit_cost'] as num?)?.toDouble();
          if(itemId.isEmpty || productId==null || qty==null || qty<=0 ||
              price==null || price<0 || cost==null || cost<0 ||
              (batchUuid.isNotEmpty && batchId==null)) { valid=false; break; }
          lines.add({'cloud_uuid':itemId,'sale_id':null,'product_id':productId,
            'batch_id':batchId,'qty':qty,'unit_price':price,'unit_cost':cost});
          computedTotal += qty*price;
          computedProfit += qty*(price-cost);
        }
        if(!valid || (computedTotal-total).abs()>0.02 ||
            (computedProfit-profit).abs()>0.02) { conflicts++; continue; }

        await db.transaction((txn) async {
          final found=await txn.query('sales',where:'cloud_uuid=?',
              whereArgs:[cloudId],limit:1);
          final local=found.isEmpty ? null : found.first;
          final receiptMatch=await txn.query('sales',where:'receipt_number=?',
              whereArgs:[receipt],limit:1);
          if(local!=null && (local['sync_status'] ?? 'local')!='synced') {
            await _recordConflict(txn,'sales',cloudId,local,remote,
                'Local Sale သည် Sync မပြီးသေးသောကြောင့် Cloud မှတ်တမ်းကို မအစားထိုးပါ');
            conflicts++; return;
          }
          if(local==null && receiptMatch.isNotEmpty) {
            await _recordConflict(txn,'sales',cloudId,receiptMatch.first,remote,
                'Receipt Number တူညီသော Local Sale ရှိနေသည်');
            conflicts++; return;
          }
          int saleId;
          if(local==null) {
            saleId=await txn.insert('sales',{
              'cloud_uuid':cloudId,'created_at':createdAt,'total':total,
              'receipt_number':receipt,'profit':profit,'sync_status':'synced',
              'sync_updated_at':createdAt,
            });
            inserted++;
          } else {
            saleId=(local['id'] as num).toInt();
            final same = _sameTimestamp(local['created_at'], createdAt) &&
                _sameNumber(local['total'], total) &&
                _sameText(local['receipt_number'], receipt) &&
                _sameNumber(local['profit'], profit);
            if (!same) {
              await _recordConflict(txn, 'sales', cloudId, local, remote,
                  'Cloud/Local Sale Header အချက်အလက် မတူညီပါ');
              conflicts++;
              return;
            }
            await _resolveMatchingHeaderConflicts(
              txn,
              entityTypes: const ['sales'],
              cloudId: cloudId,
              reason: 'Cloud/Local Sale Header အချက်အလက် မတူညီပါ',
            );
            unchanged++;
          }
          for(final line in lines) {
            final itemUuid=line['cloud_uuid'] as String;
            final existing=await txn.query('sale_items',where:'cloud_uuid=?',
                whereArgs:[itemUuid],limit:1);
            final itemValues=<String,Object?>{...line,'sale_id':saleId,
              'sync_status':'synced','sync_updated_at':createdAt};
            if(existing.isEmpty) {
              await txn.insert('sale_items',itemValues);
            } else {
              final old=existing.first;
              final same=(old['sale_id'] as num).toInt()==saleId &&
                (old['product_id'] as num).toInt()==line['product_id'] &&
                ((old['qty'] as num).toDouble()-(line['qty'] as num).toDouble()).abs()<0.000001 &&
                ((old['unit_price'] as num).toDouble()-(line['unit_price'] as num).toDouble()).abs()<0.01 &&
                ((old['unit_cost'] as num).toDouble()-(line['unit_cost'] as num).toDouble()).abs()<0.01;
              if(!same) {
                await _recordConflict(txn,'sale_items',itemUuid,old,
                  Map<String,dynamic>.from(line),
                  'Cloud/Local Sale Item အချက်အလက် မတူညီပါ');
                conflicts++;
              }
            }
          }
        });
      }
      if(rows.length<pageSize) break;
      offset+=pageSize;
    }
    return {'status':'completed','received':received,'inserted':inserted,
      'unchanged':unchanged,'conflicts':conflicts};
  }

  /// Restores Cloud purchase vouchers and lines as history only.
  /// Batches are restored separately; this method never adds stock quantity.
  Future<Map<String, dynamic>> pullPurchases({int pageSize = 100}) async {
    final client = Supabase.instance.client;
    final user = client.auth.currentUser;
    if (user == null) throw StateError('Cloud အကောင့် Login ဝင်ထားရန် လိုအပ်သည်');
    final db = await DatabaseHelper.instance.database;
    final stateRows = await db.query('sync_state',
        where: 'key IN (?, ?)', whereArgs: ['pharmacy_id', 'device_uuid']);
    final state = <String,String>{};
    for(final row in stateRows) {
      state[row['key'].toString()] = (row['value'] ?? '').toString();
    }
    final pharmacyId=state['pharmacy_id'] ?? '';
    final deviceId=state['device_uuid'] ?? '';
    if(pharmacyId.isEmpty || deviceId.isEmpty) {
      throw StateError('Pharmacy ID သို့မဟုတ် Device ID မပြည့်စုံပါ');
    }
    final device=await client.from('devices').select('id')
      .eq('id',deviceId).eq('pharmacy_id',pharmacyId)
      .eq('user_id',user.id).maybeSingle();
    if(device==null) throw StateError('ဒီဖုန်း၏ Cloud Device မှတ်ပုံတင်မှု မတွေ့ပါ');

    final productRows=await db.query('products',columns:['id','cloud_uuid']);
    final batchRows=await db.query('batches',columns:['id','cloud_uuid']);
    final supplierRows=await db.query('suppliers',columns:['cloud_uuid','name']);
    final productIds=<String,int>{}, batchIds=<String,int>{};
    final supplierNames=<String,String>{};
    for(final r in productRows) {
      final id=(r['cloud_uuid'] ?? '').toString();
      if(id.isNotEmpty) productIds[id]=(r['id'] as num).toInt();
    }
    for(final r in batchRows) {
      final id=(r['cloud_uuid'] ?? '').toString();
      if(id.isNotEmpty) batchIds[id]=(r['id'] as num).toInt();
    }
    for(final r in supplierRows) {
      final id=(r['cloud_uuid'] ?? '').toString();
      if(id.isNotEmpty) supplierNames[id]=(r['name'] ?? '').toString();
    }

    var received=0, inserted=0, unchanged=0, conflicts=0;
    var offset=0;
    while(true) {
      final List<dynamic> rows=await client.from('purchase_headers')
        .select('id,supplier_id,supplier_name_snapshot,created_at,total,deleted_at,version')
        .eq('pharmacy_id',pharmacyId).order('created_at').order('id')
        .range(offset,offset+pageSize-1);
      for(final value in rows) {
        received++;
        final remote=Map<String,dynamic>.from(value as Map);
        final cloudId=(remote['id'] ?? '').toString();
        final supplierId=(remote['supplier_id'] ?? '').toString();
        final supplierName=supplierId.isEmpty
          ? (remote['supplier_name_snapshot'] ?? '').toString()
          : (supplierNames[supplierId] ?? '');
        final total=(remote['total'] as num?)?.toDouble();
        final createdAt=(remote['created_at'] ?? '').toString();
        if(cloudId.isEmpty || total==null || total<0 || createdAt.isEmpty ||
            (supplierId.isNotEmpty && supplierName.isEmpty)) {
          conflicts++; continue;
        }
        final List<dynamic> lineRows=await client.from('purchase_items')
          .select('id,purchase_id,product_id,batch_id,qty,cost')
          .eq('pharmacy_id',pharmacyId).eq('purchase_id',cloudId).order('id');
        if(lineRows.isEmpty) { conflicts++; continue; }
        final lines=<Map<String,Object?>>[];
        var computedTotal=0.0, valid=true;
        for(final lineValue in lineRows) {
          final line=Map<String,dynamic>.from(lineValue as Map);
          final itemUuid=(line['id'] ?? '').toString();
          final productId=productIds[(line['product_id'] ?? '').toString()];
          final batchUuid=(line['batch_id'] ?? '').toString();
          final batchId=batchUuid.isEmpty ? null : batchIds[batchUuid];
          final qty=(line['qty'] as num?)?.toDouble();
          final cost=(line['cost'] as num?)?.toDouble();
          if(itemUuid.isEmpty || productId==null || qty==null || qty<=0 ||
              cost==null || cost<0 || (batchUuid.isNotEmpty && batchId==null)) {
            valid=false; break;
          }
          lines.add({'cloud_uuid':itemUuid,'product_id':productId,
            'batch_id':batchId,'qty':qty,'cost':cost});
          computedTotal+=qty*cost;
        }
        if(!valid || (computedTotal-total).abs()>0.02) { conflicts++; continue; }

        await db.transaction((txn) async {
          final found=await txn.query('purchase_headers',where:'cloud_uuid=?',
            whereArgs:[cloudId],limit:1);
          final local=found.isEmpty ? null : found.first;
          if(local!=null && (local['sync_status'] ?? 'local')!='synced') {
            await _recordConflict(txn,'purchase_headers',cloudId,local,remote,
              'Local Purchase သည် Sync မပြီးသေးသောကြောင့် Cloud မှတ်တမ်းကို မအစားထိုးပါ');
            conflicts++; return;
          }
          int purchaseId;
          if(local==null) {
            purchaseId=await txn.insert('purchase_headers',{
              'cloud_uuid':cloudId,'supplier':supplierName,'created_at':createdAt,
              'total':total,'sync_status':'synced',
              'sync_version':(remote['version'] as num?)?.toInt() ?? 1,
              'sync_updated_at':createdAt,'deleted_at':remote['deleted_at']?.toString(),
            });
            inserted++;
          } else {
            purchaseId=(local['id'] as num).toInt();
            final same = _sameText(local['supplier'], supplierName) &&
              _sameTimestamp(local['created_at'], createdAt) &&
              _sameNumber(local['total'], total);
            if (!same) {
              await _recordConflict(txn, 'purchase_headers', cloudId, local, remote,
                'Cloud/Local Purchase Header အချက်အလက် မတူညီပါ');
              conflicts++;
              return;
            }
            await _resolveMatchingHeaderConflicts(
              txn,
              entityTypes: const ['purchase_headers', 'purchase_header'],
              cloudId: cloudId,
              reason: 'Cloud/Local Purchase Header အချက်အလက် မတူညီပါ',
            );
            unchanged++;
          }
          for(final line in lines) {
            final itemUuid=line['cloud_uuid'] as String;
            final existing=await txn.query('purchase_items',where:'cloud_uuid=?',
              whereArgs:[itemUuid],limit:1);
            final values=<String,Object?>{...line,'purchase_id':purchaseId,
              'sync_status':'synced','sync_updated_at':createdAt};
            if(existing.isEmpty) {
              await txn.insert('purchase_items',values);
            } else {
              final old=existing.first;
              final same=(old['purchase_id'] as num).toInt()==purchaseId &&
                (old['product_id'] as num).toInt()==line['product_id'] &&
                ((old['qty'] as num).toDouble()-(line['qty'] as num).toDouble()).abs()<0.000001 &&
                ((old['cost'] as num).toDouble()-(line['cost'] as num).toDouble()).abs()<0.01;
              if(!same) {
                await _recordConflict(txn,'purchase_items',itemUuid,old,
                  Map<String,dynamic>.from(line),
                  'Cloud/Local Purchase Item အချက်အလက် မတူညီပါ');
                conflicts++;
              }
            }
          }
        });
      }
      if(rows.length<pageSize) break;
      offset+=pageSize;
    }
    return {'status':'completed','received':received,'inserted':inserted,
      'unchanged':unchanged,'conflicts':conflicts};
  }

  Future<void> _recordConflict(
    Transaction txn,
    String table,
    String cloudId,
    Map<String, Object?> local,
    Map<String, dynamic> remote,
    String reason,
  ) async {
    // Keep one open conflict per entity/reason. Repeated catalogue pulls should
    // not create an unbounded list of identical unresolved conflicts.
    final existing = await txn.query(
      'sync_conflicts',
      columns: ['id'],
      where: 'entity_type = ? AND entity_uuid = ? AND reason = ? AND resolved_at IS NULL',
      whereArgs: [table, cloudId, reason],
      limit: 1,
    );
    if (existing.isNotEmpty) return;

    await txn.insert('sync_conflicts', {
      'operation_uuid': const Uuid().v4(),
      'entity_type': table,
      'entity_uuid': cloudId,
      'local_payload': jsonEncode(local),
      'server_payload': jsonEncode(remote),
      'reason': reason,
      'created_at': DateTime.now().toUtc().toIso8601String(),
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
  }
}
, caseSensitive: false)
          .hasMatch(right);
      if (!localHasZone && remoteIsUtc) {
        final remoteWallTime = right.replaceFirst(
          RegExp(r'(?:[zZ]|[+]00:00)
  }

  bool _sameNumber(Object? local, Object? remote, {double tolerance = 0.02}) {
    final left = local is num ? local.toDouble() : double.tryParse((local ?? '').toString());
    final right = remote is num ? remote.toDouble() : double.tryParse((remote ?? '').toString());
    if (left == null || right == null) return left == right;
    return (left - right).abs() < tolerance;
  }

  bool _sameText(Object? local, Object? remote) =>
      (local ?? '').toString().trim() == (remote ?? '').toString().trim();

  /// Keep conflict history, but close an old header conflict only after the
  /// current synced local row has been proven equivalent to the Cloud row.
  Future<void> _resolveMatchingHeaderConflicts(
    Transaction txn, {
    required List<String> entityTypes,
    required String cloudId,
    required String reason,
  }) async {
    if (entityTypes.isEmpty || cloudId.isEmpty) return;
    final placeholders = List.filled(entityTypes.length, '?').join(',');
    await txn.rawUpdate(
      'UPDATE sync_conflicts SET resolved_at = ? '
      'WHERE entity_uuid = ? AND resolved_at IS NULL '
      'AND entity_type IN ($placeholders) AND reason = ?',
      [
        DateTime.now().toUtc().toIso8601String(),
        cloudId,
        ...entityTypes,
        reason,
      ],
    );
  }

  /// Restores Cloud sales and their immutable line-item history.
  /// It never changes batch quantities or replays stock movements.
  Future<Map<String, dynamic>> pullSales({int pageSize = 100}) async {
    final client = Supabase.instance.client;
    final user = client.auth.currentUser;
    if (user == null) throw StateError('Cloud အကောင့် Login ဝင်ထားရန် လိုအပ်သည်');
    final db = await DatabaseHelper.instance.database;
    final stateRows = await db.query('sync_state',
        where: 'key IN (?, ?)', whereArgs: ['pharmacy_id', 'device_uuid']);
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
    if (device == null) throw StateError('ဒီဖုန်း၏ Cloud Device မှတ်ပုံတင်မှု မတွေ့ပါ');

    final productRows = await db.query('products', columns: ['id','cloud_uuid']);
    final batchRows = await db.query('batches', columns: ['id','cloud_uuid']);
    final productIds = <String,int>{};
    final batchIds = <String,int>{};
    for (final r in productRows) {
      final id = (r['cloud_uuid'] ?? '').toString();
      if (id.isNotEmpty) productIds[id] = (r['id'] as num).toInt();
    }
    for (final r in batchRows) {
      final id = (r['cloud_uuid'] ?? '').toString();
      if (id.isNotEmpty) batchIds[id] = (r['id'] as num).toInt();
    }

    var received=0, inserted=0, unchanged=0, conflicts=0;
    var offset=0;
    while (true) {
      final List<dynamic> rows = await client.from('sales')
          .select('id,created_at,total,receipt_number,profit,sync_state')
          .eq('pharmacy_id', pharmacyId).order('created_at').order('id')
          .range(offset, offset + pageSize - 1);
      for (final value in rows) {
        received++;
        final remote = Map<String,dynamic>.from(value as Map);
        final cloudId = (remote['id'] ?? '').toString();
        final receipt = (remote['receipt_number'] ?? '').toString().trim();
        final total = (remote['total'] as num?)?.toDouble();
        final profit = (remote['profit'] as num?)?.toDouble();
        final createdAt = (remote['created_at'] ?? '').toString();
        if (cloudId.isEmpty || receipt.isEmpty || total == null || total < 0 ||
            profit == null || createdAt.isEmpty ||
            (remote['sync_state'] ?? 'confirmed') != 'confirmed') {
          conflicts++; continue;
        }
        final List<dynamic> lineRows = await client.from('sale_items')
            .select('id,sale_id,product_id,batch_id,qty,unit_price,unit_cost')
            .eq('pharmacy_id', pharmacyId).eq('sale_id', cloudId).order('id');
        if (lineRows.isEmpty) { conflicts++; continue; }
        final lines = <Map<String,Object?>>[];
        var computedTotal=0.0, computedProfit=0.0;
        var valid=true;
        for (final lineValue in lineRows) {
          final line=Map<String,dynamic>.from(lineValue as Map);
          final itemId=(line['id'] ?? '').toString();
          final productId=productIds[(line['product_id'] ?? '').toString()];
          final batchUuid=(line['batch_id'] ?? '').toString();
          final batchId=batchUuid.isEmpty ? null : batchIds[batchUuid];
          final qty=(line['qty'] as num?)?.toDouble();
          final price=(line['unit_price'] as num?)?.toDouble();
          final cost=(line['unit_cost'] as num?)?.toDouble();
          if(itemId.isEmpty || productId==null || qty==null || qty<=0 ||
              price==null || price<0 || cost==null || cost<0 ||
              (batchUuid.isNotEmpty && batchId==null)) { valid=false; break; }
          lines.add({'cloud_uuid':itemId,'sale_id':null,'product_id':productId,
            'batch_id':batchId,'qty':qty,'unit_price':price,'unit_cost':cost});
          computedTotal += qty*price;
          computedProfit += qty*(price-cost);
        }
        if(!valid || (computedTotal-total).abs()>0.02 ||
            (computedProfit-profit).abs()>0.02) { conflicts++; continue; }

        await db.transaction((txn) async {
          final found=await txn.query('sales',where:'cloud_uuid=?',
              whereArgs:[cloudId],limit:1);
          final local=found.isEmpty ? null : found.first;
          final receiptMatch=await txn.query('sales',where:'receipt_number=?',
              whereArgs:[receipt],limit:1);
          if(local!=null && (local['sync_status'] ?? 'local')!='synced') {
            await _recordConflict(txn,'sales',cloudId,local,remote,
                'Local Sale သည် Sync မပြီးသေးသောကြောင့် Cloud မှတ်တမ်းကို မအစားထိုးပါ');
            conflicts++; return;
          }
          if(local==null && receiptMatch.isNotEmpty) {
            await _recordConflict(txn,'sales',cloudId,receiptMatch.first,remote,
                'Receipt Number တူညီသော Local Sale ရှိနေသည်');
            conflicts++; return;
          }
          int saleId;
          if(local==null) {
            saleId=await txn.insert('sales',{
              'cloud_uuid':cloudId,'created_at':createdAt,'total':total,
              'receipt_number':receipt,'profit':profit,'sync_status':'synced',
              'sync_updated_at':createdAt,
            });
            inserted++;
          } else {
            saleId=(local['id'] as num).toInt();
            final same = _sameTimestamp(local['created_at'], createdAt) &&
                _sameNumber(local['total'], total) &&
                _sameText(local['receipt_number'], receipt) &&
                _sameNumber(local['profit'], profit);
            if (!same) {
              await _recordConflict(txn, 'sales', cloudId, local, remote,
                  'Cloud/Local Sale Header အချက်အလက် မတူညီပါ');
              conflicts++;
              return;
            }
            await _resolveMatchingHeaderConflicts(
              txn,
              entityTypes: const ['sales'],
              cloudId: cloudId,
              reason: 'Cloud/Local Sale Header အချက်အလက် မတူညီပါ',
            );
            unchanged++;
          }
          for(final line in lines) {
            final itemUuid=line['cloud_uuid'] as String;
            final existing=await txn.query('sale_items',where:'cloud_uuid=?',
                whereArgs:[itemUuid],limit:1);
            final itemValues=<String,Object?>{...line,'sale_id':saleId,
              'sync_status':'synced','sync_updated_at':createdAt};
            if(existing.isEmpty) {
              await txn.insert('sale_items',itemValues);
            } else {
              final old=existing.first;
              final same=(old['sale_id'] as num).toInt()==saleId &&
                (old['product_id'] as num).toInt()==line['product_id'] &&
                ((old['qty'] as num).toDouble()-(line['qty'] as num).toDouble()).abs()<0.000001 &&
                ((old['unit_price'] as num).toDouble()-(line['unit_price'] as num).toDouble()).abs()<0.01 &&
                ((old['unit_cost'] as num).toDouble()-(line['unit_cost'] as num).toDouble()).abs()<0.01;
              if(!same) {
                await _recordConflict(txn,'sale_items',itemUuid,old,
                  Map<String,dynamic>.from(line),
                  'Cloud/Local Sale Item အချက်အလက် မတူညီပါ');
                conflicts++;
              }
            }
          }
        });
      }
      if(rows.length<pageSize) break;
      offset+=pageSize;
    }
    return {'status':'completed','received':received,'inserted':inserted,
      'unchanged':unchanged,'conflicts':conflicts};
  }

  /// Restores Cloud purchase vouchers and lines as history only.
  /// Batches are restored separately; this method never adds stock quantity.
  Future<Map<String, dynamic>> pullPurchases({int pageSize = 100}) async {
    final client = Supabase.instance.client;
    final user = client.auth.currentUser;
    if (user == null) throw StateError('Cloud အကောင့် Login ဝင်ထားရန် လိုအပ်သည်');
    final db = await DatabaseHelper.instance.database;
    final stateRows = await db.query('sync_state',
        where: 'key IN (?, ?)', whereArgs: ['pharmacy_id', 'device_uuid']);
    final state = <String,String>{};
    for(final row in stateRows) {
      state[row['key'].toString()] = (row['value'] ?? '').toString();
    }
    final pharmacyId=state['pharmacy_id'] ?? '';
    final deviceId=state['device_uuid'] ?? '';
    if(pharmacyId.isEmpty || deviceId.isEmpty) {
      throw StateError('Pharmacy ID သို့မဟုတ် Device ID မပြည့်စုံပါ');
    }
    final device=await client.from('devices').select('id')
      .eq('id',deviceId).eq('pharmacy_id',pharmacyId)
      .eq('user_id',user.id).maybeSingle();
    if(device==null) throw StateError('ဒီဖုန်း၏ Cloud Device မှတ်ပုံတင်မှု မတွေ့ပါ');

    final productRows=await db.query('products',columns:['id','cloud_uuid']);
    final batchRows=await db.query('batches',columns:['id','cloud_uuid']);
    final supplierRows=await db.query('suppliers',columns:['cloud_uuid','name']);
    final productIds=<String,int>{}, batchIds=<String,int>{};
    final supplierNames=<String,String>{};
    for(final r in productRows) {
      final id=(r['cloud_uuid'] ?? '').toString();
      if(id.isNotEmpty) productIds[id]=(r['id'] as num).toInt();
    }
    for(final r in batchRows) {
      final id=(r['cloud_uuid'] ?? '').toString();
      if(id.isNotEmpty) batchIds[id]=(r['id'] as num).toInt();
    }
    for(final r in supplierRows) {
      final id=(r['cloud_uuid'] ?? '').toString();
      if(id.isNotEmpty) supplierNames[id]=(r['name'] ?? '').toString();
    }

    var received=0, inserted=0, unchanged=0, conflicts=0;
    var offset=0;
    while(true) {
      final List<dynamic> rows=await client.from('purchase_headers')
        .select('id,supplier_id,supplier_name_snapshot,created_at,total,deleted_at,version')
        .eq('pharmacy_id',pharmacyId).order('created_at').order('id')
        .range(offset,offset+pageSize-1);
      for(final value in rows) {
        received++;
        final remote=Map<String,dynamic>.from(value as Map);
        final cloudId=(remote['id'] ?? '').toString();
        final supplierId=(remote['supplier_id'] ?? '').toString();
        final supplierName=supplierId.isEmpty
          ? (remote['supplier_name_snapshot'] ?? '').toString()
          : (supplierNames[supplierId] ?? '');
        final total=(remote['total'] as num?)?.toDouble();
        final createdAt=(remote['created_at'] ?? '').toString();
        if(cloudId.isEmpty || total==null || total<0 || createdAt.isEmpty ||
            (supplierId.isNotEmpty && supplierName.isEmpty)) {
          conflicts++; continue;
        }
        final List<dynamic> lineRows=await client.from('purchase_items')
          .select('id,purchase_id,product_id,batch_id,qty,cost')
          .eq('pharmacy_id',pharmacyId).eq('purchase_id',cloudId).order('id');
        if(lineRows.isEmpty) { conflicts++; continue; }
        final lines=<Map<String,Object?>>[];
        var computedTotal=0.0, valid=true;
        for(final lineValue in lineRows) {
          final line=Map<String,dynamic>.from(lineValue as Map);
          final itemUuid=(line['id'] ?? '').toString();
          final productId=productIds[(line['product_id'] ?? '').toString()];
          final batchUuid=(line['batch_id'] ?? '').toString();
          final batchId=batchUuid.isEmpty ? null : batchIds[batchUuid];
          final qty=(line['qty'] as num?)?.toDouble();
          final cost=(line['cost'] as num?)?.toDouble();
          if(itemUuid.isEmpty || productId==null || qty==null || qty<=0 ||
              cost==null || cost<0 || (batchUuid.isNotEmpty && batchId==null)) {
            valid=false; break;
          }
          lines.add({'cloud_uuid':itemUuid,'product_id':productId,
            'batch_id':batchId,'qty':qty,'cost':cost});
          computedTotal+=qty*cost;
        }
        if(!valid || (computedTotal-total).abs()>0.02) { conflicts++; continue; }

        await db.transaction((txn) async {
          final found=await txn.query('purchase_headers',where:'cloud_uuid=?',
            whereArgs:[cloudId],limit:1);
          final local=found.isEmpty ? null : found.first;
          if(local!=null && (local['sync_status'] ?? 'local')!='synced') {
            await _recordConflict(txn,'purchase_headers',cloudId,local,remote,
              'Local Purchase သည် Sync မပြီးသေးသောကြောင့် Cloud မှတ်တမ်းကို မအစားထိုးပါ');
            conflicts++; return;
          }
          int purchaseId;
          if(local==null) {
            purchaseId=await txn.insert('purchase_headers',{
              'cloud_uuid':cloudId,'supplier':supplierName,'created_at':createdAt,
              'total':total,'sync_status':'synced',
              'sync_version':(remote['version'] as num?)?.toInt() ?? 1,
              'sync_updated_at':createdAt,'deleted_at':remote['deleted_at']?.toString(),
            });
            inserted++;
          } else {
            purchaseId=(local['id'] as num).toInt();
            final same = _sameText(local['supplier'], supplierName) &&
              _sameTimestamp(local['created_at'], createdAt) &&
              _sameNumber(local['total'], total);
            if (!same) {
              await _recordConflict(txn, 'purchase_headers', cloudId, local, remote,
                'Cloud/Local Purchase Header အချက်အလက် မတူညီပါ');
              conflicts++;
              return;
            }
            await _resolveMatchingHeaderConflicts(
              txn,
              entityTypes: const ['purchase_headers', 'purchase_header'],
              cloudId: cloudId,
              reason: 'Cloud/Local Purchase Header အချက်အလက် မတူညီပါ',
            );
            unchanged++;
          }
          for(final line in lines) {
            final itemUuid=line['cloud_uuid'] as String;
            final existing=await txn.query('purchase_items',where:'cloud_uuid=?',
              whereArgs:[itemUuid],limit:1);
            final values=<String,Object?>{...line,'purchase_id':purchaseId,
              'sync_status':'synced','sync_updated_at':createdAt};
            if(existing.isEmpty) {
              await txn.insert('purchase_items',values);
            } else {
              final old=existing.first;
              final same=(old['purchase_id'] as num).toInt()==purchaseId &&
                (old['product_id'] as num).toInt()==line['product_id'] &&
                ((old['qty'] as num).toDouble()-(line['qty'] as num).toDouble()).abs()<0.000001 &&
                ((old['cost'] as num).toDouble()-(line['cost'] as num).toDouble()).abs()<0.01;
              if(!same) {
                await _recordConflict(txn,'purchase_items',itemUuid,old,
                  Map<String,dynamic>.from(line),
                  'Cloud/Local Purchase Item အချက်အလက် မတူညီပါ');
                conflicts++;
              }
            }
          }
        });
      }
      if(rows.length<pageSize) break;
      offset+=pageSize;
    }
    return {'status':'completed','received':received,'inserted':inserted,
      'unchanged':unchanged,'conflicts':conflicts};
  }

  Future<void> _recordConflict(
    Transaction txn,
    String table,
    String cloudId,
    Map<String, Object?> local,
    Map<String, dynamic> remote,
    String reason,
  ) async {
    // Keep one open conflict per entity/reason. Repeated catalogue pulls should
    // not create an unbounded list of identical unresolved conflicts.
    final existing = await txn.query(
      'sync_conflicts',
      columns: ['id'],
      where: 'entity_type = ? AND entity_uuid = ? AND reason = ? AND resolved_at IS NULL',
      whereArgs: [table, cloudId, reason],
      limit: 1,
    );
    if (existing.isNotEmpty) return;

    await txn.insert('sync_conflicts', {
      'operation_uuid': const Uuid().v4(),
      'entity_type': table,
      'entity_uuid': cloudId,
      'local_payload': jsonEncode(local),
      'server_payload': jsonEncode(remote),
      'reason': reason,
      'created_at': DateTime.now().toUtc().toIso8601String(),
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
  }
}
, caseSensitive: false), '');
        if (left == remoteWallTime) return true;
      }
      return false;
    }
    return left == right;
  }

  bool _sameNumber(Object? local, Object? remote, {double tolerance = 0.02}) {
    final left = local is num ? local.toDouble() : double.tryParse((local ?? '').toString());
    final right = remote is num ? remote.toDouble() : double.tryParse((remote ?? '').toString());
    if (left == null || right == null) return left == right;
    return (left - right).abs() < tolerance;
  }

  bool _sameText(Object? local, Object? remote) =>
      (local ?? '').toString().trim() == (remote ?? '').toString().trim();

  /// Keep conflict history, but close an old header conflict only after the
  /// current synced local row has been proven equivalent to the Cloud row.
  Future<void> _resolveMatchingHeaderConflicts(
    Transaction txn, {
    required List<String> entityTypes,
    required String cloudId,
    required String reason,
  }) async {
    if (entityTypes.isEmpty || cloudId.isEmpty) return;
    final placeholders = List.filled(entityTypes.length, '?').join(',');
    await txn.rawUpdate(
      'UPDATE sync_conflicts SET resolved_at = ? '
      'WHERE entity_uuid = ? AND resolved_at IS NULL '
      'AND entity_type IN ($placeholders) AND reason = ?',
      [
        DateTime.now().toUtc().toIso8601String(),
        cloudId,
        ...entityTypes,
        reason,
      ],
    );
  }

  /// Restores Cloud sales and their immutable line-item history.
  /// It never changes batch quantities or replays stock movements.
  Future<Map<String, dynamic>> pullSales({int pageSize = 100}) async {
    final client = Supabase.instance.client;
    final user = client.auth.currentUser;
    if (user == null) throw StateError('Cloud အကောင့် Login ဝင်ထားရန် လိုအပ်သည်');
    final db = await DatabaseHelper.instance.database;
    final stateRows = await db.query('sync_state',
        where: 'key IN (?, ?)', whereArgs: ['pharmacy_id', 'device_uuid']);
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
    if (device == null) throw StateError('ဒီဖုန်း၏ Cloud Device မှတ်ပုံတင်မှု မတွေ့ပါ');

    final productRows = await db.query('products', columns: ['id','cloud_uuid']);
    final batchRows = await db.query('batches', columns: ['id','cloud_uuid']);
    final productIds = <String,int>{};
    final batchIds = <String,int>{};
    for (final r in productRows) {
      final id = (r['cloud_uuid'] ?? '').toString();
      if (id.isNotEmpty) productIds[id] = (r['id'] as num).toInt();
    }
    for (final r in batchRows) {
      final id = (r['cloud_uuid'] ?? '').toString();
      if (id.isNotEmpty) batchIds[id] = (r['id'] as num).toInt();
    }

    var received=0, inserted=0, unchanged=0, conflicts=0;
    var offset=0;
    while (true) {
      final List<dynamic> rows = await client.from('sales')
          .select('id,created_at,total,receipt_number,profit,sync_state')
          .eq('pharmacy_id', pharmacyId).order('created_at').order('id')
          .range(offset, offset + pageSize - 1);
      for (final value in rows) {
        received++;
        final remote = Map<String,dynamic>.from(value as Map);
        final cloudId = (remote['id'] ?? '').toString();
        final receipt = (remote['receipt_number'] ?? '').toString().trim();
        final total = (remote['total'] as num?)?.toDouble();
        final profit = (remote['profit'] as num?)?.toDouble();
        final createdAt = (remote['created_at'] ?? '').toString();
        if (cloudId.isEmpty || receipt.isEmpty || total == null || total < 0 ||
            profit == null || createdAt.isEmpty ||
            (remote['sync_state'] ?? 'confirmed') != 'confirmed') {
          conflicts++; continue;
        }
        final List<dynamic> lineRows = await client.from('sale_items')
            .select('id,sale_id,product_id,batch_id,qty,unit_price,unit_cost')
            .eq('pharmacy_id', pharmacyId).eq('sale_id', cloudId).order('id');
        if (lineRows.isEmpty) { conflicts++; continue; }
        final lines = <Map<String,Object?>>[];
        var computedTotal=0.0, computedProfit=0.0;
        var valid=true;
        for (final lineValue in lineRows) {
          final line=Map<String,dynamic>.from(lineValue as Map);
          final itemId=(line['id'] ?? '').toString();
          final productId=productIds[(line['product_id'] ?? '').toString()];
          final batchUuid=(line['batch_id'] ?? '').toString();
          final batchId=batchUuid.isEmpty ? null : batchIds[batchUuid];
          final qty=(line['qty'] as num?)?.toDouble();
          final price=(line['unit_price'] as num?)?.toDouble();
          final cost=(line['unit_cost'] as num?)?.toDouble();
          if(itemId.isEmpty || productId==null || qty==null || qty<=0 ||
              price==null || price<0 || cost==null || cost<0 ||
              (batchUuid.isNotEmpty && batchId==null)) { valid=false; break; }
          lines.add({'cloud_uuid':itemId,'sale_id':null,'product_id':productId,
            'batch_id':batchId,'qty':qty,'unit_price':price,'unit_cost':cost});
          computedTotal += qty*price;
          computedProfit += qty*(price-cost);
        }
        if(!valid || (computedTotal-total).abs()>0.02 ||
            (computedProfit-profit).abs()>0.02) { conflicts++; continue; }

        await db.transaction((txn) async {
          final found=await txn.query('sales',where:'cloud_uuid=?',
              whereArgs:[cloudId],limit:1);
          final local=found.isEmpty ? null : found.first;
          final receiptMatch=await txn.query('sales',where:'receipt_number=?',
              whereArgs:[receipt],limit:1);
          if(local!=null && (local['sync_status'] ?? 'local')!='synced') {
            await _recordConflict(txn,'sales',cloudId,local,remote,
                'Local Sale သည် Sync မပြီးသေးသောကြောင့် Cloud မှတ်တမ်းကို မအစားထိုးပါ');
            conflicts++; return;
          }
          if(local==null && receiptMatch.isNotEmpty) {
            await _recordConflict(txn,'sales',cloudId,receiptMatch.first,remote,
                'Receipt Number တူညီသော Local Sale ရှိနေသည်');
            conflicts++; return;
          }
          int saleId;
          if(local==null) {
            saleId=await txn.insert('sales',{
              'cloud_uuid':cloudId,'created_at':createdAt,'total':total,
              'receipt_number':receipt,'profit':profit,'sync_status':'synced',
              'sync_updated_at':createdAt,
            });
            inserted++;
          } else {
            saleId=(local['id'] as num).toInt();
            final same = _sameTimestamp(local['created_at'], createdAt) &&
                _sameNumber(local['total'], total) &&
                _sameText(local['receipt_number'], receipt) &&
                _sameNumber(local['profit'], profit);
            if (!same) {
              await _recordConflict(txn, 'sales', cloudId, local, remote,
                  'Cloud/Local Sale Header အချက်အလက် မတူညီပါ');
              conflicts++;
              return;
            }
            await _resolveMatchingHeaderConflicts(
              txn,
              entityTypes: const ['sales'],
              cloudId: cloudId,
              reason: 'Cloud/Local Sale Header အချက်အလက် မတူညီပါ',
            );
            unchanged++;
          }
          for(final line in lines) {
            final itemUuid=line['cloud_uuid'] as String;
            final existing=await txn.query('sale_items',where:'cloud_uuid=?',
                whereArgs:[itemUuid],limit:1);
            final itemValues=<String,Object?>{...line,'sale_id':saleId,
              'sync_status':'synced','sync_updated_at':createdAt};
            if(existing.isEmpty) {
              await txn.insert('sale_items',itemValues);
            } else {
              final old=existing.first;
              final same=(old['sale_id'] as num).toInt()==saleId &&
                (old['product_id'] as num).toInt()==line['product_id'] &&
                ((old['qty'] as num).toDouble()-(line['qty'] as num).toDouble()).abs()<0.000001 &&
                ((old['unit_price'] as num).toDouble()-(line['unit_price'] as num).toDouble()).abs()<0.01 &&
                ((old['unit_cost'] as num).toDouble()-(line['unit_cost'] as num).toDouble()).abs()<0.01;
              if(!same) {
                await _recordConflict(txn,'sale_items',itemUuid,old,
                  Map<String,dynamic>.from(line),
                  'Cloud/Local Sale Item အချက်အလက် မတူညီပါ');
                conflicts++;
              }
            }
          }
        });
      }
      if(rows.length<pageSize) break;
      offset+=pageSize;
    }
    return {'status':'completed','received':received,'inserted':inserted,
      'unchanged':unchanged,'conflicts':conflicts};
  }

  /// Restores Cloud purchase vouchers and lines as history only.
  /// Batches are restored separately; this method never adds stock quantity.
  Future<Map<String, dynamic>> pullPurchases({int pageSize = 100}) async {
    final client = Supabase.instance.client;
    final user = client.auth.currentUser;
    if (user == null) throw StateError('Cloud အကောင့် Login ဝင်ထားရန် လိုအပ်သည်');
    final db = await DatabaseHelper.instance.database;
    final stateRows = await db.query('sync_state',
        where: 'key IN (?, ?)', whereArgs: ['pharmacy_id', 'device_uuid']);
    final state = <String,String>{};
    for(final row in stateRows) {
      state[row['key'].toString()] = (row['value'] ?? '').toString();
    }
    final pharmacyId=state['pharmacy_id'] ?? '';
    final deviceId=state['device_uuid'] ?? '';
    if(pharmacyId.isEmpty || deviceId.isEmpty) {
      throw StateError('Pharmacy ID သို့မဟုတ် Device ID မပြည့်စုံပါ');
    }
    final device=await client.from('devices').select('id')
      .eq('id',deviceId).eq('pharmacy_id',pharmacyId)
      .eq('user_id',user.id).maybeSingle();
    if(device==null) throw StateError('ဒီဖုန်း၏ Cloud Device မှတ်ပုံတင်မှု မတွေ့ပါ');

    final productRows=await db.query('products',columns:['id','cloud_uuid']);
    final batchRows=await db.query('batches',columns:['id','cloud_uuid']);
    final supplierRows=await db.query('suppliers',columns:['cloud_uuid','name']);
    final productIds=<String,int>{}, batchIds=<String,int>{};
    final supplierNames=<String,String>{};
    for(final r in productRows) {
      final id=(r['cloud_uuid'] ?? '').toString();
      if(id.isNotEmpty) productIds[id]=(r['id'] as num).toInt();
    }
    for(final r in batchRows) {
      final id=(r['cloud_uuid'] ?? '').toString();
      if(id.isNotEmpty) batchIds[id]=(r['id'] as num).toInt();
    }
    for(final r in supplierRows) {
      final id=(r['cloud_uuid'] ?? '').toString();
      if(id.isNotEmpty) supplierNames[id]=(r['name'] ?? '').toString();
    }

    var received=0, inserted=0, unchanged=0, conflicts=0;
    var offset=0;
    while(true) {
      final List<dynamic> rows=await client.from('purchase_headers')
        .select('id,supplier_id,supplier_name_snapshot,created_at,total,deleted_at,version')
        .eq('pharmacy_id',pharmacyId).order('created_at').order('id')
        .range(offset,offset+pageSize-1);
      for(final value in rows) {
        received++;
        final remote=Map<String,dynamic>.from(value as Map);
        final cloudId=(remote['id'] ?? '').toString();
        final supplierId=(remote['supplier_id'] ?? '').toString();
        final supplierName=supplierId.isEmpty
          ? (remote['supplier_name_snapshot'] ?? '').toString()
          : (supplierNames[supplierId] ?? '');
        final total=(remote['total'] as num?)?.toDouble();
        final createdAt=(remote['created_at'] ?? '').toString();
        if(cloudId.isEmpty || total==null || total<0 || createdAt.isEmpty ||
            (supplierId.isNotEmpty && supplierName.isEmpty)) {
          conflicts++; continue;
        }
        final List<dynamic> lineRows=await client.from('purchase_items')
          .select('id,purchase_id,product_id,batch_id,qty,cost')
          .eq('pharmacy_id',pharmacyId).eq('purchase_id',cloudId).order('id');
        if(lineRows.isEmpty) { conflicts++; continue; }
        final lines=<Map<String,Object?>>[];
        var computedTotal=0.0, valid=true;
        for(final lineValue in lineRows) {
          final line=Map<String,dynamic>.from(lineValue as Map);
          final itemUuid=(line['id'] ?? '').toString();
          final productId=productIds[(line['product_id'] ?? '').toString()];
          final batchUuid=(line['batch_id'] ?? '').toString();
          final batchId=batchUuid.isEmpty ? null : batchIds[batchUuid];
          final qty=(line['qty'] as num?)?.toDouble();
          final cost=(line['cost'] as num?)?.toDouble();
          if(itemUuid.isEmpty || productId==null || qty==null || qty<=0 ||
              cost==null || cost<0 || (batchUuid.isNotEmpty && batchId==null)) {
            valid=false; break;
          }
          lines.add({'cloud_uuid':itemUuid,'product_id':productId,
            'batch_id':batchId,'qty':qty,'cost':cost});
          computedTotal+=qty*cost;
        }
        if(!valid || (computedTotal-total).abs()>0.02) { conflicts++; continue; }

        await db.transaction((txn) async {
          final found=await txn.query('purchase_headers',where:'cloud_uuid=?',
            whereArgs:[cloudId],limit:1);
          final local=found.isEmpty ? null : found.first;
          if(local!=null && (local['sync_status'] ?? 'local')!='synced') {
            await _recordConflict(txn,'purchase_headers',cloudId,local,remote,
              'Local Purchase သည် Sync မပြီးသေးသောကြောင့် Cloud မှတ်တမ်းကို မအစားထိုးပါ');
            conflicts++; return;
          }
          int purchaseId;
          if(local==null) {
            purchaseId=await txn.insert('purchase_headers',{
              'cloud_uuid':cloudId,'supplier':supplierName,'created_at':createdAt,
              'total':total,'sync_status':'synced',
              'sync_version':(remote['version'] as num?)?.toInt() ?? 1,
              'sync_updated_at':createdAt,'deleted_at':remote['deleted_at']?.toString(),
            });
            inserted++;
          } else {
            purchaseId=(local['id'] as num).toInt();
            final same = _sameText(local['supplier'], supplierName) &&
              _sameTimestamp(local['created_at'], createdAt) &&
              _sameNumber(local['total'], total);
            if (!same) {
              await _recordConflict(txn, 'purchase_headers', cloudId, local, remote,
                'Cloud/Local Purchase Header အချက်အလက် မတူညီပါ');
              conflicts++;
              return;
            }
            await _resolveMatchingHeaderConflicts(
              txn,
              entityTypes: const ['purchase_headers', 'purchase_header'],
              cloudId: cloudId,
              reason: 'Cloud/Local Purchase Header အချက်အလက် မတူညီပါ',
            );
            unchanged++;
          }
          for(final line in lines) {
            final itemUuid=line['cloud_uuid'] as String;
            final existing=await txn.query('purchase_items',where:'cloud_uuid=?',
              whereArgs:[itemUuid],limit:1);
            final values=<String,Object?>{...line,'purchase_id':purchaseId,
              'sync_status':'synced','sync_updated_at':createdAt};
            if(existing.isEmpty) {
              await txn.insert('purchase_items',values);
            } else {
              final old=existing.first;
              final same=(old['purchase_id'] as num).toInt()==purchaseId &&
                (old['product_id'] as num).toInt()==line['product_id'] &&
                ((old['qty'] as num).toDouble()-(line['qty'] as num).toDouble()).abs()<0.000001 &&
                ((old['cost'] as num).toDouble()-(line['cost'] as num).toDouble()).abs()<0.01;
              if(!same) {
                await _recordConflict(txn,'purchase_items',itemUuid,old,
                  Map<String,dynamic>.from(line),
                  'Cloud/Local Purchase Item အချက်အလက် မတူညီပါ');
                conflicts++;
              }
            }
          }
        });
      }
      if(rows.length<pageSize) break;
      offset+=pageSize;
    }
    return {'status':'completed','received':received,'inserted':inserted,
      'unchanged':unchanged,'conflicts':conflicts};
  }

  Future<void> _recordConflict(
    Transaction txn,
    String table,
    String cloudId,
    Map<String, Object?> local,
    Map<String, dynamic> remote,
    String reason,
  ) async {
    // Keep one open conflict per entity/reason. Repeated catalogue pulls should
    // not create an unbounded list of identical unresolved conflicts.
    final existing = await txn.query(
      'sync_conflicts',
      columns: ['id'],
      where: 'entity_type = ? AND entity_uuid = ? AND reason = ? AND resolved_at IS NULL',
      whereArgs: [table, cloudId, reason],
      limit: 1,
    );
    if (existing.isNotEmpty) return;

    await txn.insert('sync_conflicts', {
      'operation_uuid': const Uuid().v4(),
      'entity_type': table,
      'entity_uuid': cloudId,
      'local_payload': jsonEncode(local),
      'server_payload': jsonEncode(remote),
      'reason': reason,
      'created_at': DateTime.now().toUtc().toIso8601String(),
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
  }
}

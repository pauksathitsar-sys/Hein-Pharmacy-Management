import 'package:sqflite/sqflite.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import '../database/database_helper.dart';

/// Uploads only the catalogue tables. Sales, purchases, expenses and stock
/// movement history are deliberately excluded from this first sync phase.
class CatalogueSyncService {
  /// PostgreSQL DATE rejects impossible calendar dates such as 2027-04-31.
  /// Validate locally so the user can identify and correct the exact batch
  /// before any catalogue data is sent to Cloud.
  static String? _invalidDate(String? value) {
    final text = (value ?? '').trim();
    if (text.isEmpty) return null;
    final match = RegExp(r'^(\\d{4})-(\\d{1,2})-(\\d{1,2})
  CatalogueSyncService._();
  static final instance = CatalogueSyncService._();

  Future<Map<String, int>> preview() async {
    final db = await DatabaseHelper.instance.database;
    Future<int> count(String table) async =>
        Sqflite.firstIntValue(await db.rawQuery('SELECT COUNT(*) FROM $table')) ?? 0;
    return {
      'suppliers': await count('suppliers'),
      'products': await count('products'),
      'batches': await count('batches'),
    };
  }

  Future<Map<String, dynamic>> uploadCatalogue() async {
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
      throw StateError('Cloud ဆေးဆိုင် သို့မဟုတ် Device ID မတွေ့ပါ');
    }

    // Read and validate the entire bundle before sending anything.
    final suppliers = await db.query('suppliers', orderBy: 'id');
    final products = await db.query('products', orderBy: 'id');
    final batches = await db.query('batches', orderBy: 'id');
    final supplierByName = <String, String>{};
    final supplierPayload = <Map<String, dynamic>>[];
    for (final row in suppliers) {
      final id = (row['cloud_uuid'] ?? '').toString();
      final name = (row['name'] ?? '').toString().trim();
      if (id.isEmpty || name.isEmpty) {
        throw StateError('Supplier UUID သို့မဟုတ် အမည် မပြည့်စုံပါ');
      }
      supplierByName[name.toLowerCase()] = id;
      supplierPayload.add({
        'id': id, 'name': name, 'phone': row['phone'],
        'address': row['address'], 'note': row['note'],
        'created_at': row['created_at'],
      });
    }

    final productIds = <int, String>{};
    final productPayload = <Map<String, dynamic>>[];
    for (final row in products) {
      final localId = (row['id'] as num).toInt();
      final id = (row['cloud_uuid'] ?? '').toString();
      final name = (row['name'] ?? '').toString().trim();
      final nameKey = (row['name_key'] ?? '').toString().trim();
      if (id.isEmpty || name.isEmpty || nameKey.isEmpty) {
        throw StateError('ဆေးအချက်အလက် UUID/အမည် မပြည့်စုံပါ (ID: $localId)');
      }
      productIds[localId] = id;
      productPayload.add({
        'id': id, 'name': name, 'name_key': nameKey,
        'barcode': row['barcode'], 'min_stock': row['min_stock'] ?? 0,
        'created_at': row['created_at'],
        'updated_at': row['sync_updated_at'] ?? row['created_at'],
        'deleted_at': row['deleted_at'],
        'version': row['sync_version'] ?? 1,
      });
    }

    final batchPayload = <Map<String, dynamic>>[];
    for (final row in batches) {
      final localId = (row['id'] as num).toInt();
      final id = (row['cloud_uuid'] ?? '').toString();
      final productId = productIds[(row['product_id'] as num).toInt()];
      if (id.isEmpty || productId == null) {
        throw StateError('Batch ဆက်စပ်မှု မပြည့်စုံပါ (ID: $localId)');
      }
      final supplierName = (row['supplier'] ?? '').toString().trim();
      final expiryDate = (row['expiry_date'] ?? '').toString().trim();
      final dateProblem = _invalidDate(expiryDate);
      if (dateProblem != null) {
        throw StateError(
          'Batch ID: $localId ၏ သက်တမ်းကုန်ရက် ($expiryDate) မမှန်ပါ။ '
          '$dateProblem။ ဆေးစာရင်းထဲတွင် ရက်စွဲကို ပြင်ပြီးမှ Cloud Upload ပြန်လုပ်ပါ။',
        );
      }
      batchPayload.add({
        'id': id, 'product_id': productId,
        'buying_cost': row['buying_cost'],
        'selling_price': row['selling_price'],
        'qty': row['qty'] ?? 0,
        'expiry_date': expiryDate.isEmpty ? null : expiryDate,
        'supplier_id': supplierByName[supplierName.toLowerCase()],
        'supplier_name_snapshot': supplierName.isEmpty ? null : supplierName,
        'source_key': row['source_key'],
        'created_at': row['created_at'],
        'updated_at': row['sync_updated_at'] ?? row['created_at'],
        'deleted_at': row['deleted_at'],
        'version': row['sync_version'] ?? 1,
      });
    }

    final operationId = const Uuid().v4();
    final result = await client.rpc('sync_catalogue_bundle', params: {
      'p_pharmacy_id': pharmacyId,
      'p_device_id': deviceId,
      'p_operation_id': operationId,
      'p_suppliers': supplierPayload,
      'p_products': productPayload,
      'p_batches': batchPayload,
    });
    return Map<String, dynamic>.from(result as Map);
  }
}
).firstMatch(text);
    if (match == null) return 'ရက်စွဲပုံစံ မမှန်ပါ';
    final year = int.parse(match.group(1)!);
    final month = int.parse(match.group(2)!);
    final day = int.parse(match.group(3)!);
    if (month < 1 || month > 12 || day < 1) return 'ပြက္ခဒိန်ရက်စွဲ မမှန်ပါ';
    final lastDay = DateTime(year, month + 1, 0).day;
    if (day > lastDay) return 'ဒီလတွင် $day ရက် မရှိပါ';
    return null;
  }
  CatalogueSyncService._();
  static final instance = CatalogueSyncService._();

  Future<Map<String, int>> preview() async {
    final db = await DatabaseHelper.instance.database;
    Future<int> count(String table) async =>
        Sqflite.firstIntValue(await db.rawQuery('SELECT COUNT(*) FROM $table')) ?? 0;
    return {
      'suppliers': await count('suppliers'),
      'products': await count('products'),
      'batches': await count('batches'),
    };
  }

  Future<Map<String, dynamic>> uploadCatalogue() async {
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
      throw StateError('Cloud ဆေးဆိုင် သို့မဟုတ် Device ID မတွေ့ပါ');
    }

    // Read and validate the entire bundle before sending anything.
    final suppliers = await db.query('suppliers', orderBy: 'id');
    final products = await db.query('products', orderBy: 'id');
    final batches = await db.query('batches', orderBy: 'id');
    final supplierByName = <String, String>{};
    final supplierPayload = <Map<String, dynamic>>[];
    for (final row in suppliers) {
      final id = (row['cloud_uuid'] ?? '').toString();
      final name = (row['name'] ?? '').toString().trim();
      if (id.isEmpty || name.isEmpty) {
        throw StateError('Supplier UUID သို့မဟုတ် အမည် မပြည့်စုံပါ');
      }
      supplierByName[name.toLowerCase()] = id;
      supplierPayload.add({
        'id': id, 'name': name, 'phone': row['phone'],
        'address': row['address'], 'note': row['note'],
        'created_at': row['created_at'],
      });
    }

    final productIds = <int, String>{};
    final productPayload = <Map<String, dynamic>>[];
    for (final row in products) {
      final localId = (row['id'] as num).toInt();
      final id = (row['cloud_uuid'] ?? '').toString();
      final name = (row['name'] ?? '').toString().trim();
      final nameKey = (row['name_key'] ?? '').toString().trim();
      if (id.isEmpty || name.isEmpty || nameKey.isEmpty) {
        throw StateError('ဆေးအချက်အလက် UUID/အမည် မပြည့်စုံပါ (ID: $localId)');
      }
      productIds[localId] = id;
      productPayload.add({
        'id': id, 'name': name, 'name_key': nameKey,
        'barcode': row['barcode'], 'min_stock': row['min_stock'] ?? 0,
        'created_at': row['created_at'],
        'updated_at': row['sync_updated_at'] ?? row['created_at'],
        'deleted_at': row['deleted_at'],
        'version': row['sync_version'] ?? 1,
      });
    }

    final batchPayload = <Map<String, dynamic>>[];
    for (final row in batches) {
      final localId = (row['id'] as num).toInt();
      final id = (row['cloud_uuid'] ?? '').toString();
      final productId = productIds[(row['product_id'] as num).toInt()];
      if (id.isEmpty || productId == null) {
        throw StateError('Batch ဆက်စပ်မှု မပြည့်စုံပါ (ID: $localId)');
      }
      final supplierName = (row['supplier'] ?? '').toString().trim();
      batchPayload.add({
        'id': id, 'product_id': productId,
        'buying_cost': row['buying_cost'],
        'selling_price': row['selling_price'],
        'qty': row['qty'] ?? 0,
        'expiry_date': row['expiry_date'],
        'supplier_id': supplierByName[supplierName.toLowerCase()],
        'supplier_name_snapshot': supplierName.isEmpty ? null : supplierName,
        'source_key': row['source_key'],
        'created_at': row['created_at'],
        'updated_at': row['sync_updated_at'] ?? row['created_at'],
        'deleted_at': row['deleted_at'],
        'version': row['sync_version'] ?? 1,
      });
    }

    final operationId = const Uuid().v4();
    final result = await client.rpc('sync_catalogue_bundle', params: {
      'p_pharmacy_id': pharmacyId,
      'p_device_id': deviceId,
      'p_operation_id': operationId,
      'p_suppliers': supplierPayload,
      'p_products': productPayload,
      'p_batches': batchPayload,
    });
    return Map<String, dynamic>.from(result as Map);
  }
}

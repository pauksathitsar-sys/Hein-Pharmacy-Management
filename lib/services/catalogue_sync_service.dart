import 'package:sqflite/sqflite.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import '../database/database_helper.dart';

/// Uploads only the catalogue tables. Sales, purchases, expenses and stock
/// movement history are deliberately excluded from this first sync phase.
class CatalogueSyncService {
  static String? _invalidDate(String? value) {
    final text = (value ?? '').trim();
    if (text.isEmpty) return null;
    final parts = text.split('-');
    if (parts.length != 3) return 'ရက်စွဲပုံစံ မမှန်ပါ';
    final year = int.tryParse(parts[0]);
    final month = int.tryParse(parts[1]);
    final day = int.tryParse(parts[2]);
    if (year == null || month == null || day == null ||
        month < 1 || month > 12 || day < 1) {
      return 'ပြက္ခဒိန်ရက်စွဲ မမှန်ပါ';
    }
    final lastDay = DateTime(year, month + 1, 0).day;
    if (day > lastDay) return 'ဒီလတွင် $day ရက် မရှိပါ';
    return null;
  }
  CatalogueSyncService._();
  static final instance = CatalogueSyncService._();
  
  Future<List<Map<String, Object?>>> invalidExpiryBatches() async {
    final db = await DatabaseHelper.instance.database;
    final rows = await db.rawQuery('''
      SELECT b.id, b.expiry_date, p.name AS product_name
      FROM batches b
      INNER JOIN products p ON p.id = b.product_id
      WHERE b.expiry_date IS NOT NULL AND TRIM(b.expiry_date) <> ''
      ORDER BY p.name COLLATE NOCASE, b.id
    ''');
    return rows.where((row) =>
      _invalidDate(row['expiry_date']?.toString()) != null
    ).map((row) => Map<String, Object?>.from(row)).toList();
  }

  Future<void> updateBatchExpiryDates(Map<int, DateTime> corrections) async {
    if (corrections.isEmpty) return;
    final formatted = <int, String>{};
    for (final entry in corrections.entries) {
      final date = entry.value;
      formatted[entry.key] = '${date.year.toString().padLeft(4, '0')}-'
          '${date.month.toString().padLeft(2, '0')}-'
          '${date.day.toString().padLeft(2, '0')}';
    }
    await DatabaseHelper.instance.updateBatchExpiryDates(formatted);
  }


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

  Future<bool> _cloudCatalogueMatchesLocal({
    required SupabaseClient client,
    required String pharmacyId,
    required List<Map<String, dynamic>> suppliers,
    required List<Map<String, dynamic>> products,
    required List<Map<String, dynamic>> barcodes,
    required List<Map<String, dynamic>> batches,
  }) async {
    // Read-only identity/FK verification. Stock quantities and prices are
    // deliberately excluded because Cloud may already contain later sales.
    final cloudSuppliers = await client.from('suppliers')
        .select('id,name').eq('pharmacy_id', pharmacyId);
    final cloudProducts = await client.from('products')
        .select('id,name_key').eq('pharmacy_id', pharmacyId);
    final cloudBarcodes = await client.from('product_barcodes')
        .select('id,product_id,barcode').eq('pharmacy_id', pharmacyId);
    final cloudBatches = await client.from('batches')
        .select('id,product_id,supplier_id').eq('pharmacy_id', pharmacyId);

    Map<String, Map<String, String>> index(
      List<Map<String, dynamic>> rows, String key, List<String> fields,
    ) => {
      for (final row in rows)
        (row[key] ?? '').toString(): {
          for (final field in fields)
            field: (row[field] ?? '').toString().trim().toLowerCase(),
        },
    };

    Map<String, Map<String, String>> cloudIndex(
      List<dynamic> rows, String key, List<String> fields,
    ) => {
      for (final raw in rows)
        (raw[key] ?? '').toString(): {
          for (final field in fields)
            field: (raw[field] ?? '').toString().trim().toLowerCase(),
        },
    };

    bool same(Map<String, Map<String, String>> a,
        Map<String, Map<String, String>> b) {
      if (a.length != b.length) return false;
      for (final entry in a.entries) {
        if (entry.key.isEmpty || b[entry.key] == null ||
            entry.value.toString() != b[entry.key].toString()) return false;
      }
      return true;
    }

    return same(index(suppliers, 'id', ['name']),
            cloudIndex(cloudSuppliers, 'id', ['name'])) &&
        same(index(products, 'id', ['name_key']),
            cloudIndex(cloudProducts, 'id', ['name_key'])) &&
        same(index(barcodes, 'id', ['product_id', 'barcode']),
            cloudIndex(cloudBarcodes, 'id', ['product_id', 'barcode'])) &&
        same(index(batches, 'id', ['product_id', 'supplier_id']),
            cloudIndex(cloudBatches, 'id', ['product_id', 'supplier_id']));
  }

  Future<void> _markSeedCompleted(Database db) async {
    final now = DateTime.now().toUtc().toIso8601String();
    await db.insert('sync_state', {
      'key': 'catalogue_seed_completed_at',
      'value': now,
      'updated_at': now,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<Map<String, dynamic>> uploadCatalogue() async {
    final client = Supabase.instance.client;
    final user = client.auth.currentUser;
    if (user == null) throw StateError('Cloud အကောင့် Login ဝင်ထားရန် လိုအပ်သည်');

    final db = await DatabaseHelper.instance.database;
    final stateRows = await db.query('sync_state',
        where: 'key IN (?, ?, ?, ?)', whereArgs: ['pharmacy_id', 'device_uuid', 'catalogue_seed_operation_uuid', 'catalogue_seed_completed_at']);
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

    final barcodeRows = await db.query('product_barcodes', orderBy: 'id');
    final barcodePayload = <Map<String, dynamic>>[];
    for (final row in barcodeRows) {
      final localId = (row['id'] as num).toInt();
      final id = (row['cloud_uuid'] ?? '').toString().trim();
      final productId = productIds[(row['product_id'] as num).toInt()];
      final barcode = (row['barcode'] ?? '').toString().trim();
      if (id.isEmpty || productId == null || barcode.isEmpty) {
        throw StateError('Barcode အချက်အလက် UUID/Product/Barcode မပြည့်စုံပါ (ID: $localId)');
      }
      barcodePayload.add({
        'id': id, 'product_id': productId, 'barcode': barcode,
        'kind': row['kind'] ?? 'manufacturer', 'created_at': row['created_at'],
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

    // If Cloud already has batches, never call the initial-seed RPC again.
    // First prove the complete catalogue identity and FK mapping is identical.
    final cloudBatchProbe = await client.from('batches').select('id')
        .eq('pharmacy_id', pharmacyId).limit(1);
    if (cloudBatchProbe.isNotEmpty) {
      final matches = await _cloudCatalogueMatchesLocal(
        client: client,
        pharmacyId: pharmacyId,
        suppliers: supplierPayload,
        products: productPayload,
        barcodes: barcodePayload,
        batches: batchPayload,
      );
      if (!matches) {
        throw StateError(
          'Cloud Catalogue ရှိပြီးသားဖြစ်သော်လည်း Local UUID/ဆက်စပ်မှုများ '
          'အပြည့်အဝ မကိုက်ညီပါ။ Data မပြင်ဘဲ စစ်ဆေးမှုကို ရပ်ထားပါသည်။',
        );
      }
      await _markSeedCompleted(db);
      return {'status': 'already_present_verified'};
    }

    // Persist the seed operation ID before the network request. If the server
    // commits but the response is lost, the next attempt replays the exact same
    // UUID and the RPC returns already_applied instead of seeding twice.
    var operationId = (state['catalogue_seed_operation_uuid'] ?? '').trim();
    if (operationId.isEmpty) {
      operationId = const Uuid().v4();
      await db.insert('sync_state', {
        'key': 'catalogue_seed_operation_uuid',
        'value': operationId,
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }

    Map<String, dynamic> result;
    try {
      result = Map<String, dynamic>.from(await client.rpc(
        'sync_catalogue_bundle',
        params: {
          'p_pharmacy_id': pharmacyId,
          'p_device_id': deviceId,
          'p_operation_id': operationId,
          'p_suppliers': supplierPayload,
          'p_products': productPayload,
          'p_barcodes': barcodePayload,
          'p_batches': batchPayload,
        },
      ) as Map);
    } on PostgrestException catch (error) {
      // The server may reject initial seeding because batches already exist
      // even when the client-side probe is hidden/empty under its read policy.
      // On this exact closed-seed error, perform read-only identity/FK
      // verification; never retry or mutate the Cloud catalogue.
      final closedSeed = error.code == 'P0001' &&
          error.message.contains(
            'Cloud batches already exist; initial catalogue seed is closed',
          );
      if (!closedSeed) rethrow;
      final matches = await _cloudCatalogueMatchesLocal(
        client: client,
        pharmacyId: pharmacyId,
        suppliers: supplierPayload,
        products: productPayload,
        barcodes: barcodePayload,
        batches: batchPayload,
      );
      if (!matches) {
        throw StateError(
          'Cloud Catalogue ထဲတွင် Batch ရှိပြီးသားဖြစ်သော်လည်း '
          'Local UUID/ဆက်စပ်မှုများကို အပြည့်အဝ အတည်မပြုနိုင်ပါ။ '
          'Cloud သို့မဟုတ် Local Data ကို မပြင်ဘဲ ရပ်ထားပါသည်။',
        );
      }
      await _markSeedCompleted(db);
      return {'status': 'already_present_verified'};
    }

    final status = (result['status'] ?? '').toString();
    if (status == 'accepted' || status == 'already_applied') {
      await db.insert('sync_state', {
        'key': 'catalogue_seed_completed_at',
        'value': DateTime.now().toUtc().toIso8601String(),
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }
    return result;
  }
}

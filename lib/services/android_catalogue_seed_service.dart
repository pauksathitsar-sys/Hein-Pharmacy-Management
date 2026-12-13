import 'package:sqflite/sqflite.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import '../database/database_helper.dart';

/// Uploads the current local catalogue exactly once into an empty cloud pharmacy.
/// It is intentionally separate from transaction sync: batch quantities are a
/// baseline snapshot here, and subsequent stock changes must use atomic RPCs.
class AndroidCatalogueSeedService {
  AndroidCatalogueSeedService._();
  static final instance = AndroidCatalogueSeedService._();

  bool _running = false;

  String _stamp(Object? value) {
    final raw = (value ?? '').toString().trim();
    final parsed = DateTime.tryParse(raw);
    return (parsed ?? DateTime.now()).toUtc().toIso8601String();
  }

  String _clean(Object? value) {
    final raw = (value ?? '').toString().trim();
    return raw.isEmpty ? '' : raw;
  }

  String _key(String value) => value.trim().toLowerCase();

  /// Read-only auto-check used when opening Cloud Sync. Never uploads or
  /// changes Cloud rows. Returns verified, mismatch, empty, or unavailable.
  Future<Map<String, dynamic>> verifyExistingCatalogue() async {
    final client = Supabase.instance.client;
    final user = client.auth.currentUser;
    if (user == null) return {'status': 'unavailable', 'reason': 'not_logged_in'};
    final db = await DatabaseHelper.instance.database;
    final stateRows = await db.query('sync_state',
        where: 'key IN (?, ?)', whereArgs: ['pharmacy_id', 'device_uuid']);
    final state = <String, String>{
      for (final row in stateRows)
        row['key'].toString(): (row['value'] ?? '').toString(),
    };
    final pharmacyId = state['pharmacy_id'] ?? '';
    final deviceId = state['device_uuid'] ?? '';
    if (pharmacyId.isEmpty || deviceId.isEmpty) {
      return {'status': 'unavailable', 'reason': 'missing_device_identity'};
    }
    // _load() has already authenticated and registered this device through
    // register_pharmacy_device. Verify the device/pharmacy pair only here:
    // some deployed devices schemas do not expose user_id in the readable row.
    final device = await client.from('devices').select('id')
        .eq('id', deviceId).eq('pharmacy_id', pharmacyId).maybeSingle();
    if (device == null) {
      return {'status': 'unavailable', 'reason': 'device_not_registered'};
    }
    final remoteSuppliers = await client.from('suppliers')
        .select('id').eq('pharmacy_id', pharmacyId);
    final remoteProducts = await client.from('products')
        .select('id,name_key').eq('pharmacy_id', pharmacyId);
    final remoteBarcodes = await client.from('product_barcodes')
        .select('id,barcode,product_id').eq('pharmacy_id', pharmacyId);
    final remoteBatches = await client.from('batches')
        .select('id,product_id').eq('pharmacy_id', pharmacyId);
    final hasCloudCatalogue = remoteProducts.isNotEmpty || remoteBatches.isNotEmpty;
    if (!hasCloudCatalogue) return {'status': 'empty'};
    final localSuppliers = await db.query('suppliers', columns: ['cloud_uuid']);
    final localProducts = await db.query('products', columns: ['cloud_uuid','name_key']);
    final localBarcodes = await db.rawQuery('''
      SELECT pb.cloud_uuid, pb.barcode, p.cloud_uuid AS product_uuid
      FROM product_barcodes pb JOIN products p ON p.id=pb.product_id
    ''');
    final localBatches = await db.rawQuery('''
      SELECT b.cloud_uuid, p.cloud_uuid AS product_uuid
      FROM batches b JOIN products p ON p.id=b.product_id
    ''');
    final supplierIds = remoteSuppliers.map((r) => _clean(r['id'])).toSet();
    final productById = {for (final r in remoteProducts) _clean(r['id']): _clean(r['name_key'])};
    final barcodeById = {for (final r in remoteBarcodes) _clean(r['id']): r};
    final batchById = {for (final r in remoteBatches) _clean(r['id']): r};
    final matches =
        localSuppliers.length == remoteSuppliers.length &&
        localProducts.length == remoteProducts.length &&
        localBarcodes.length == remoteBarcodes.length &&
        localBatches.length == remoteBatches.length &&
        localSuppliers.every((r) => supplierIds.contains(_clean(r['cloud_uuid']))) &&
        localProducts.every((r) => productById[_clean(r['cloud_uuid'])] == _clean(r['name_key'])) &&
        localBarcodes.every((r) {
          final remote = barcodeById[_clean(r['cloud_uuid'])];
          return remote != null && _clean(remote['barcode']) == _clean(r['barcode']) &&
              _clean(remote['product_id']) == _clean(r['product_uuid']);
        }) &&
        localBatches.every((r) {
          final remote = batchById[_clean(r['cloud_uuid'])];
          return remote != null && _clean(remote['product_id']) == _clean(r['product_uuid']);
        });
    final counts = {
      'products': localProducts.length, 'batches': localBatches.length,
      'suppliers': localSuppliers.length, 'barcodes': localBarcodes.length,
    };
    return {'status': matches ? 'verified' : 'mismatch', ...counts,
      'cloud_products': remoteProducts.length, 'cloud_batches': remoteBatches.length};
  }

  Future<Map<String, dynamic>> uploadInitialCatalogue() async {
    if (_running) return {'status': 'busy'};
    _running = true;
    try {
      final client = Supabase.instance.client;
      final user = client.auth.currentUser;
      if (user == null) {
        throw StateError('Cloud အကောင့် Login ဝင်ထားရန် လိုအပ်သည်');
      }

      final db = await DatabaseHelper.instance.database;
      final stateRows = await db.query(
        'sync_state',
        where: 'key IN (?, ?, ?, ?, ?)',
        whereArgs: [
          'pharmacy_id',
          'device_uuid',
          'catalogue_seed_operation_uuid',
          'catalogue_seed_completed_at',
          'catalogue_seed_outbox_max_id',
        ],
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
      if ((state['catalogue_seed_completed_at'] ?? '').isNotEmpty) {
        throw StateError('ဒီဖုန်းမှ Catalogue Seed အောင်မြင်ပြီးသားဖြစ်သည်။ ထပ်မံ Upload မလုပ်ပါ။');
      }

      final device = await client.from('devices').select('id')
          .eq('id', deviceId).eq('pharmacy_id', pharmacyId)
          .eq('user_id', user.id).maybeSingle();
      if (device == null) {
        throw StateError('ဒီဖုန်း၏ Cloud Device မှတ်ပုံတင်မှု မတွေ့ပါ');
      }

      // Freeze the outbox boundary before reading the catalogue snapshot.
      // Any edit queued while the network upload is running must remain pending.
      final outboxMaxRows = await db.rawQuery(
        'SELECT COALESCE(MAX(id), 0) AS max_id FROM sync_outbox',
      );
      final currentOutboxMaxId =
          (outboxMaxRows.first['max_id'] as num?)?.toInt() ?? 0;
      var snapshotOutboxMaxId = currentOutboxMaxId;

      final supplierRows = await db.query(
        'suppliers',
        columns: [
          'id', 'cloud_uuid', 'name', 'phone', 'address', 'note',
          'created_at', 'sync_updated_at', 'sync_version',
        ],
        orderBy: 'id ASC',
      );
      final productRows = await db.query(
        'products',
        columns: [
          'id', 'cloud_uuid', 'name', 'name_key', 'barcode', 'min_stock',
          'sync_updated_at', 'sync_version', 'deleted_at',
        ],
        orderBy: 'id ASC',
      );
      final barcodeRows = await db.rawQuery('''
        SELECT pb.cloud_uuid, pb.barcode, pb.kind, pb.created_at,
               pb.sync_version, p.cloud_uuid AS product_uuid
        FROM product_barcodes pb
        JOIN products p ON p.id = pb.product_id
        ORDER BY pb.id ASC
      ''');
      final batchRows = await db.rawQuery('''
        SELECT b.id, b.cloud_uuid, b.product_id, p.cloud_uuid AS product_uuid,
               p.name AS product_name, b.buying_cost, b.selling_price, b.qty, b.expiry_date,
               b.supplier, b.source_key, b.created_at, b.sync_updated_at,
               b.sync_version, b.deleted_at, s.cloud_uuid AS supplier_uuid
        FROM batches b
        JOIN products p ON p.id = b.product_id
        LEFT JOIN suppliers s
          ON LOWER(TRIM(s.name)) = LOWER(TRIM(b.supplier))
        ORDER BY b.id ASC
      ''');

      if (productRows.isEmpty || batchRows.isEmpty) {
        throw StateError('ဆေးစာရင်း သို့မဟုတ် Stock Batch မရှိပါ။ Upload မလုပ်နိုင်ပါ။');
      }

      final supplierIds = <String>{};
      final supplierNames = <String>{};
      final suppliers = <Map<String, dynamic>>[];
      for (final row in supplierRows) {
        final id = _clean(row['cloud_uuid']);
        final name = _clean(row['name']);
        if (id.isEmpty || name.isEmpty || !supplierIds.add(id) ||
            !supplierNames.add(_key(name))) {
          throw StateError('Supplier UUID/အမည် မပြည့်စုံခြင်း သို့မဟုတ် ထပ်နေခြင်းရှိသည်: $name');
        }
        suppliers.add({
          'id': id,
          'name': name,
          'phone': row['phone'],
          'address': row['address'],
          'note': row['note'],
          'created_at': _stamp(row['created_at']),
          'updated_at': _stamp(row['sync_updated_at'] ?? row['created_at']),
        });
      }

      // Detect legacy Cloud suppliers with the same name but a different UUID
      // before the atomic RPC, and report the exact conflicting name.
      final cloudSupplierRows = await client.from('suppliers')
          .select('id,name').eq('pharmacy_id', pharmacyId);
      final cloudSupplierIdsByName = <String, String>{
        for (final row in cloudSupplierRows)
          _key(_clean(row['name'])): _clean(row['id']),
      };
      for (final row in suppliers) {
        final cloudId = cloudSupplierIdsByName[_key(_clean(row['name']))];
        if (cloudId != null && cloudId != row['id']) {
          throw StateError(
            'Cloud Supplier အမည်တူ UUID မတူပါ: ${row['name']}။ '
            'Local နဲ့ Cloud Supplier ကို အရင်ညှိရန်လိုသည်။ '
            'မည်သည့် Stock Data ကိုမျှ မပြောင်းထားပါ။',
          );
        }
      }

      final productIds = <String>{};
      final productKeys = <String>{};
      final products = <Map<String, dynamic>>[];
      for (final row in productRows) {
        final id = _clean(row['cloud_uuid']);
        final name = _clean(row['name']);
        final nameKey = _clean(row['name_key']);
        if (id.isEmpty || name.isEmpty || nameKey.isEmpty ||
            !productIds.add(id) || !productKeys.add(_key(nameKey))) {
          throw StateError('ဆေး UUID/အမည်/Name Key မပြည့်စုံခြင်း သို့မဟုတ် ထပ်နေခြင်းရှိသည်: $name');
        }
        products.add({
          'id': id,
          'name': name,
          'name_key': nameKey,
          'barcode': row['barcode'],
          'min_stock': row['min_stock'] ?? 0,
          'created_at': _stamp(row['sync_updated_at']),
          'updated_at': _stamp(row['sync_updated_at']),
          'deleted_at': row['deleted_at'],
          'version': row['sync_version'] ?? 1,
        });
      }

      // Product name keys are unique per pharmacy. Catch legacy UUID collisions
      // before upload so no partial/opaque Postgres error reaches the user.
      final cloudProductRows = await client.from('products')
          .select('id,name_key').eq('pharmacy_id', pharmacyId);
      final cloudProductIdsByKey = <String, String>{
        for (final row in cloudProductRows)
          _key(_clean(row['name_key'])): _clean(row['id']),
      };
      for (final row in products) {
        final cloudId = cloudProductIdsByKey[_key(_clean(row['name_key']))];
        if (cloudId != null && cloudId != row['id']) {
          throw StateError(
            'Cloud ဆေးအမည် Key တူပြီး UUID မတူပါ: ${row['name']}။ '
            'Local နဲ့ Cloud ဆေးစာရင်းကို အရင်ညှိရန်လိုသည်။ '
            'Stock Data ကို မပြောင်းထားပါ။',
          );
        }
      }

      final barcodes = <Map<String, dynamic>>[];
      final barcodeIds = <String>{};
      final barcodeValues = <String>{};
      for (final row in barcodeRows) {
        final id = _clean(row['cloud_uuid']);
        final productId = _clean(row['product_uuid']);
        final barcode = _clean(row['barcode']);
        if (id.isEmpty || !productIds.contains(productId) || barcode.isEmpty ||
            !barcodeIds.add(id) || !barcodeValues.add(_key(barcode))) {
          throw StateError('Product Barcode UUID/Product ချိတ်ဆက်မှု မမှန်ခြင်း သို့မဟုတ် Barcode ထပ်နေသည်: $barcode');
        }
        barcodes.add({
          'id': id,
          'product_id': productId,
          'barcode': barcode,
          'kind': _clean(row['kind']).isEmpty ? 'manufacturer' : row['kind'],
          'created_at': _stamp(row['created_at']),
        });
      }

      final cloudBarcodeRows = await client.from('product_barcodes')
          .select('id,barcode,product_id').eq('pharmacy_id', pharmacyId);
      final cloudBarcodesByValue = <String, Map<String, dynamic>>{
        for (final row in cloudBarcodeRows)
          _key(_clean(row['barcode'])): Map<String, dynamic>.from(row),
      };
      for (final row in barcodes) {
        final existing = cloudBarcodesByValue[_key(_clean(row['barcode']))];
        if (existing != null &&
            (existing['id'] != row['id'] || existing['product_id'] != row['product_id'])) {
          throw StateError(
            'Barcode ကို Cloud ရှိ အခြားဆေးနှင့် ချိတ်ထားပြီးဖြစ်သည်: ${row['barcode']}။ '
            'Barcode ချိတ်ဆက်မှုကို အရင်စစ်ဆေးပါ။',
          );
        }
      }

      final batches = <Map<String, dynamic>>[];
      final batchIds = <String>{};
      var unresolvedSupplierNames = 0;
      for (final row in batchRows) {
        final id = _clean(row['cloud_uuid']);
        final productId = _clean(row['product_uuid']);
        final supplierName = _clean(row['supplier']);
        final rawSupplierId = _clean(row['supplier_uuid']);
        final supplierId = rawSupplierId.isEmpty ? null : rawSupplierId;
        final qty = (row['qty'] as num?)?.toDouble();
        final sellingPrice = (row['selling_price'] as num?)?.toDouble();
        final buyingCost = (row['buying_cost'] as num?)?.toDouble();
        if (id.isEmpty || !productIds.contains(productId) ||
            !batchIds.add(id) || qty == null || !qty.isFinite || qty < 0) {
          throw StateError('Batch UUID/Product ချိတ်ဆက်မှု သို့မဟုတ် လက်ကျန် Qty မမှန်ပါ (Local Batch ID: ${row['id']})');
        }
        if (sellingPrice == null || !sellingPrice.isFinite || sellingPrice < 0) {
          throw StateError(
            'ရောင်းဈေး မမှန်သော Stock Batch ရှိနေသည်: ${row['product_name']}။ '
            'Local Batch ID: ${row['id']}။ ရောင်းဈေးကို Local မှာ စစ်ပြင်ပြီးမှ Upload လုပ်ပါ။',
          );
        }
        if (buyingCost != null && (!buyingCost.isFinite || buyingCost < 0)) {
          throw StateError(
            'ဝယ်ဈေး မမှန်သော Stock Batch ရှိနေသည်: ${row['product_name']}။ '
            'Local Batch ID: ${row['id']}။ ဝယ်ဈေးကို Local မှာ စစ်ဆေးပါ။',
          );
        }
        if (supplierName.isNotEmpty && supplierId == null) {
          unresolvedSupplierNames++;
        }
        final sourceKey = _clean(row['source_key']);
        batches.add({
          'id': id,
          'product_id': productId,
          'buying_cost': row['buying_cost'],
          'selling_price': row['selling_price'],
          'qty': qty,
          'expiry_date': _clean(row['expiry_date']).isEmpty
              ? null : _clean(row['expiry_date']),
          'supplier_id': supplierId,
          'supplier_name_snapshot': supplierName.isEmpty ? null : supplierName,
          'source_key': sourceKey.isEmpty ? null : sourceKey,
          'created_at': _stamp(row['created_at']),
          'updated_at': _stamp(row['sync_updated_at'] ?? row['created_at']),
          'deleted_at': row['deleted_at'],
          'version': row['sync_version'] ?? 1,
        });
      }

      final cloudBatchRows = await client.from('batches')
          .select('id,source_key,product_id').eq('pharmacy_id', pharmacyId);
      final cloudBatchSourceKeys = <String, String>{
        for (final row in cloudBatchRows)
          if (_clean(row['source_key']).isNotEmpty)
            _clean(row['source_key']): _clean(row['id']),
      };
      for (final row in batches) {
        final sourceKey = _clean(row['source_key']);
        final cloudId = cloudBatchSourceKeys[sourceKey];
        if (sourceKey.isNotEmpty && cloudId != null && cloudId != row['id']) {
          throw StateError(
            'Stock Batch Source Key ကို Cloud ရှိ အခြား Batch က အသုံးပြုပြီးဖြစ်သည်: $sourceKey။ '
            'Batch များကို မထပ်တင်စေရန် အရင်စစ်ဆေးပါ။',
          );
        }
      }

      // A previous build may have completed the initial seed before this device
      // persisted its local completion marker. Verify identity/FK coverage using
      // read-only Cloud queries; never retry the one-time seed into a non-empty
      // catalogue, and never compare mutable stock quantities here.
      final cloudSupplierIds = cloudSupplierRows
          .map((row) => _clean(row['id'])).toSet();
      final cloudProductById = <String, String>{
        for (final row in cloudProductRows)
          _clean(row['id']): _clean(row['name_key']),
      };
      final cloudBarcodeById = <String, Map<String, dynamic>>{
        for (final row in cloudBarcodeRows)
          _clean(row['id']): Map<String, dynamic>.from(row),
      };
      final cloudBatchById = <String, Map<String, dynamic>>{
        for (final row in cloudBatchRows)
          _clean(row['id']): Map<String, dynamic>.from(row),
      };
      final cloudCatalogueExists = cloudProductRows.isNotEmpty &&
          cloudBatchRows.isNotEmpty;
      final identityMatches = cloudCatalogueExists &&
          suppliers.every((row) => cloudSupplierIds.contains(_clean(row['id']))) &&
          products.every((row) =>
              cloudProductById[_clean(row['id'])] == _clean(row['name_key'])) &&
          barcodes.every((row) {
            final remote = cloudBarcodeById[_clean(row['id'])];
            return remote != null &&
                _clean(remote['barcode']) == _clean(row['barcode']) &&
                _clean(remote['product_id']) == _clean(row['product_id']);
          }) &&
          batches.every((row) {
            final remote = cloudBatchById[_clean(row['id'])];
            return remote != null &&
                _clean(remote['product_id']) == _clean(row['product_id']);
          });
      if (identityMatches) {
        final completedAt = DateTime.now().toUtc().toIso8601String();
        await db.insert('sync_state', {
          'key': 'catalogue_seed_completed_at',
          'value': completedAt,
          'updated_at': completedAt,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
        return {
          'status': 'already_seeded_verified',
          'suppliers': suppliers.length,
          'products': products.length,
          'barcodes': barcodes.length,
          'batches': batches.length,
          'unresolved_supplier_names': unresolvedSupplierNames,
        };
      }

      // Never invoke the one-time seed RPC when Cloud already contains any
      // catalogue batches. A mismatch must be diagnosed/reconciled separately;
      // retrying the seed only returns P0001 and risks accidental duplication
      // if the server-side guard changes in the future.
      if (cloudBatchRows.isNotEmpty) {
        final unmatchedProducts = products.where((row) =>
            cloudProductById[_clean(row['id'])] != _clean(row['name_key'])).length;
        final unmatchedBatches = batches.where((row) {
          final remote = cloudBatchById[_clean(row['id'])];
          return remote == null ||
              _clean(remote['product_id']) != _clean(row['product_id']);
        }).length;
        final unmatchedBarcodes = barcodes.where((row) {
          final remote = cloudBarcodeById[_clean(row['id'])];
          return remote == null ||
              _clean(remote['barcode']) != _clean(row['barcode']) ||
              _clean(remote['product_id']) != _clean(row['product_id']);
        }).length;
        throw StateError(
          'Cloud Catalogue ရှိပြီးသားဖြစ်သော်လည်း Local/Cloud UUID မကိုက်ညီပါ။ '
          'Initial Catalogue Upload ကို ထပ်မခေါ်ထားပါ။ '
          'Local Product: ${products.length}, Cloud Product: ${cloudProductRows.length}, '
          'မကိုက်ညီ Product: $unmatchedProducts; '
          'Local Batch: ${batches.length}, Cloud Batch: ${cloudBatchRows.length}, '
          'မကိုက်ညီ Batch: $unmatchedBatches; '
          'မကိုက်ညီ Barcode: $unmatchedBarcodes။ '
          'Cloud/Local စာရင်းကို read-only စစ်ဆေးပြီးမှ ဆက်လုပ်ရန်လိုသည်။',
        );
      }

      var operationId = state['catalogue_seed_operation_uuid'] ?? '';
      final storedOutboxBoundary = state['catalogue_seed_outbox_max_id'];
      if (operationId.isEmpty) {
        operationId = const Uuid().v4();
        await db.transaction((txn) async {
          final now = DateTime.now().toUtc().toIso8601String();
          await txn.insert('sync_state', {
            'key': 'catalogue_seed_operation_uuid',
            'value': operationId,
            'updated_at': now,
          }, conflictAlgorithm: ConflictAlgorithm.replace);
          await txn.insert('sync_state', {
            'key': 'catalogue_seed_outbox_max_id',
            'value': currentOutboxMaxId.toString(),
            'updated_at': now,
          }, conflictAlgorithm: ConflictAlgorithm.replace);
        });
        snapshotOutboxMaxId = currentOutboxMaxId;
      } else if (storedOutboxBoundary != null && storedOutboxBoundary.isNotEmpty) {
        snapshotOutboxMaxId = int.tryParse(storedOutboxBoundary) ?? 0;
      } else {
        // Older builds did not persist the first-attempt queue boundary.
        // Keep every existing queue event pending rather than risk losing edits.
        snapshotOutboxMaxId = 0;
        await db.insert('sync_state', {
          'key': 'catalogue_seed_outbox_max_id',
          'value': '0',
          'updated_at': DateTime.now().toUtc().toIso8601String(),
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }

      final response = await client.rpc('sync_catalogue_bundle', params: {
        'p_pharmacy_id': pharmacyId,
        'p_device_id': deviceId,
        'p_operation_id': operationId,
        'p_suppliers': suppliers,
        'p_products': products,
        'p_barcodes': barcodes,
        'p_batches': batches,
      });
      final result = Map<String, dynamic>.from(response as Map);

      // The server may verify an existing Cloud catalogue without applying
      // the local snapshot. Persist only this device's completion marker;
      // leave all local outbox events, sync_status values and conflicts intact.
      if (result['status'] == 'already_seeded_verified') {
        final completedAt = DateTime.now().toUtc().toIso8601String();
        await db.insert('sync_state', {
          'key': 'catalogue_seed_completed_at',
          'value': completedAt,
          'updated_at': completedAt,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
        return {
          ...result,
          'local_suppliers': suppliers.length,
          'local_products': products.length,
          'local_barcodes': barcodes.length,
          'local_batches': batches.length,
          'unresolved_supplier_names': unresolvedSupplierNames,
        };
      }

      if (result['status'] != 'accepted' && result['status'] != 'already_applied') {
        throw StateError('Cloud Catalogue Seed အတည်မပြုနိုင်ပါ: $result');
      }
      if (result['status'] == 'already_applied') {
        // Read the original atomic RPC counts for a retry after a lost response.
        final previousOperation = await client.from('sync_operations')
            .select('response')
            .eq('operation_id', operationId)
            .eq('pharmacy_id', pharmacyId)
            .maybeSingle();
        final previousResponse = previousOperation?['response'];
        if (previousResponse is! Map) {
          throw StateError(
            'Cloud က Upload အောင်မြင်ဟု ပြန်ပြောသော်လည်း မူလအရေအတွက်မှတ်တမ်း မတွေ့ပါ။ '
            'Local Queue ကို မဖြေရှင်းထားပါ။',
          );
        }
        for (final key in ['suppliers', 'products', 'barcodes', 'batches']) {
          result[key] = previousResponse[key];
        }
      }
      final canCompareCurrentCounts = result['status'] == 'accepted' ||
          (snapshotOutboxMaxId > 0 && currentOutboxMaxId == snapshotOutboxMaxId);
      if (canCompareCurrentCounts) {
        final uploadedSuppliers = (result['suppliers'] as num?)?.toInt() ?? -1;
        final uploadedProducts = (result['products'] as num?)?.toInt() ?? -1;
        final uploadedBatches = (result['batches'] as num?)?.toInt() ?? -1;
        final uploadedBarcodes = (result['barcodes'] as num?)?.toInt() ?? -1;
        if (uploadedSuppliers != suppliers.length ||
            uploadedProducts != products.length ||
            uploadedBatches != batches.length ||
            uploadedBarcodes != barcodes.length) {
          throw StateError(
            'Cloud Catalogue အရေအတွက် မပြည့်စုံပါ။ '
            'Supplier ' + uploadedSuppliers.toString() + '/' + suppliers.length.toString() + ', '
            'Product ' + uploadedProducts.toString() + '/' + products.length.toString() + ', '
            'Barcode ' + uploadedBarcodes.toString() + '/' + barcodes.length.toString() + ', '
            'Batch ' + uploadedBatches.toString() + '/' + batches.length.toString() + '. '
            'Local Queue ကို မဖြေရှင်းသေးပါ။',
          );
        }
      }

      final completedAt = DateTime.now().toUtc().toIso8601String();
      await db.transaction((txn) async {
        await txn.insert('sync_state', {
          'key': 'catalogue_seed_completed_at',
          'value': completedAt,
          'updated_at': completedAt,
        }, conflictAlgorithm: ConflictAlgorithm.replace);

        // Resolve only queue events that existed before the uploaded snapshot
        // boundary. New edits made while the RPC was in flight stay pending.
        await txn.rawUpdate(
          "UPDATE sync_outbox SET status='synced', last_error=NULL "
          "WHERE id <= ? "
          "AND entity_type IN ('suppliers','products','product_barcodes','batches') "
          "AND operation='upsert' AND status IN ('pending','failed','conflict')",
          [snapshotOutboxMaxId],
        );

        // Mark a local row synced only if its version still matches the snapshot.
        Future<void> markSnapshotRowsSynced(
          String table,
          List<Map<String, Object?>> rows,
        ) async {
          for (final row in rows) {
            await txn.update(
              table,
              {'sync_status': 'synced'},
              where: 'cloud_uuid = ? AND sync_version = ? AND NOT EXISTS ('
                  'SELECT 1 FROM sync_outbox WHERE entity_uuid = ? AND entity_type = ? '
                  'AND id > ? AND status IN (\'pending\',\'failed\',\'conflict\',\'in_progress\'))',
              whereArgs: [
                row['cloud_uuid'], row['sync_version'] ?? 1,
                row['cloud_uuid'], table, snapshotOutboxMaxId,
              ],
            );
          }
        }

        await markSnapshotRowsSynced('suppliers', supplierRows);
        await markSnapshotRowsSynced('products', productRows);
        await markSnapshotRowsSynced('product_barcodes', barcodeRows);
        await markSnapshotRowsSynced('batches', batchRows);

        await txn.rawUpdate(
          "UPDATE sync_conflicts SET resolved_at=? "
          "WHERE entity_type='batches' AND resolved_at IS NULL "
          "AND operation_uuid IN (SELECT operation_uuid FROM sync_outbox "
          "WHERE entity_type='batches' AND id <= ?)",
          [completedAt, snapshotOutboxMaxId],
        );
      });

      return {
        ...result,
        'suppliers': result['suppliers'] ?? suppliers.length,
        'products': result['products'] ?? products.length,
        'barcodes': result['barcodes'] ?? barcodes.length,
        'batches': result['batches'] ?? batches.length,
        'local_suppliers': suppliers.length,
        'local_products': products.length,
        'local_barcodes': barcodes.length,
        'local_batches': batches.length,
        'unresolved_supplier_names': unresolvedSupplierNames,
      };
    } finally {
      _running = false;
    }
  }
}

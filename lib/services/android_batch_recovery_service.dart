import 'package:supabase_flutter/supabase_flutter.dart';
import '../database/database_helper.dart';

/// Adds only missing Cloud batch rows. Existing Cloud quantities are never updated.
class AndroidBatchRecoveryService {
  AndroidBatchRecoveryService._();
  static final instance = AndroidBatchRecoveryService._();
  bool _running = false;

  String _clean(Object? value) => (value ?? '').toString().trim();

  String _stamp(Object? value) {
    final parsed = DateTime.tryParse(_clean(value));
    return (parsed ?? DateTime.now()).toUtc().toIso8601String();
  }

  Future<Map<String, dynamic>> recoverMissingBatches() async {
    if (_running) return {'status': 'busy'};
    _running = true;
    try {
      final client = Supabase.instance.client;
      final user = client.auth.currentUser;
      if (user == null) throw StateError('Cloud အကောင့် Login ဝင်ထားရန် လိုအပ်သည်');

      final db = await DatabaseHelper.instance.database;
      final stateRows = await db.query('sync_state',
        columns: ['key', 'value'],
        where: 'key IN (?, ?)',
        whereArgs: ['pharmacy_id', 'device_uuid']);
      final state = {for (final row in stateRows)
        row['key'].toString(): _clean(row['value'])};
      final pharmacyId = state['pharmacy_id'] ?? '';
      final deviceId = state['device_uuid'] ?? '';
      if (pharmacyId.isEmpty || deviceId.isEmpty) {
        throw StateError('Pharmacy ID သို့မဟုတ် Device ID မပြည့်စုံပါ');
      }

      final device = await client.from('devices').select('id')
        .eq('id', deviceId).eq('pharmacy_id', pharmacyId)
        .eq('user_id', user.id).maybeSingle();
      if (device == null) throw StateError('ဒီ Device ၏ Cloud မှတ်ပုံတင်မှု မတွေ့ပါ');

      final productRows = await client.from('products').select('id')
        .eq('pharmacy_id', pharmacyId);
      final supplierRows = await client.from('suppliers').select('id')
        .eq('pharmacy_id', pharmacyId);
      final cloudProductIds = productRows.map((r) => _clean(r['id'])).toSet();
      final cloudSupplierIds = supplierRows.map((r) => _clean(r['id'])).toSet();

      final localRows = await db.rawQuery('''
        SELECT b.id, b.cloud_uuid, b.buying_cost, b.selling_price, b.qty,
               b.expiry_date, b.supplier, b.source_key, b.created_at,
               b.sync_updated_at, b.sync_version, b.deleted_at,
               p.cloud_uuid AS product_uuid, s.cloud_uuid AS supplier_uuid
        FROM batches b
        JOIN products p ON p.id = b.product_id
        LEFT JOIN suppliers s ON LOWER(TRIM(s.name)) = LOWER(TRIM(b.supplier))
        ORDER BY b.id ASC
      ''');
      if (localRows.isEmpty) throw StateError('Local Stock Batch မရှိပါ');

      final batches = <Map<String, dynamic>>[];
      final ids = <String>{};
      final missingProducts = <String>{};
      final missingSuppliers = <String>{};
      for (final row in localRows) {
        final id = _clean(row['cloud_uuid']);
        final productId = _clean(row['product_uuid']);
        final supplierName = _clean(row['supplier']);
        final rawSupplierId = _clean(row['supplier_uuid']);
        final supplierId = rawSupplierId.isEmpty ? null : rawSupplierId;
        final qty = (row['qty'] as num?)?.toDouble();
        final cost = (row['buying_cost'] as num?)?.toDouble();
        final price = (row['selling_price'] as num?)?.toDouble();
        if (id.isEmpty || !ids.add(id) || qty == null ||
            !qty.isFinite || qty < 0 ||
            (cost != null && (!cost.isFinite || cost < 0)) ||
            (price != null && (!price.isFinite || price < 0))) {
          throw StateError('Batch UUID/Qty/ဈေးနှုန်း မမှန်ပါ (Local Batch ID: ${row['id']})');
        }
        if (!cloudProductIds.contains(productId)) missingProducts.add(productId);
        if (supplierId != null && !cloudSupplierIds.contains(supplierId)) {
          missingSuppliers.add(supplierName);
        }
        if (supplierName.isNotEmpty && supplierId == null) {
          // Keep the supplier name snapshot; never guess a supplier UUID.
          batches.add({
            'id': id, 'product_id': productId,
            'buying_cost': row['buying_cost'], 'selling_price': row['selling_price'],
            'qty': qty, 'expiry_date': _clean(row['expiry_date']).isEmpty ? null : _clean(row['expiry_date']),
            'supplier_id': null, 'supplier_name_snapshot': supplierName,
            'source_key': _clean(row['source_key']).isEmpty ? null : _clean(row['source_key']),
            'created_at': _stamp(row['created_at']), 'updated_at': _stamp(row['sync_updated_at'] ?? row['created_at']),
            'deleted_at': row['deleted_at'], 'version': row['sync_version'] ?? 1,
          });
        } else {
          batches.add({
            'id': id, 'product_id': productId,
            'buying_cost': row['buying_cost'], 'selling_price': row['selling_price'],
            'qty': qty, 'expiry_date': _clean(row['expiry_date']).isEmpty ? null : _clean(row['expiry_date']),
            'supplier_id': supplierId, 'supplier_name_snapshot': supplierName.isEmpty ? null : supplierName,
            'source_key': _clean(row['source_key']).isEmpty ? null : _clean(row['source_key']),
            'created_at': row['created_at'], 'updated_at': row['sync_updated_at'] ?? row['created_at'],
            'deleted_at': row['deleted_at'], 'version': row['sync_version'] ?? 1,
          });
        }
      }
      if (missingProducts.isNotEmpty) {
        throw StateError('Cloud မှာ မတွေ့သော Product UUID ${missingProducts.length} ခုရှိသည်။ Batch Recovery ကို ရပ်ထားသည်။');
      }
      if (missingSuppliers.isNotEmpty) {
        throw StateError('Cloud မှာ မတွေ့သော Supplier UUID ရှိသည်: ${missingSuppliers.join(', ')}');
      }

      final response = await client.rpc('recover_missing_pharmacy_batches', params: {
        'p_pharmacy_id': pharmacyId,
        'p_device_id': deviceId,
        'p_batches': batches,
      });
      return Map<String, dynamic>.from(response as Map);
    } finally {
      _running = false;
    }
  }
}

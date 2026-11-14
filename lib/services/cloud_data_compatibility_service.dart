import 'package:sqflite/sqflite.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../database/database_helper.dart';

/// Read-only preflight for identity and business-field consistency.
class CloudDataCompatibilityService {
  CloudDataCompatibilityService._();
  static final instance = CloudDataCompatibilityService._();

  static const tables = <String>[
    'suppliers', 'products', 'product_barcodes', 'batches',
    'purchase_headers', 'purchase_items', 'sales', 'sale_items',
    'expenses', 'stock_movements', 'stock_adjustments',
  ];

  // Local field -> Cloud field. Foreign keys are excluded because local
  // integer IDs must first be translated to Cloud UUIDs.
  static const businessFields = <String, Map<String, String>>{
    'suppliers': {'name':'name','phone':'phone','address':'address','note':'note'},
    'products': {'name':'name','name_key':'name_key','barcode':'barcode','min_stock':'min_stock'},
    'product_barcodes': {'barcode':'barcode','kind':'kind'},
    'batches': {'qty':'qty','buying_cost':'buying_cost','selling_price':'selling_price','expiry_date':'expiry_date','supplier':'supplier_name_snapshot'},
    'purchase_headers': {'total':'total','supplier':'supplier_name_snapshot'},
    'purchase_items': {'qty':'qty','cost':'cost'},
    'sales': {'receipt_number':'receipt_number','total':'total','profit':'profit'},
    'sale_items': {'qty':'qty','unit_price':'unit_price','unit_cost':'unit_cost'},
    'expenses': {'category':'category','amount':'amount','description':'description'},
    'stock_movements': {'kind':'kind','qty':'qty'},
    'stock_adjustments': {'system_qty':'system_qty','counted_qty':'counted_qty','difference':'difference','reason':'reason'},
  };

  String _normal(Object? value) {
    if (value == null) return '';
    if (value is num) return value.toDouble().toStringAsFixed(6);
    final text = value.toString().trim();
    final number = num.tryParse(text);
    if (number != null) return number.toDouble().toStringAsFixed(6);
    return text;
  }

  Future<Map<String, dynamic>> check() async {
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
      throw StateError('Pharmacy ID / Device ID မပြည့်စုံပါ');
    }
    final device = await client.from('devices').select('id')
      .eq('id', deviceId).eq('pharmacy_id', pharmacyId)
      .eq('user_id', user.id).maybeSingle();
    if (device == null) throw StateError('ဒီဖုန်း၏ Cloud Device မှတ်ပုံတင်မှု မတွေ့ပါ');

    final details = <String, Map<String, dynamic>>{};
    var allMatch = true;
    for (final table in tables) {
      final localRows = await db.query(table);
      final localById = <String, Map<String, Object?>>{};
      var missingUuid = 0;
      for (final row in localRows) {
        final id = (row['cloud_uuid'] ?? '').toString().trim();
        if (id.isEmpty) { missingUuid++; }
        else if (table == 'suppliers' &&
            (row['deleted_at'] ?? '').toString().trim().isNotEmpty) {
          // A locally deleted supplier is a tombstone. It is considered
          // reconciled once its Cloud row has been physically removed.
          continue;
        } else { localById[id] = row; }
      }

      final cloudById = <String, Map<String, dynamic>>{};
      var offset = 0;
      const pageSize = 500;
      while (true) {
        final page = await client.from(table).select('*')
          .eq('pharmacy_id', pharmacyId).order('id')
          .range(offset, offset + pageSize - 1);
        for (final row in page) {
          final id = (row['id'] ?? '').toString();
          if (id.isNotEmpty) cloudById[id] = Map<String, dynamic>.from(row);
        }
        if (page.length < pageSize) break;
        offset += pageSize;
      }
      final localIds = localById.keys.toSet();
      final cloudIds = cloudById.keys.toSet();
      final localOnly = localIds.difference(cloudIds);
      final cloudOnly = cloudIds.difference(localIds);
      final fieldMismatches = <Map<String, dynamic>>[];
      for (final id in localIds.intersection(cloudIds)) {
        final local = localById[id]!;
        final cloud = cloudById[id]!;
        final differences = <String, Map<String, String>>{};
        for (final field in businessFields[table]!.entries) {
          final localValue = _normal(local[field.key]);
          final cloudValue = _normal(cloud[field.value]);
          if (localValue != cloudValue) {
            differences[field.key] = {'local': localValue, 'cloud': cloudValue};
          }
        }
        // Soft-delete state is meaningful only for tables that expose it.
        if (cloud.containsKey('deleted_at') || table == 'suppliers') {
          final localDeleted = (local['deleted_at'] ?? '').toString().trim().isNotEmpty;
          final cloudDeleted = cloud.containsKey('deleted_at') &&
              (cloud['deleted_at'] ?? '').toString().trim().isNotEmpty;
          if (localDeleted != cloudDeleted) {
            differences['deleted_at'] = {'local': '$localDeleted', 'cloud': '$cloudDeleted'};
          }
        }
        if (differences.isNotEmpty) {
          fieldMismatches.add({'id': id, 'fields': differences});
        }
      }
      final matched = missingUuid == 0 && localOnly.isEmpty &&
          cloudOnly.isEmpty && fieldMismatches.isEmpty;
      allMatch = allMatch && matched;
      details[table] = {
        'local_count': localRows.length,
        'cloud_count': cloudIds.length,
        'matched_count': localIds.intersection(cloudIds).length,
        'missing_uuid': missingUuid,
        'local_only': localOnly.length,
        'cloud_only': cloudOnly.length,
        'field_mismatch': fieldMismatches.length,
        'matched': matched,
        'local_only_samples': localOnly.take(5).toList(),
        'cloud_only_samples': cloudOnly.take(5).toList(),
        'field_mismatch_samples': fieldMismatches.take(5).toList(),
      };
    }

    final pending = Sqflite.firstIntValue(await db.rawQuery(
      "SELECT COUNT(*) FROM sync_outbox WHERE status IN ('pending','failed','in_progress')")) ?? 0;
    final conflicts = Sqflite.firstIntValue(await db.rawQuery(
      "SELECT COUNT(*) FROM sync_conflicts WHERE resolved_at IS NULL")) ?? 0;
    final queueConflicts = Sqflite.firstIntValue(await db.rawQuery(
      "SELECT COUNT(*) FROM sync_outbox WHERE status='conflict'")) ?? 0;
    final integrity = await DatabaseHelper.instance.cloudSyncPreflight();
    final integrityProblems = integrity.entries
      .where((e) => e.key.startsWith('missing_uuid_') || e.key.startsWith('orphan_'))
      .fold<int>(0, (sum, e) => sum + e.value);
    return {
      'checked_at': DateTime.now().toUtc().toIso8601String(),
      'tables': details,
      'all_match': allMatch,
      'pending': pending,
      'conflicts': conflicts + queueConflicts,
      'integrity_problems': integrityProblems,
      'ready': allMatch && pending == 0 && conflicts == 0 && integrityProblems == 0,
    };
  }
}

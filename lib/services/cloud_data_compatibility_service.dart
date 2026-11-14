import 'package:sqflite/sqflite.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../database/database_helper.dart';

/// Read-only identity preflight. It compares Cloud UUID sets, not just row counts.
class CloudDataCompatibilityService {
  CloudDataCompatibilityService._();
  static final instance = CloudDataCompatibilityService._();

  static const tables = <String>[
    'suppliers', 'products', 'product_barcodes', 'batches',
    'purchase_headers', 'purchase_items', 'sales', 'sale_items',
    'expenses', 'stock_movements', 'stock_adjustments',
  ];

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
      final localRows = await db.query(table, columns: ['cloud_uuid']);
      final localIds = <String>{};
      var missingUuid = 0;
      for (final row in localRows) {
        final id = (row['cloud_uuid'] ?? '').toString().trim();
        if (id.isEmpty) { missingUuid++; } else { localIds.add(id); }
      }

      final cloudIds = <String>{};
      var offset = 0;
      const pageSize = 500;
      while (true) {
        final page = await client.from(table).select('id')
          .eq('pharmacy_id', pharmacyId).order('id')
          .range(offset, offset + pageSize - 1);
        for (final row in page) {
          final id = (row['id'] ?? '').toString();
          if (id.isNotEmpty) cloudIds.add(id);
        }
        if (page.length < pageSize) break;
        offset += pageSize;
      }
      final localOnly = localIds.difference(cloudIds);
      final cloudOnly = cloudIds.difference(localIds);
      final matched = missingUuid == 0 && localOnly.isEmpty && cloudOnly.isEmpty;
      allMatch = allMatch && matched;
      details[table] = {
        'local_count': localRows.length,
        'cloud_count': cloudIds.length,
        'matched_count': localIds.intersection(cloudIds).length,
        'missing_uuid': missingUuid,
        'local_only': localOnly.length,
        'cloud_only': cloudOnly.length,
        'matched': matched,
        'local_only_samples': localOnly.take(5).toList(),
        'cloud_only_samples': cloudOnly.take(5).toList(),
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

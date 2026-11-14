import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';
import 'package:sqflite/sqflite.dart';

import '../database/database_helper.dart';

/// Coordinates the owner-only Cloud cleanup and its matching local transaction.
class TestDataCleanupService {
  TestDataCleanupService._();
  static final instance = TestDataCleanupService._();

  static const tables = <String>[
    'sales', 'sale_items', 'purchase_headers', 'purchase_items',
    'expenses', 'stock_movements', 'stock_adjustments', 'batches',
  ];

  Future<Map<String, dynamic>> _context() async {
    final client = Supabase.instance.client;
    final user = client.auth.currentUser;
    if (user == null) throw StateError('Cloud အကောင့် Login ဝင်ထားရန် လိုအပ်သည်');
    final db = await DatabaseHelper.instance.database;
    final rows = await db.query('sync_state',
      where: 'key IN (?, ?)', whereArgs: ['pharmacy_id', 'device_uuid']);
    final state = <String, String>{};
    for (final row in rows) {
      state[row['key'].toString()] = (row['value'] ?? '').toString();
    }
    final pharmacyId = state['pharmacy_id'] ?? '';
    final deviceId = state['device_uuid'] ?? '';
    if (pharmacyId.isEmpty || deviceId.isEmpty) {
      throw StateError('Pharmacy ID သို့မဟုတ် Device ID မပြည့်စုံပါ');
    }
    final member = await client.from('pharmacy_members').select('role,active')
      .eq('pharmacy_id', pharmacyId).eq('user_id', user.id)
      .eq('active', true).maybeSingle();
    if (member == null || member['role'] != 'owner') {
      throw StateError('ဒီလုပ်ဆောင်ချက်ကို ဆိုင်ပိုင်ရှင် Owner သာ လုပ်ဆောင်နိုင်ပါသည်');
    }
    final device = await client.from('devices').select('id')
      .eq('id', deviceId).eq('pharmacy_id', pharmacyId)
      .eq('user_id', user.id).maybeSingle();
    if (device == null) throw StateError('ဒီဖုန်း၏ Cloud Device မှတ်ပုံတင်မှု မတွေ့ပါ');
    return {'client': client, 'db': db, 'user': user,
      'pharmacy_id': pharmacyId, 'device_id': deviceId};
  }

  Future<int> _cloudCount(SupabaseClient client, String table, String pharmacyId) async {
    var total = 0;
    var offset = 0;
    const pageSize = 500;
    while (true) {
      final rows = await client.from(table).select('id')
        .eq('pharmacy_id', pharmacyId)
        .order('id')
        .range(offset, offset + pageSize - 1);
      total += rows.length;
      if (rows.length < pageSize) break;
      offset += pageSize;
    }
    return total;
  }

  Future<Map<String, dynamic>> preview() async {
    final ctx = await _context();
    final client = ctx['client'] as SupabaseClient;
    final db = ctx['db'];
    final pharmacyId = ctx['pharmacy_id'] as String;
    final local = <String, int>{};
    final cloud = <String, int>{};
    for (final table in tables) {
      local[table] = (await db.rawQuery('SELECT COUNT(*) AS n FROM $table'))
        .first['n'] as int;
      final rows = await client.from(table).select('id').eq('pharmacy_id', pharmacyId);
      cloud[table] = rows.length;
    }
    final pending = SqfliteCount.value(await db.rawQuery(
      "SELECT COUNT(*) AS n FROM sync_outbox WHERE status IN ('pending','failed','in_progress')"));
    final conflicts = SqfliteCount.value(await db.rawQuery(
      "SELECT COUNT(*) AS n FROM sync_outbox WHERE status='conflict'"));
    final closingRows = await client.from('monthly_closings').select('id')
      .eq('pharmacy_id', pharmacyId);
    return {
      'local': local, 'cloud': cloud, 'outbox_pending': pending,
      'outbox_conflicts': conflicts, 'monthly_closings': closingRows.length,
      'can_cleanup': pending == 0 && conflicts == 0 && closingRows.isEmpty,
    };
  }

  Future<Map<String, dynamic>> backupAndClear() async {
    final ctx = await _context();
    final client = ctx['client'] as SupabaseClient;
    final db = ctx['db'];
    final pharmacyId = ctx['pharmacy_id'] as String;

    final check = await preview();
    if (check['can_cleanup'] != true) {
      throw StateError('Sync မပြီးသေးသောမှတ်တမ်း၊ Conflict သို့မဟုတ် လစဉ်စာရင်းပိတ်မှတ်တမ်း ရှိနေသောကြောင့် မရှင်းလင်းနိုင်ပါ');
    }

    // Persist the same operation ID before the remote call. If the app closes
    // after Cloud commits but before SQLite clears, retrying is idempotent.
    final saved = await db.query('sync_state', columns: ['value'],
      where: 'key=?', whereArgs: ['cleanup_operation_id'], limit: 1);
    final operationId = saved.isNotEmpty &&
        (saved.first['value'] ?? '').toString().isNotEmpty
      ? saved.first['value'].toString() : const Uuid().v4();
    await db.insert('sync_state', {
      'key': 'cleanup_operation_id', 'value': operationId,
      'updated_at': DateTime.now().toUtc().toIso8601String(),
    }, conflictAlgorithm: ConflictAlgorithm.replace);

    final backup = await DatabaseHelper.instance.createBackup();

    // Back up the Cloud side too: equal row counts do not prove that the
    // Local and Cloud records are identical, so retain both snapshots.
    final directory = await getApplicationDocumentsDirectory();
    final backupDirectory = Directory(p.join(directory.path, 'backups'));
    if (!await backupDirectory.exists()) {
      await backupDirectory.create(recursive: true);
    }
    final cloudTables = <String, List<Map<String, dynamic>>>{};
    for (final table in tables) {
      final records = <Map<String, dynamic>>[];
      var offset = 0;
      const pageSize = 500;
      while (true) {
        final page = await client.from(table).select('*')
          .eq('pharmacy_id', pharmacyId).order('id')
          .range(offset, offset + pageSize - 1);
        records.addAll(page.map((row) => Map<String, dynamic>.from(row as Map)));
        if (page.length < pageSize) break;
        offset += pageSize;
      }
      cloudTables[table] = records;
    }
    final stamp = DateTime.now().toUtc().toIso8601String().replaceAll(':', '-');
    final cloudBackup = File(p.join(
      backupDirectory.path, 'hein-pharmacy-cloud-before-cleanup-$stamp.json'));
    await cloudBackup.writeAsString(
      const JsonEncoder.withIndent('  ').convert({
        'format': 'hein-pharmacy-cloud-cleanup-backup',
        'format_version': 1,
        'created_at': DateTime.now().toUtc().toIso8601String(),
        'pharmacy_id': pharmacyId,
        'tables': cloudTables,
      }),
      flush: true,
    );

    final response = await client.rpc('clear_pharmacy_test_transactions', params: {
      'p_pharmacy_id': pharmacyId,
      'p_operation_id': operationId,
      'p_confirmation': 'CLEAR_TEST_TRANSACTIONS',
    });
    final result = Map<String, dynamic>.from(response as Map);
    if (result['status'] != 'completed' && result['status'] != 'already_completed') {
      throw StateError('Cloud ရှင်းလင်းမှု အတည်မပြုနိုင်ပါ: ${result['status']}');
    }

    await db.transaction((txn) async {
      // Child rows first. Catalogue, suppliers, barcodes and membership survive.
      for (final table in [
        'sale_items', 'sales', 'purchase_items', 'purchase_headers',
        'stock_adjustments', 'stock_movements', 'expenses', 'batches',
      ]) {
        await txn.delete(table);
      }
      await txn.delete('sync_outbox',
        where: 'entity_type IN (?, ?, ?, ?, ?, ?, ?, ?)',
        whereArgs: tables);
      await txn.delete('sync_state', where: 'key=?',
        whereArgs: ['cleanup_operation_id']);
      await txn.insert('sync_state', {
        'key': 'last_test_data_cleanup_at',
        'value': DateTime.now().toUtc().toIso8601String(),
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    });

    return {'status': 'completed', 'backup_path': backup.path,
      'cloud_result': result};
  }
}

class SqfliteCount {
  static int value(List<Map<String, Object?>> rows) =>
    (rows.first['n'] as num?)?.toInt() ?? 0;
}

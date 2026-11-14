import 'package:sqflite/sqflite.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../database/database_helper.dart';

/// Lists and removes one explicitly selected row from a Local/Cloud mismatch.
/// Only allow-listed pharmacy tables are addressable from this service.
class CloudMismatchRepairService {
  CloudMismatchRepairService._();
  static final instance = CloudMismatchRepairService._();

  static const tables = <String>[
    'suppliers', 'products', 'product_barcodes', 'batches',
    'purchase_headers', 'purchase_items', 'sales', 'sale_items',
    'expenses', 'stock_movements', 'stock_adjustments',
  ];

  static const labels = <String, String>{
    'suppliers': 'Supplier', 'products': 'ဆေး Master',
    'product_barcodes': 'Barcode', 'batches': 'Stock Batch',
    'purchase_headers': 'အဝယ်ဘောင်ချာ', 'purchase_items': 'အဝယ်အသေးစိတ်',
    'sales': 'အရောင်းဘောင်ချာ', 'sale_items': 'အရောင်းအသေးစိတ်',
    'expenses': 'အသုံးစရိတ်', 'stock_movements': 'Stock Movement',
    'stock_adjustments': 'Stock Adjustment',
  };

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
      throw StateError('Pharmacy ID / Device ID မပြည့်စုံပါ');
    }
    final member = await client.from('pharmacy_members').select('role,active')
      .eq('pharmacy_id', pharmacyId).eq('user_id', user.id)
      .eq('active', true).maybeSingle();
    if (member == null || member['role'] != 'owner') {
      throw StateError('Data များဖျက်ရန် ဆိုင်ပိုင်ရှင် Owner သာ ခွင့်ပြုပါသည်');
    }
    final device = await client.from('devices').select('id')
      .eq('id', deviceId).eq('pharmacy_id', pharmacyId)
      .eq('user_id', user.id).maybeSingle();
    if (device == null) throw StateError('ဒီဖုန်း၏ Cloud Device မှတ်ပုံတင်မှု မတွေ့ပါ');
    return {'client': client, 'db': db, 'pharmacy_id': pharmacyId};
  }

  Future<List<Map<String, dynamic>>> mismatchRows(
    String table, String kind,
  ) async {
    if (!tables.contains(table)) throw ArgumentError('Unknown table');
    if (!['local_only', 'cloud_only', 'missing_uuid'].contains(kind)) {
      throw ArgumentError('Unknown mismatch type');
    }
    final ctx = await _context();
    final db = ctx['db'] as Database;
    final client = ctx['client'] as SupabaseClient;
    final pharmacyId = ctx['pharmacy_id'] as String;
    final localRows = await db.query(table);
    final localIds = localRows.map((r) => (r['cloud_uuid'] ?? '').toString())
      .where((v) => v.isNotEmpty).toSet();
    final cloudRows = <Map<String, dynamic>>[];
    var offset = 0;
    const pageSize = 500;
    while (true) {
      final page = await client.from(table).select('*')
        .eq('pharmacy_id', pharmacyId).order('id')
        .range(offset, offset + pageSize - 1);
      cloudRows.addAll(page.map((r) => Map<String, dynamic>.from(r)));
      if (page.length < pageSize) break;
      offset += pageSize;
    }
    if (kind == 'missing_uuid') {
      return localRows.where((r) => (r['cloud_uuid'] ?? '').toString().trim().isEmpty)
        .map((r) => Map<String, dynamic>.from(r)).toList();
    }
    if (kind == 'local_only') {
      return localRows.where((r) {
        final id = (r['cloud_uuid'] ?? '').toString().trim();
        return id.isNotEmpty && !cloudRows.any((c) => c['id']?.toString() == id);
      }).map((r) => Map<String, dynamic>.from(r)).toList();
    }
    return cloudRows.where((r) => !localIds.contains((r['id'] ?? '').toString()))
      .map((r) => Map<String, dynamic>.from(r)).toList();
  }

  Future<void> deleteLocal(String table, int localId, {String? cloudUuid}) async {
    if (!tables.contains(table)) throw ArgumentError('Unknown table');
    final ctx = await _context();
    final db = ctx['db'] as Database;
    final rows = await db.query(table, where: 'id=?', whereArgs: [localId], limit: 1);
    if (rows.isEmpty) throw StateError('Local မှတ်တမ်းကို မတွေ့တော့ပါ။ ပြန်စစ်ပါ။');
    final uuid = (rows.first['cloud_uuid'] ?? '').toString();
    if (cloudUuid != null && uuid != cloudUuid) {
      throw StateError('မှတ်တမ်း ပြောင်းလဲသွားပါသည်။ စာရင်းကို ပြန်ဖွင့်ပါ။');
    }
    if (uuid.isNotEmpty) {
      final queued = Sqflite.firstIntValue(await db.rawQuery(
        "SELECT COUNT(*) FROM sync_outbox WHERE entity_type=? AND entity_uuid=? AND status IN ('pending','failed','in_progress','conflict')",
        [table, uuid])) ?? 0;
      if (queued > 0) throw StateError('ဒီမှတ်တမ်းတွင် Sync Queue / Conflict ရှိနေသောကြောင့် အရင်ဖြေရှင်းပါ။');
    }
    await db.transaction((txn) async {
      final changed = await txn.delete(table, where: 'id=?', whereArgs: [localId]);
      if (changed != 1) throw StateError('Local မှတ်တမ်းကို ဖျက်မရပါ။');
    });
  }

  Future<void> deleteCloud(String table, String cloudId) async {
    if (!tables.contains(table) || cloudId.trim().isEmpty) {
      throw ArgumentError('Invalid Cloud record');
    }
    final ctx = await _context();
    final client = ctx['client'] as SupabaseClient;
    final pharmacyId = ctx['pharmacy_id'] as String;
    final result = await client.from(table).delete()
      .eq('id', cloudId).eq('pharmacy_id', pharmacyId).select('id');
    if (result.isEmpty) {
      throw StateError('Cloud မှတ်တမ်းကို မတွေ့ပါ သို့မဟုတ် ဖျက်ခွင့်မရှိပါ။ ပြန်စစ်ပါ။');
    }
  }
}

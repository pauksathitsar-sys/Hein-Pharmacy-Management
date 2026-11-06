import 'dart:convert';

import 'package:sqflite/sqflite.dart';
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

  static const _directTables = <String>{'suppliers', 'products'};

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
        if (!_directTables.contains(table) ||
            (entry['operation'] ?? 'upsert') != 'upsert') {
          deferred++;
          continue;
        }
        final outboxId = (entry['id'] as num).toInt();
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
          } else {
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

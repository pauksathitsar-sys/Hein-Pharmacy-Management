import 'dart:io';

import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:sqflite/sqflite.dart';

import '../database/database_helper.dart';
import 'android_outbox_sync_service.dart';
import 'android_cloud_pull_service.dart';

/// Serializes every user-triggered and automatic Cloud Sync workflow.
///
/// The underlying push and pull services remain separate because their
/// transaction and conflict rules differ. This coordinator owns ordering and
/// prevents manual, automatic, and full sync operations from overlapping.
class CloudSyncCoordinator {
  CloudSyncCoordinator._();

  static final instance = CloudSyncCoordinator._();
  bool _running = false;

  Future<Map<String, dynamic>> pullOnly() => _run(() async {
        final pull = await AndroidCloudPullService.instance.pullAllAvailableData(allowLegacyBarcodeRelink: Platform.isWindows);
        return {'status': pull['status'], 'pull': pull};
      });

  Future<Map<String, dynamic>> pushOnly({int limit = 100}) => _run(() async {
        final push = await AndroidOutboxSyncService.instance.syncPending(limit: limit);
        return {'status': push['status'], 'push': push};
      });

  /// Manual Full Sync: push queued local changes, then restore Cloud changes.
  Future<Map<String, dynamic>> fullSync({int limit = 100}) => _run(() async {
        final push = await AndroidOutboxSyncService.instance.syncPending(limit: limit);
        if (push['status'] == 'busy') {
          return {'status': 'busy', 'stage': 'push', 'push': push};
        }
        final pull = await AndroidCloudPullService.instance.pullAllAvailableData(allowLegacyBarcodeRelink: Platform.isWindows);
        if (pull['status'] == 'busy') {
          return {'status': 'busy', 'stage': 'pull', 'push': push, 'pull': pull};
        }
        return {
          'status': pull['status'] == 'completed_with_issues' ||
                  (push['failed'] as num? ?? 0) > 0 ||
                  (push['busy'] as num? ?? 0) > 0
              ? 'completed_with_issues'
              : 'completed',
          'push': push,
          'pull': pull,
        };
      });

  /// Automatic sync pulls first to avoid pushing stale catalogue snapshots,
  /// then pushes queued local changes and pulls once more to confirm the result.
  Future<Map<String, dynamic>> autoSync() => _run(() async {
        final before = await AndroidCloudPullService.instance.pullAllAvailableData(allowLegacyBarcodeRelink: Platform.isWindows);
        if (before['status'] == 'busy') {
          return {'status': 'busy', 'stage': 'initial_pull', 'before': before};
        }
        final push = await AndroidOutboxSyncService.instance.syncPending();
        if (push['status'] == 'busy') {
          return {'status': 'busy', 'stage': 'push', 'before': before, 'push': push};
        }
        final after = await AndroidCloudPullService.instance.pullAllAvailableData(allowLegacyBarcodeRelink: Platform.isWindows);
        if (after['status'] == 'busy') {
          return {'status': 'busy', 'stage': 'final_pull', 'before': before,
            'push': push, 'after': after};
        }
        return {
          'status': after['status'] == 'completed_with_issues' ||
                  before['status'] == 'completed_with_issues' ||
                  (push['failed'] as num? ?? 0) > 0 ||
                  (push['busy'] as num? ?? 0) > 0
              ? 'completed_with_issues'
              : 'completed',
          'before': before,
          'push': push,
          'after': after,
        };
      });

  Future<Map<String, dynamic>> _run(
    Future<Map<String, dynamic>> Function() action,
  ) async {
    if (_running) return {'status': 'busy'};
    _running = true;
    try {
      final client = Supabase.instance.client;
      if (client.auth.currentUser == null) {
        throw StateError('Cloud အကောင့် Login ဝင်ထားရန် လိုအပ်သည်');
      }

      // Keep legacy local catalogue/outbox data safe after the Cloud reset.
      // The first device must complete the explicit atomic catalogue seed before
      // ordinary queue sync can push individual legacy rows into an empty stock.
      final db = await DatabaseHelper.instance.database;
      final stateRows = await db.query(
        'sync_state',
        columns: ['key', 'value'],
        where: 'key IN (?, ?, ?)',
        whereArgs: ['pharmacy_id', 'catalogue_seed_completed_at', 'catalogue_seed_operation_uuid'],
      );
      final state = <String, String>{
        for (final row in stateRows)
          row['key'].toString(): (row['value'] ?? '').toString(),
      };
      final localBatches = Sqflite.firstIntValue(
        await db.rawQuery('SELECT COUNT(*) FROM batches'),
      ) ?? 0;
      if ((state['catalogue_seed_completed_at'] ?? '').isEmpty &&
          localBatches > 0) {
        final pharmacyId = state['pharmacy_id'] ?? '';
        final seedOperationId = state['catalogue_seed_operation_uuid'] ?? '';
        if (seedOperationId.isNotEmpty) {
          throw StateError(
            'Catalogue Cloud Upload လုပ်ငန်းစဉ် မပြီးသေးပါ။ '
            'ပြီးဆုံးကြောင်း အတည်ပြုပြီးမှ ပုံမှန် Sync လုပ်နိုင်ပါမည်။',
          );
        }
        if (pharmacyId.isNotEmpty) {
          final cloudBatches = await client.from('batches').select('id')
              .eq('pharmacy_id', pharmacyId).limit(1);
          if (cloudBatches.isEmpty) {
            throw StateError(
              'Cloud Stock အခြေခံစာရင်း မတင်ရသေးပါ။ '
              'Catalogue Cloud Upload ကို အရင်အောင်မြင်အောင် လုပ်ပါ။ '
              'Local Stock နဲ့ Sync Queue ကို မဖျက်ထားပါ။',
            );
          }
        }
      }
      return await action();
    } finally {
      _running = false;
    }
  }
}

import 'package:supabase_flutter/supabase_flutter.dart';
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
        final pull = await AndroidCloudPullService.instance.pullAllAvailableData();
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
        final pull = await AndroidCloudPullService.instance.pullAllAvailableData();
        if (pull['status'] == 'busy') {
          return {'status': 'busy', 'stage': 'pull', 'push': push, 'pull': pull};
        }
        return {
          'status': pull['status'] == 'completed_with_issues' ||
                  (push['failed'] as num? ?? 0) > 0
              ? 'completed_with_issues'
              : 'completed',
          'push': push,
          'pull': pull,
        };
      });

  /// Automatic sync pulls first to avoid pushing stale catalogue snapshots,
  /// then pushes queued local changes and pulls once more to confirm the result.
  Future<Map<String, dynamic>> autoSync() => _run(() async {
        final before = await AndroidCloudPullService.instance.pullAllAvailableData();
        if (before['status'] == 'busy') {
          return {'status': 'busy', 'stage': 'initial_pull', 'before': before};
        }
        final push = await AndroidOutboxSyncService.instance.syncPending();
        if (push['status'] == 'busy') {
          return {'status': 'busy', 'stage': 'push', 'before': before, 'push': push};
        }
        final after = await AndroidCloudPullService.instance.pullAllAvailableData();
        if (after['status'] == 'busy') {
          return {'status': 'busy', 'stage': 'final_pull', 'before': before,
            'push': push, 'after': after};
        }
        return {
          'status': after['status'] == 'completed_with_issues' ||
                  before['status'] == 'completed_with_issues' ||
                  (push['failed'] as num? ?? 0) > 0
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
    if (Supabase.instance.client.auth.currentUser == null) {
      throw StateError('Cloud အကောင့် Login ဝင်ထားရန် လိုအပ်သည်');
    }
    final db = await DatabaseHelper.instance.database;
    final resetRows = await db.query(
      'sync_state',
      columns: ['value'],
      where: 'key = ?',
      whereArgs: ['fresh_start_required'],
      limit: 1,
    );
    if (resetRows.isNotEmpty &&
        (resetRows.first['value'] ?? '').toString() == 'true') {
      throw StateError(
        'Cloud Sync မလုပ်နိုင်သေးပါ။ Local Data အဟောင်းများကို အရင်ရှင်းလင်းပါ။',
      );
    }
    _running = true;
    try {
      return await action();
    } finally {
      _running = false;
    }
  }
}

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:sqflite/sqflite.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../database/database_helper.dart';
import '../services/android_outbox_sync_service.dart';
import '../services/android_cloud_pull_service.dart';

class CloudSyncStatusScreen extends StatefulWidget {
  const CloudSyncStatusScreen({super.key});
  @override
  State<CloudSyncStatusScreen> createState() => _CloudSyncStatusScreenState();
}

class _CloudSyncStatusScreenState extends State<CloudSyncStatusScreen> {
  bool loading = true;
  bool syncing = false;
  bool pulling = false;
  bool pullingExpenses = false;
  Map<String, dynamic> expensePullResult = {};
  bool pullingMovements = false;
  Map<String, dynamic> movementPullResult = {};
  bool pullingAdjustments = false;
  Map<String, dynamic> adjustmentPullResult = {};
  bool batchPreviewing = false;
  bool identityPreviewing = false;
  Map<String, dynamic> batchPreview = {};
  Map<String, dynamic> identityPreview = {};
  String? error;
  Map<String, Object?> status = {};
  List<Map<String, Object?>> conflictRows = [];
  bool runningDiagnostics = false;
  String diagnosticsReport = '';

  @override
  void initState() { super.initState(); _load(); }

  Future<void> _load() async {
    setState(() { loading = true; error = null; });
    try {
      final db = await DatabaseHelper.instance.database;
      Future<int> count(String table) async =>
          Sqflite.firstIntValue(await db.rawQuery('SELECT COUNT(*) FROM $table')) ?? 0;
      final rows = await db.query('sync_state',
          where: 'key IN (?, ?, ?)', whereArgs: ['pharmacy_id', 'device_uuid', 'cloud_enabled']);
      final state = <String, String>{};
      for (final row in rows) { state[row['key'].toString()] = (row['value'] ?? '').toString(); }
      final client = Supabase.instance.client;
      final user = client.auth.currentUser;
      var reachable = false;
      var deviceId = state['device_uuid'] ?? '';
      String? remoteError;
      if (user != null && (state['pharmacy_id'] ?? '').isNotEmpty) {
        try {
          await client.from('pharmacies')
              .select('id').eq('id', state['pharmacy_id']!).single();
          reachable = true;
          if (deviceId.isEmpty) {
            final devices = await client.from('devices').select('id')
                .eq('pharmacy_id', state['pharmacy_id']!)
                .eq('user_id', user.id).limit(1);
            if (devices.isNotEmpty) {
              deviceId = devices.first['id'].toString();
              await db.insert('sync_state', {
                'key': 'device_uuid', 'value': deviceId,
                'updated_at': DateTime.now().toUtc().toIso8601String(),
              }, conflictAlgorithm: ConflictAlgorithm.replace);
            }
          }
        } catch (e) { remoteError = e.toString(); }
      }
      final pending = Sqflite.firstIntValue(await db.rawQuery(
          "SELECT COUNT(*) FROM sync_outbox WHERE status IN ('pending','failed','in_progress')")) ?? 0;
      if (!mounted) return;
      setState(() {
        status = {
          'email': user?.email ?? 'မဝင်ရသေးပါ',
          'pharmacy_id': state['pharmacy_id'] ?? '',
          'device_uuid': deviceId,
          'reachable': reachable,
          'remote_error': remoteError,
          'products': 0,
          'batches': 0,
          'suppliers': 0,
          'outbox': 0,
          'pending': pending,
          'conflicts': 0,
        };
        loading = false;
      });
      final counts = {
        'products': await count('products'),
        'batches': await count('batches'),
        'suppliers': await count('suppliers'),
        'outbox': await count('sync_outbox'),
        'conflicts': await count('sync_conflicts'),
      };
      final preflight = await DatabaseHelper.instance.cloudSyncPreflight();
      final conflicts = await db.query('sync_conflicts',
          orderBy: 'created_at DESC, id DESC', limit: 50);
      if (mounted) setState(() {
        status.addAll(counts);
        status.addAll(preflight);
        conflictRows = conflicts;
      });
    } catch (e) {
      if (mounted) setState(() { error = e.toString(); loading = false; });
    }
  }


  Future<void> _pullNow() async {
    if (pulling) return;
    setState(() => pulling = true);
    try {
      final result = await AndroidCloudPullService.instance.pullCatalogue();
      if (!mounted) return;
      final message = result['status'] == 'busy'
          ? 'Pull လုပ်ငန်းစဉ် လုပ်ဆောင်နေပြီးဖြစ်သည်'
          : 'Cloud မှဖတ်ယူ: ${result['received']} ခု၊ Local ထည့်/ပြင်: ${result['updated']} ခု၊ '
              'Conflict: ${result['conflicts']} ခု';
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(message)),
      );
      await _load();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Cloud မှ Data ပြန်ယူမအောင်မြင်ပါ: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => pulling = false);
    }
  }

  Future<void> _pullExpensesNow() async {
    if (pullingExpenses) return;
    setState(() => pullingExpenses = true);
    try {
      final result = await AndroidCloudPullService.instance.pullExpenses();
      if (!mounted) return;
      setState(() => expensePullResult = result);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text('Expense Cloud မှ ${result['received']} ခုဖတ်ယူ၊ အသစ် ${result['inserted']} ခု၊ ပြင် ${result['updated']} ခု၊ Conflict ${result['conflicts']} ခု'),
      ));
      await _load();
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Expense ပြန်ယူမအောင်မြင်ပါ: $e')));
    } finally {
      if (mounted) setState(() => pullingExpenses = false);
    }
  }

  Future<void> _pullMovementsNow() async {
    if (pullingMovements) return;
    setState(() => pullingMovements = true);
    try {
      final result = await AndroidCloudPullService.instance.pullStockMovements();
      if (!mounted) return;
      setState(() => movementPullResult = result);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text('Stock Movement ${result['received']} ခုဖတ်ယူ၊ အသစ် ${result['inserted']} ခု၊ ပြင် ${result['updated']} ခု၊ Conflict ${result['conflicts']} ခု။ လက်ကျန် Qty မပြောင်းပါ။'),
      ));
      await _load();
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Stock Movement ပြန်ယူမအောင်မြင်ပါ: $e')));
    } finally {
      if (mounted) setState(() => pullingMovements = false);
    }
  }

  Future<void> _pullAdjustmentsNow() async {
    if (pullingAdjustments) return;
    setState(() => pullingAdjustments = true);
    try {
      final result = await AndroidCloudPullService.instance.pullStockAdjustments();
      if (!mounted) return;
      setState(() => adjustmentPullResult = result);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text('Stock Adjustment ${result['received']} ခုဖတ်ယူ၊ အသစ် ${result['inserted']} ခု၊ မပြောင်းလဲ ${result['unchanged']} ခု၊ Conflict ${result['conflicts']} ခု။ Stock Qty မပြောင်းပါ။'),
      ));
      await _load();
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Stock Adjustment ပြန်ယူမအောင်မြင်ပါ: $e')));
    } finally {
      if (mounted) setState(() => pullingAdjustments = false);
    }
  }

  Future<void> _previewBatches() async {
    if (batchPreviewing) return;
    setState(() => batchPreviewing = true);
    try {
      final result = await AndroidCloudPullService.instance.previewBatchPull();
      if (!mounted) return;
      setState(() => batchPreview = result);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Cloud Batch စစ်ဆေးမှု ပြီးပါပြီ။ Local Stock ကို မပြောင်းလဲထားပါ။')),
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Batch စစ်ဆေးမှု မအောင်မြင်ပါ: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => batchPreviewing = false);
    }
  }

  Future<void> _previewIdentityMatches() async {
    if (identityPreviewing) return;
    setState(() => identityPreviewing = true);
    try {
      final result = await AndroidCloudPullService.instance
          .previewCatalogueIdentityMatches();
      if (!mounted) return;
      setState(() => identityPreview = result);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Product/Supplier အမည်တိုက်စစ်မှု ပြီးပါပြီ။ Local Data မပြောင်းလဲထားပါ။')),
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('အမည်တိုက်စစ်မှု မအောင်မြင်ပါ: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => identityPreviewing = false);
    }
  }

  Future<void> _runAllDiagnostics() async {
    if (runningDiagnostics) return;
    setState(() => runningDiagnostics = true);
    try {
      final db = await DatabaseHelper.instance.database;
      Future<int> count(String sql) async =>
          Sqflite.firstIntValue(await db.rawQuery(sql)) ?? 0;
      final counts = <String, int>{
        'ဆေးစာရင်း': await count('SELECT COUNT(*) FROM products'),
        'Stock Batch': await count('SELECT COUNT(*) FROM batches'),
        'Supplier': await count('SELECT COUNT(*) FROM suppliers'),
        'အရောင်းဘောင်ချာ': await count('SELECT COUNT(*) FROM sales'),
        'အရောင်းလိုင်း': await count('SELECT COUNT(*) FROM sale_items'),
        'အဝယ်ဘောင်ချာ': await count('SELECT COUNT(*) FROM purchase_headers'),
        'အဝယ်လိုင်း': await count('SELECT COUNT(*) FROM purchase_items'),
        'အသုံးစရိတ်': await count('SELECT COUNT(*) FROM expenses'),
        'Stock Movement': await count('SELECT COUNT(*) FROM stock_movements'),
        'Sync Conflict': await count('SELECT COUNT(*) FROM sync_conflicts WHERE resolved_at IS NULL'),
        'Sync မပြီးသေး': await count("SELECT COUNT(*) FROM sync_outbox WHERE status IN ('pending','failed','in_progress')"),
        'UUID မရှိသော ဆေး': await count("SELECT COUNT(*) FROM products WHERE cloud_uuid IS NULL OR TRIM(cloud_uuid)=''"),
        'UUID ထပ်နေသော ဆေး': await count("SELECT COUNT(*) FROM (SELECT cloud_uuid FROM products WHERE cloud_uuid IS NOT NULL AND TRIM(cloud_uuid)<>'' GROUP BY cloud_uuid HAVING COUNT(*)>1)"),
        'UUID ထပ်နေသော Batch': await count("SELECT COUNT(*) FROM (SELECT cloud_uuid FROM batches WHERE cloud_uuid IS NOT NULL AND TRIM(cloud_uuid)<>'' GROUP BY cloud_uuid HAVING COUNT(*)>1)"),
        'UUID ထပ်နေသော Supplier': await count("SELECT COUNT(*) FROM (SELECT cloud_uuid FROM suppliers WHERE cloud_uuid IS NOT NULL AND TRIM(cloud_uuid)<>'' GROUP BY cloud_uuid HAVING COUNT(*)>1)"),
        'အနုတ် Stock Batch': await count('SELECT COUNT(*) FROM batches WHERE qty < 0'),
        'မချိတ်ဆက်မိသော အရောင်းလိုင်း': await count('SELECT COUNT(*) FROM sale_items i LEFT JOIN sales h ON h.id=i.sale_id LEFT JOIN products p ON p.id=i.product_id WHERE h.id IS NULL OR p.id IS NULL'),
        'မချိတ်ဆက်မိသော အဝယ်လိုင်း': await count('SELECT COUNT(*) FROM purchase_items i LEFT JOIN purchase_headers h ON h.id=i.purchase_id LEFT JOIN products p ON p.id=i.product_id WHERE h.id IS NULL OR p.id IS NULL'),
      };
      final outboxByStatus = await db.rawQuery(
        'SELECT status, COUNT(*) AS total FROM sync_outbox GROUP BY status ORDER BY status');
      final outboxByEntity = await db.rawQuery(
        'SELECT entity_type, status, COUNT(*) AS total FROM sync_outbox GROUP BY entity_type, status ORDER BY entity_type, status');
      final outboxByOperation = await db.rawQuery(
        'SELECT operation, COUNT(*) AS total FROM sync_outbox GROUP BY operation ORDER BY operation');
      final outboxAttempts = await db.rawQuery(
        "SELECT CASE WHEN attempts >= 5 THEN '5 နှင့်အထက်' ELSE CAST(attempts AS TEXT) END AS attempt_group, COUNT(*) AS total FROM sync_outbox WHERE status IN ('pending','failed','in_progress') GROUP BY attempt_group ORDER BY attempt_group");
      final outboxErrors = await db.rawQuery(
        "SELECT COUNT(*) AS total FROM sync_outbox WHERE status IN ('pending','failed','in_progress') AND last_error IS NOT NULL AND TRIM(last_error) <> ''");
      final stuckAtLimit = await count(
        "SELECT COUNT(*) FROM sync_outbox WHERE status IN ('pending','failed','in_progress') AND attempts >= 5");
      final fk = await db.rawQuery('PRAGMA foreign_key_check');
      final cloudOk = status['reachable'] == true;
      final issueCount = counts.entries
          .where((e) => e.key.contains('မရှိသော') || e.key.contains('ထပ်နေသော') ||
              e.key.contains('အနုတ်') || e.key.contains('မချိတ်ဆက်မိသော'))
          .fold<int>(0, (sum, e) => sum + e.value) + fk.length;
      final lines = <String>[
        'Hein ဆေးဆိုင် — စမ်းသပ်မှု အနှစ်ချုပ်',
        'စစ်ဆေးချိန်: ${DateTime.now().toIso8601String()}',
        'အခြေအနေ: ${issueCount == 0 ? 'Local စစ်ဆေးမှု အောင်မြင်' : 'ပြဿနာ/သတိပြုရန် တွေ့ရှိ'}',
        'Cloud ဆက်သွယ်မှု: ${cloudOk ? 'အောင်မြင်' : 'မအောင်မြင်/မချိတ်ဆက်ရသေး'}',
        'SQLite Foreign Key ပြဿနာ: ${fk.length}',
        '',
        '--- မှတ်တမ်းအရေအတွက် ---',
        ...counts.entries.map((e) => '${e.key}: ${e.value}'),
        '',
        '--- Sync Queue အသေးစိတ် ---',
        'Error မှတ်တမ်းပါသော Queue: $outboxErrors',
        'ကြိုးစားမှု ၅ ကြိမ်နှင့်အထက်ရှိ Queue: $stuckAtLimit',
        'Status အလိုက်:',
        ...outboxByStatus.map((e) => '  ${e['status']}: ${e['total']}'),
        'Data အမျိုးအစား / Status အလိုက်:',
        ...outboxByEntity.map((e) => '  ${e['entity_type']} / ${e['status']}: ${e['total']}'),
        'Operation အလိုက်:',
        ...outboxByOperation.map((e) => '  ${e['operation']}: ${e['total']}'),
        'Attempts အလိုက် (မပြီးသေးသော Queue):',
        ...outboxAttempts.map((e) => '  ${e['attempt_group']} ကြိမ်: ${e['total']}'),

        '',
        'မှတ်ချက်: ဤစစ်ဆေးမှုသည် Local Database ကိုသာ ဖတ်ရှုသည်။ Data မပြင်၊ မဖျက်၊ Cloud သို့ Upload မလုပ်ပါ။ Cloud ဆက်သွယ်မှုအောင်မြင်ခြင်းသည် Sync ပြီးကြောင်း အာမမခံပါ။',
      ];
      final report = lines.join('\n');
      if (!mounted) return;
      setState(() => diagnosticsReport = report);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('စစ်ဆေးမှုအားလုံး ပြီးပါပြီ။ ရလဒ်ကို ကူးယူနိုင်ပါပြီ။')),
      );
    } catch (e) {
      if (mounted) setState(() => diagnosticsReport =
          'စစ်ဆေးမှု မပြီးဆုံးပါ။\\nအမှား: $e');
    } finally {
      if (mounted) setState(() => runningDiagnostics = false);
    }
  }

  Future<void> _syncNow() async {
    if (syncing) return;
    setState(() => syncing = true);
    try {
      final result = await AndroidOutboxSyncService.instance.syncPending();
      if (!mounted) return;
      final message = result['status'] == 'busy'
          ? 'Sync လုပ်ငန်းစဉ် လုပ်ဆောင်နေပြီးဖြစ်သည်'
          : 'ပို့ပြီး: ${result['sent']} ခု၊ မအောင်မြင်: ${result['failed']} ခု၊ '
            'ယာယီစောင့်ဆိုင်း: ${result['deferred']} ခု';
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(message)),
      );
      await _load();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Sync မအောင်မြင်ပါ: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => syncing = false);
    }
  }

  Widget _line(String title, String value, {bool good = false}) => ListTile(
    dense: true, title: Text(title),
    trailing: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 190),
      child: Text(value, textAlign: TextAlign.end,
        style: TextStyle(fontWeight: FontWeight.w600,
          color: good ? Colors.green.shade700 : null))),
  );

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Cloud Sync အခြေအနေ'),
      actions: [IconButton(onPressed: loading ? null : _load,
        tooltip: 'ပြန်စစ်ရန်', icon: const Icon(Icons.refresh))]),
    body: loading ? const Center(child: CircularProgressIndicator())
      : error != null ? Center(child: Padding(padding: const EdgeInsets.all(20), child: Text(error!)))
      : ListView(padding: const EdgeInsets.all(16), children: [
        Card(child: Padding(padding: const EdgeInsets.all(16), child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text('တစ်ချက်နှိပ် စမ်းသပ်မှုအပြည့်အစုံ', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
            const SizedBox(height: 6),
            const Text('Local Data အရေအတွက်၊ UUID ထပ်/မရှိ၊ Stock အနုတ်၊ အရောင်း/အဝယ် ချိတ်ဆက်မှု၊ Foreign Key နှင့် Sync Queue ကို တစ်ခါတည်း ဖတ်ရှုစစ်ဆေးပါမည်။ Data မပြောင်းလဲပါ။'),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: runningDiagnostics ? null : _runAllDiagnostics,
              icon: runningDiagnostics
                  ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.fact_check),
              label: Text(runningDiagnostics ? 'စစ်ဆေးနေသည်...' : 'စမ်းသပ်မှုအားလုံး စစ်ဆေးရန်'),
            ),
            if (diagnosticsReport.isNotEmpty) ...[
              const Divider(),
              SelectableText(diagnosticsReport),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                onPressed: () => Clipboard.setData(ClipboardData(text: diagnosticsReport)),
                icon: const Icon(Icons.copy),
                label: const Text('ရလဒ်အားလုံး ကူးယူရန်'),
              ),
            ],
          ],
        ))),

        Card(child: Column(children: [
          _line('Cloud အကောင့်', '${status['email']}'),
          _line('ဆေးဆိုင်ချိတ်ဆက်မှု', (status['pharmacy_id'] ?? '') == '' ? 'မချိတ်ဆက်ရသေး' : 'ချိတ်ဆက်ထားသည်',
            good: (status['pharmacy_id'] ?? '') != ''),
          _line('Cloud ဆက်သွယ်မှု', status['reachable'] == true ? 'အောင်မြင်' : 'မစစ်ဆေးနိုင်သေး',
            good: status['reachable'] == true),
          _line('Device ID', (status['device_uuid'] ?? '').toString().isEmpty ? 'မှတ်ပုံတင်မှု မတွေ့သေးပါ' : '${status['device_uuid']}'),
        ])),
        const SizedBox(height: 12),
        const Text('ဒီဖုန်း၏ Local Data (Backup Restore အပါအဝင်)', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
        Card(child: Column(children: [
          _line('ဆေးအမျိုးအစား', '${status['products'] ?? 0}'),
          _line('Stock Batch', '${status['batches'] ?? 0}'),
          _line('Supplier', '${status['suppliers'] ?? 0}'),
        ])),
        const SizedBox(height: 12),
        Card(child: Padding(padding: const EdgeInsets.all(16), child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text('Cloud မှ Data ပြန်ယူခြင်း', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            const Text(
              'ယခုအဆင့်တွင် Supplier နှင့် ဆေးအမျိုးအစားစာရင်းများကိုသာ Cloud မှ ဖတ်ယူပါမည်။ '
              'Local မှာ မတင်ရသေးသော ပြင်ဆင်ချက်များကို မအစားထိုးဘဲ Conflict အဖြစ် မှတ်တမ်းတင်ပါမည်။ '
              'Stock Batch၊ အရောင်း/အဝယ်နှင့် လက်ကျန်ပမာဏများကို မပြောင်းလဲပါ။',
            ),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: pulling || loading ? null : _pullNow,
              icon: pulling
                  ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.download),
              label: Text(pulling ? 'Cloud မှယူနေသည်...' : 'Cloud မှ Data ပြန်ယူရန်'),
            ),
          ],
        ))),
        const SizedBox(height: 12),
        Card(child: Padding(padding: const EdgeInsets.all(16), child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text('Cloud Expense ပြန်ယူခြင်း (Read-only)', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            const Text('Cloud မှ အသုံးစရိတ်မှတ်တမ်းများကို Local သို့ ပြန်ယူပါမည်။ Local မှ Sync မပြီးသေးသော Expense များကို မအစားထိုးဘဲ Conflict အဖြစ်ထားပါမည်။ Stock နှင့် အရောင်း/အဝယ်စာရင်းကို မပြောင်းလဲပါ။'),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: pullingExpenses || loading ? null : _pullExpensesNow,
              icon: pullingExpenses
                  ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.download_for_offline_outlined),
              label: Text(pullingExpenses ? 'Expense ပြန်ယူနေသည်...' : 'Cloud Expense ပြန်ယူရန်'),
            ),
            if (expensePullResult.isNotEmpty) ...[
              const Divider(),
              _line('ဖတ်ယူခဲ့သော Expense', '${expensePullResult['received'] ?? 0}'),
              _line('အသစ်ထည့်', '${expensePullResult['inserted'] ?? 0}'),
              _line('ပြင်ဆင်', '${expensePullResult['updated'] ?? 0}'),
              _line('Conflict', '${expensePullResult['conflicts'] ?? 0}'),
            ],
          ],
        ))),
        const SizedBox(height: 12),
        Card(child: Padding(padding: const EdgeInsets.all(16), child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text('Cloud Stock Movement မှတ်တမ်းပြန်ယူခြင်း (Read-only)', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            const Text('Cloud မှ Stock အဝင်/အထွက် မှတ်တမ်းများကိုသာ Local သို့ ပြန်ယူပါမည်။ Batch လက်ကျန် Qty ကို တိုက်ရိုက်မပြောင်းပါ။ Product/Batch ချိတ်ဆက်မှုမရှိသော မှတ်တမ်းများကို Conflict အဖြစ်ကျော်ထားပါမည်။'),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: pullingMovements || loading ? null : _pullMovementsNow,
              icon: pullingMovements
                  ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.history),
              label: Text(pullingMovements ? 'Movement ပြန်ယူနေသည်...' : 'Stock Movement ပြန်ယူရန်'),
            ),
            if (movementPullResult.isNotEmpty) ...[
              const Divider(),
              _line('ဖတ်ယူခဲ့သော Movement', '${movementPullResult['received'] ?? 0}'),
              _line('အသစ်ထည့်', '${movementPullResult['inserted'] ?? 0}'),
              _line('ပြင်ဆင်', '${movementPullResult['updated'] ?? 0}'),
              _line('Conflict', '${movementPullResult['conflicts'] ?? 0}'),
            ],
          ],
        ))),
        const SizedBox(height: 12),
        Card(child: Padding(padding: const EdgeInsets.all(16), child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text('Cloud Stock Adjustment မှတ်တမ်းပြန်ယူခြင်း (Read-only)', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            const Text('Cloud မှ Stock စာရင်းညှိနှိုင်းမှု မှတ်တမ်းကိုသာ Local သို့ ထည့်ပါမည်။ မူလ System Qty၊ Counted Qty နှင့် Difference ကို History အဖြစ်သာ သိမ်းမည်ဖြစ်ပြီး Batch လက်ကျန် Qty ကို လုံးဝမပြောင်းပါ။ ထပ်မံ Stock အဝင်/အထွက် မလုပ်ပါ။'),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: pullingAdjustments || loading ? null : _pullAdjustmentsNow,
              icon: pullingAdjustments
                  ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.fact_check_outlined),
              label: Text(pullingAdjustments ? 'Adjustment ပြန်ယူနေသည်...' : 'Stock Adjustment ပြန်ယူရန်'),
            ),
            if (adjustmentPullResult.isNotEmpty) ...[
              const Divider(),
              _line('ဖတ်ယူခဲ့သော Adjustment', '${adjustmentPullResult['received'] ?? 0}'),
              _line('အသစ်ထည့်', '${adjustmentPullResult['inserted'] ?? 0}'),
              _line('မပြောင်းလဲ/ရှိပြီးသား', '${adjustmentPullResult['unchanged'] ?? 0}'),
              _line('Conflict', '${adjustmentPullResult['conflicts'] ?? 0}'),
            ],
          ],
        ))),
        const SizedBox(height: 12),
        Card(child: Padding(padding: const EdgeInsets.all(16), child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text('Product / Supplier အမည်တိုက်စစ်မှု (Read-only)', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            const Text('Cloud UUID နဲ့ Local UUID မတူသော်လည်း Barcode သို့မဟုတ် အမည်တူညီမှုရှိမရှိကို စစ်ဆေးပါမည်။ အမည်တူရုံဖြင့် UUID မချိတ်ပါ၊ Local Data နှင့် Stock ကိုလည်း မပြောင်းလဲပါ။'),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: identityPreviewing || loading ? null : _previewIdentityMatches,
              icon: identityPreviewing
                  ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.manage_search),
              label: Text(identityPreviewing ? 'တိုက်စစ်နေသည်...' : 'အမည် / Barcode တိုက်စစ်ရန်'),
            ),
            if (identityPreview.isNotEmpty) ...[
              const Divider(),
              _line('Cloud ဆေးစာရင်း', '${identityPreview['cloud_products'] ?? 0}'),
              _line('ဆေးအမည်/Barcode တစ်ခုတည်း ကိုက်ညီ', '${identityPreview['product_name_matches'] ?? 0}'),
              _line('ဆေးအမည် မရှင်းလင်း/ထပ်နေ', '${identityPreview['product_ambiguous'] ?? 0}'),
              _line('Local ဆေး မတွေ့', '${identityPreview['product_unmatched'] ?? 0}'),
              _line('UUID ချိတ်ပြီးသား ဆေး', '${identityPreview['product_already_linked'] ?? 0}'),
              _line('Local Synced ဆေး (ပြန်လည်စစ်ရန်)', '${identityPreview['product_local_synced'] ?? 0}'),
              _line('Local Pending/အခြားအခြေအနေ ဆေး', '${identityPreview['product_local_pending'] ?? 0}'),
              const Divider(),
              _line('Cloud Supplier စုစုပေါင်း', '${identityPreview['cloud_suppliers'] ?? 0}'),
              _line('Supplier အမည် တစ်ခုတည်း ကိုက်ညီ', '${identityPreview['supplier_name_matches'] ?? 0}'),
              _line('Supplier အမည် မရှင်းလင်း/ထပ်နေ', '${identityPreview['supplier_ambiguous'] ?? 0}'),
              _line('Local Supplier မတွေ့', '${identityPreview['supplier_unmatched'] ?? 0}'),
              _line('UUID ချိတ်ပြီးသား Supplier', '${identityPreview['supplier_already_linked'] ?? 0}'),
              _line('Local Synced Supplier (ပြန်လည်စစ်ရန်)', '${identityPreview['supplier_local_synced'] ?? 0}'),
              _line('Local Pending/အခြားအခြေအနေ Supplier', '${identityPreview['supplier_local_pending'] ?? 0}'),
              if ((identityPreview['product_candidates'] as List?)?.isNotEmpty == true) ...[
                const Divider(),
                const Text('ဆေးအမည်/Barcode ကိုက်ညီသော နမူနာ (အများဆုံး 100 ခု)', style: TextStyle(fontWeight: FontWeight.bold)),
                ...((identityPreview['product_candidates'] as List).cast<Map<String, dynamic>>().map((item) => ExpansionTile(
                  tilePadding: EdgeInsets.zero,
                  title: Text('${item['cloud_name']}'),
                  subtitle: Text('${item['match_method']} ကိုက်ညီ • Local #${item['local_id']} • ${item['local_sync_status']}'),
                  children: [
                    ListTile(dense: true, title: const Text('Cloud UUID'), subtitle: SelectableText('${item['cloud_id']}')),
                    ListTile(dense: true, title: const Text('Local ID / အမည်'), subtitle: Text('#${item['local_id']} • ${item['local_name']}')),
                  ],
                ))),
              ],
              if ((identityPreview['supplier_candidates'] as List?)?.isNotEmpty == true) ...[
                const Divider(),
                const Text('Supplier အမည်ကိုက်ညီသော နမူနာ (အများဆုံး 100 ခု)', style: TextStyle(fontWeight: FontWeight.bold)),
                ...((identityPreview['supplier_candidates'] as List).cast<Map<String, dynamic>>().map((item) => ExpansionTile(
                  tilePadding: EdgeInsets.zero,
                  title: Text('${item['cloud_name']}'),
                  subtitle: Text('Local #${item['local_id']} • ${item['local_name']} • ${item['local_sync_status']}'),
                  children: [
                    ListTile(dense: true, title: const Text('Cloud UUID'), subtitle: SelectableText('${item['cloud_id']}')),
                  ],
                ))),
              ],
            ],
          ],
        ))),
        const SizedBox(height: 12),
        Card(child: Padding(padding: const EdgeInsets.all(16), child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text('Cloud Stock Batch စစ်ဆေးမှု', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            const Text(
              'Cloud ထဲရှိ Batch များကို Local ဆေးစာရင်းနှင့် Supplier UUID များဖြင့်သာ တိုက်စစ်ပါမည်။ '
              'ယခုအဆင့်တွင် Batch အသစ်ထည့်ခြင်း၊ လက်ကျန်ပမာဏပြင်ခြင်း သို့မဟုတ် Stock Movement ပြုလုပ်ခြင်း မရှိပါ။',
            ),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: batchPreviewing || loading ? null : _previewBatches,
              icon: batchPreviewing
                  ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.fact_check_outlined),
              label: Text(batchPreviewing ? 'စစ်ဆေးနေသည်...' : 'Cloud Batch ကို စစ်ဆေးရန်'),
            ),
            if (batchPreview.isNotEmpty) ...[
              const Divider(),
              _line('Cloud Batch စုစုပေါင်း', '${batchPreview['cloud_batches'] ?? 0}'),
              _line('Product UUID ကိုက်ညီ', '${batchPreview['mapped_products'] ?? 0}', good: true),
              _line('Product မတွေ့', '${batchPreview['missing_products'] ?? 0}'),
              _line('Supplier မတွေ့', '${batchPreview['missing_suppliers'] ?? 0}'),
              _line('Cloud Batch Product FK မှန်ကန်', '${batchPreview['cloud_product_fk_valid'] ?? 0}'),
              _line('Cloud Batch Product FK မတွေ့', '${batchPreview['cloud_product_fk_orphan'] ?? 0}'),
              _line('Local Supplier UUID ကိုက်ညီ', '${batchPreview['mapped_suppliers'] ?? 0}'),
              _line('Cloud Batch Supplier FK မှန်ကန်', '${batchPreview['cloud_supplier_fk_valid'] ?? 0}'),
              _line('Cloud Batch Supplier FK မတွေ့', '${batchPreview['cloud_supplier_fk_orphan'] ?? 0}'),
              _line('Local တွင် ရှိပြီးသား', '${batchPreview['already_present'] ?? 0}'),
              _line('Product ချိတ်ဆက်မှုအရ စစ်ဆေးနိုင်', '${batchPreview['eligible_preview'] ?? 0}'),
              _line('Local Batch စုစုပေါင်း', '${batchPreview['local_batch_count'] ?? 0}'),
              _line('Local Stock Qty စုစုပေါင်း', (batchPreview['local_batch_qty'] as num? ?? 0).toStringAsFixed(3)),
              _line('Cloud UUID မချိတ်ရသေးသော Local Batch', '${batchPreview['local_unlinked_batches'] ?? 0}'),
              _line('Sync Status မရှိသော Local Batch', '${batchPreview['local_null_sync_status_batches'] ?? 0}'),
              _line('Pending/Failed အခြေအနေရှိသော Local Batch', '${batchPreview['local_explicit_unsynced_batches'] ?? 0}'),
              _line('Cloud Batch UUID တူညီသော Local Batch', '${batchPreview['cloud_batch_uuid_matched'] ?? 0}'),
              _line('Source Key ဖြင့် တစ်ခုတည်း ကိုက်ညီ', '${batchPreview['batch_comparable_by_source_key'] ?? 0}'),
              _line('Source Key ထပ်နေ၍ မဆုံးဖြတ်နိုင်', '${batchPreview['batch_ambiguous_source_key'] ?? 0}'),
              const Divider(),
              const Text('Local / Cloud Batch ကွာခြားချက်', style: TextStyle(fontWeight: FontWeight.bold)),
              _line('Qty မတူသော Batch', '${batchPreview['batch_qty_mismatch'] ?? 0}'),
              _line('ဝယ်ရင်းဈေး မတူသော Batch', '${batchPreview['batch_buying_cost_mismatch'] ?? 0}'),
              _line('ရောင်းဈေး မတူသော Batch', '${batchPreview['batch_selling_price_mismatch'] ?? 0}'),
              _line('Expiry Date မတူသော Batch', '${batchPreview['batch_expiry_mismatch'] ?? 0}'),
              _line('Product ချိတ်ဆက်မှု မတူသော Batch', '${batchPreview['batch_product_mismatch'] ?? 0}'),
              _line('Supplier မတူသော Batch', '${batchPreview['batch_supplier_mismatch'] ?? 0}'),
              if ((batchPreview['batch_mismatch_samples'] as List?)?.isNotEmpty == true) ...[
                const Divider(),
                const Text('ကွာခြားချက် နမူနာ (အများဆုံး 50 ခု)', style: TextStyle(fontWeight: FontWeight.bold)),
                ...((batchPreview['batch_mismatch_samples'] as List)
                    .cast<Map<String, String>>()
                    .map((item) => ListTile(
                      dense: true,
                      title: Text('Cloud Batch: ${item['cloud_batch_id']}'),
                      subtitle: Text('Local #${item['local_batch_id']} • ${item['fields']}'),
                    ))),
              ],
              _line('Source Key တူညီသော Batch', '${batchPreview['source_key_matched'] ?? 0}'),
              _line('လုံခြုံစွာ Import ပြင်ဆင်နိုင်သော Batch', '${batchPreview['safe_import_preview'] ?? 0}'),
              _line('မထည့်သင့်သေးသော Batch', '${batchPreview['skipped_deleted_or_unlinked'] ?? 0}'),
              _line('Source Key တိုက်မိနိုင်သော Batch', '${batchPreview['source_key_collisions'] ?? 0}'),
              _line('Cloud မှ ဖျက်ထားသော Batch', '${batchPreview['cloud_deleted_batches'] ?? 0}'),
              _line('Qty သုညဖြစ်သော Batch', '${batchPreview['cloud_zero_qty_batches'] ?? 0}'),
              const Divider(),
              const Text('Stock Import မလုပ်မီ စုစုပေါင်းတန်ဖိုး စစ်ဆေးချက်', style: TextStyle(fontWeight: FontWeight.bold)),
              _line('အသုံးပြုနိုင်သော Active Batch', '${batchPreview['active_batches'] ?? 0}'),
              _line('စုစုပေါင်း Stock Qty', (batchPreview['total_qty'] as num? ?? 0).toStringAsFixed(3)),
              _line('စုစုပေါင်း ဝယ်ရင်းတန်ဖိုး', (batchPreview['total_buying_value'] as num? ?? 0).toStringAsFixed(2)),
              _line('စုစုပေါင်း ရောင်းဈေးတန်ဖိုး', (batchPreview['total_selling_value'] as num? ?? 0).toStringAsFixed(2)),
              _line('Expiry Date မရှိသော Batch', '${batchPreview['missing_expiry_date'] ?? 0}'),
              _line('ဝယ်ရင်းဈေး မရှိသော Batch', '${batchPreview['missing_buying_cost'] ?? 0}'),
              _line('ရောင်းဈေး မရှိသော Batch', '${batchPreview['missing_selling_price'] ?? 0}'),
              if ((batchPreview['missing_product_samples'] as List?)?.isNotEmpty == true) ...[
                const Divider(),
                const Text('Product FK မချိတ်ဆက်သော နမူနာ (အများဆုံး 10 ခု)', style: TextStyle(fontWeight: FontWeight.bold)),
                ...((batchPreview['missing_product_samples'] as List).cast<Map<String, dynamic>>().map((item) => ListTile(
                  dense: true,
                  title: Text('Batch ${item['batch_id']}'),
                  subtitle: SelectableText('Product UUID: ${item['product_id']} • Cloud Product ရှိ/မရှိ: ${item['cloud_parent_exists']}'),
                ))),
              ],
              if ((batchPreview['missing_supplier_samples'] as List?)?.isNotEmpty == true) ...[
                const Divider(),
                const Text('Supplier FK မချိတ်ဆက်သော နမူနာ (အများဆုံး 10 ခု)', style: TextStyle(fontWeight: FontWeight.bold)),
                ...((batchPreview['missing_supplier_samples'] as List).cast<Map<String, dynamic>>().map((item) => ListTile(
                  dense: true,
                  title: Text('Batch ${item['batch_id']} • ${item['supplier_name']}'),
                  subtitle: SelectableText('Supplier UUID: ${item['supplier_id']} • Cloud Supplier ရှိ/မရှိ: ${item['cloud_parent_exists']}'),
                ))),
              ],
              const SizedBox(height: 8),
              if ((batchPreview['missing_products'] ?? 0) > 0 ||
                  (batchPreview['missing_suppliers'] ?? 0) > 0 ||
                  (batchPreview['local_unsynced_batches'] ?? 0) > 0)
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Colors.orange.withValues(alpha: 0.10),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: Colors.orange.shade300),
                  ),
                  child: const Text(
                    'Batch Import ကို ယခုမလုပ်သင့်သေးပါ။ Product/Supplier UUID များကို Cloud Catalogue Pull ဖြင့် အရင်ချိတ်ဆက်စစ်ဆေးပြီး Local မှ Sync မလုပ်ရသေးသော Batch များကိုလည်း မပျောက်စေရန် စစ်ဆေးရပါမည်။ ဤအဆင့်တွင် Stock ကို မပြောင်းလဲပါ။',
                    style: TextStyle(fontWeight: FontWeight.w600),
                  ),
                )
              else
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Colors.green.withValues(alpha: 0.10),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: const Text(
                    'အခြေခံ UUID ချိတ်ဆက်မှုများ ကိုက်ညီနေပါသည်။ Batch Import မလုပ်မီ နောက်ဆုံး Data/Stock စစ်ဆေးမှု လိုအပ်နေသေးသည်။',
                    style: TextStyle(fontWeight: FontWeight.w600),
                  ),
                ),
            ],
          ],
        ))),
        const SizedBox(height: 12),
        const Text('Sync Queue', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
        Card(child: Column(children: [
          _line('Queue စုစုပေါင်း', '${status['outbox'] ?? 0}'),
          _line('ပို့ရန်ကျန်', '${status['pending'] ?? 0}'),
          _line('Conflict', '${status['conflicts'] ?? 0}'),
        ])),
        const SizedBox(height: 12),
        const SizedBox(height: 12),
        Card(child: Padding(padding: const EdgeInsets.all(16), child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text('Android Outbox Sync', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            const Text(
              'ယခုအဆင့်တွင် Supplier နှင့် ဆေးအမျိုးအစားစာရင်းများကိုသာ ပို့ပါမည်။ '
              'Sale၊ Purchase၊ Batch လက်ကျန်နှင့် Stock Movement များကို '
              'Atomic RPC ချိတ်ဆက်မှု မပြီးမချင်း မပို့ဘဲ Queue ထဲတွင် ထားပါမည်။',
            ),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: syncing || loading ? null : _syncNow,
              icon: syncing
                  ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.sync),
              label: Text(syncing ? 'Sync လုပ်နေသည်...' : 'လုံခြုံသော Data များ Sync လုပ်ရန်'),
            ),
          ],
        ))),
        Card(child: Padding(padding: const EdgeInsets.all(16), child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text('Catalogue Cloud Upload', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            const Text('Supplier၊ ဆေးအမျိုးအစားနှင့် Stock Batch များကိုသာ Upload လုပ်မည်။ အရောင်း/အဝယ်မှတ်တမ်းများ မပါဝင်ပါ။'),
            const SizedBox(height: 12),
            const SizedBox(height: 8),
            const Text(
              'လက်ရှိတွင် Full Sync လုပ်ငန်းစဉ် မပြီးသေးသောကြောင့် Cloud Upload ကို ယာယီပိတ်ထားပါသည်။ '
              'Local Data ကို မထိခိုက်စေရန်နှင့် Stock အချက်အလက် မမှားစေရန် စမ်းသပ်မှုများပြီးမှ ဖွင့်ပါမည်။',
              style: TextStyle(color: Colors.deepOrange, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: null,
              icon: const Icon(Icons.lock_outline),
              label: const Text('Full Sync အတည်ပြုပြီးမှ ဖွင့်မည်'),
            ),
          ],
        ))),
        if (error != null) Padding(padding: const EdgeInsets.all(8), child: Text(error!, style: const TextStyle(color: Colors.red))),
        const SizedBox(height: 12),
        const Text('Sync Conflict မှတ်တမ်းများ', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
        Card(child: Padding(padding: const EdgeInsets.all(12), child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('နောက်ဆုံး Conflict ${conflictRows.length} ခုကို ပြသထားသည်။ Conflict ကို အလိုအလျောက် မဖြေရှင်းပါ။'),
            if (conflictRows.isEmpty)
              const Padding(padding: EdgeInsets.symmetric(vertical: 12), child: Text('Conflict မှတ်တမ်း မရှိသေးပါ။'))
            else
              ...conflictRows.map((row) => ExpansionTile(
                tilePadding: EdgeInsets.zero,
                title: Text('${row['entity_type'] ?? 'Data'} • ${row['entity_uuid'] ?? ''}',
                  maxLines: 2, overflow: TextOverflow.ellipsis),
                subtitle: Text('${row['reason'] ?? ''}'),
                children: [
                  Align(alignment: Alignment.centerLeft, child: SelectableText(
                    'ရက်စွဲ: ${row['created_at'] ?? ''}\n\nLocal Data:\n${row['local_payload'] ?? ''}\n\nCloud Data:\n${row['server_payload'] ?? ''}',
                  )),
                ],
              )),
          ],
        ))),
        const SizedBox(height: 12),
        const Text('Cloud မတင်မီ Data စစ်ဆေးမှု', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
        Card(child: Column(children: [
          _line('UUID မရှိသော ဆေး', '${status['missing_uuid_products'] ?? 'စစ်ဆေးနေဆဲ'}'),
          _line('UUID မရှိသော Batch', '${status['missing_uuid_batches'] ?? 'စစ်ဆေးနေဆဲ'}'),
          _line('UUID မရှိသော Supplier', '${status['missing_uuid_suppliers'] ?? 'စစ်ဆေးနေဆဲ'}'),
          _line('မချိတ်ဆက်မိသော Batch', '${status['orphan_batches'] ?? 'စစ်ဆေးနေဆဲ'}'),
          _line('မချိတ်ဆက်မိသော အဝယ်စာရင်း', '${status['orphan_purchase_items'] ?? 'စစ်ဆေးနေဆဲ'}'),
          _line('မချိတ်ဆက်မိသော အရောင်းစာရင်း', '${status['orphan_sale_items'] ?? 'စစ်ဆေးနေဆဲ'}'),
        ])),
        const SizedBox(height: 12),
        const Card(child: Padding(padding: EdgeInsets.all(16), child: Text(
          'ဒီစစ်ဆေးမှုသည် Local Database ကိုသာ ဖတ်ရှုပါသည်။ Data ပြင်ခြင်း၊ ဖျက်ခြင်း သို့မဟုတ် Cloud သို့ Upload လုပ်ခြင်း မရှိပါ။'))),
        const SizedBox(height: 12),
        const Card(child: Padding(padding: EdgeInsets.all(16), child: Text(
          'သတိပြုရန် — အပေါ်ရှိ Local Data အရေအတွက်သည် ဒီဖုန်း၏ SQLite ထဲရှိ Data ဖြစ်ပြီး Backup Restore လုပ်ထားသော Data လည်း ပါဝင်နိုင်သည်။ '
          'Cloud အကောင့်နှင့် ဆက်သွယ်မှု အောင်မြင်ခြင်းသည် Data Sync ပြီးကြောင်း မဆိုလိုပါ။ ဆေးစာရင်း/အရောင်းအဝယ် Data ကို Cloud သို့ မပို့ရသေးပါ။'))),
        if (status['remote_error'] != null) SelectableText('Cloud စစ်ဆေးမှု: ${status['remote_error']}'),
      ]),
  );
}

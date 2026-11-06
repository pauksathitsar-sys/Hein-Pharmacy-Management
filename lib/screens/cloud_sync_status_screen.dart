import 'package:flutter/material.dart';
import 'package:sqflite/sqflite.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../database/database_helper.dart';
import '../services/catalogue_sync_service.dart';

class CloudSyncStatusScreen extends StatefulWidget {
  const CloudSyncStatusScreen({super.key});
  @override
  State<CloudSyncStatusScreen> createState() => _CloudSyncStatusScreenState();
}

class _CloudSyncStatusScreenState extends State<CloudSyncStatusScreen> {
  bool loading = true;
  bool uploadingCatalogue = false;
  String? error;
  Map<String, Object?> status = {};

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
      if (mounted) setState(() { status.addAll(counts); status.addAll(preflight); });
    } catch (e) {
      if (mounted) setState(() { error = e.toString(); loading = false; });
    }
  }


  Future<bool> _correctInvalidExpiryDates() async {
    final invalid = await CatalogueSyncService.instance.invalidExpiryBatches();
    if (!mounted || invalid.isEmpty) return true;
    final selected = <int, DateTime>{};
    final corrections = await showDialog<Map<int, DateTime>>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: const Text('သက်တမ်းကုန်ရက် မှားနေသောစာရင်း'),
          content: SizedBox(
            width: double.maxFinite,
            height: 360,
            child: Column(
              children: [
                Text('ရက်စွဲမမှန်သော Batch ${invalid.length} ခု တွေ့ပါသည်။ မှန်ကန်သောရက်စွဲကို ရွေးပြီး ပြင်ပါ။'),
                const SizedBox(height: 8),
                Expanded(
                  child: ListView.builder(
                    itemCount: invalid.length,
                    itemBuilder: (context, index) {
                      final row = invalid[index];
                      final id = (row['id'] as num).toInt();
                      final chosen = selected[id];
                      final chosenText = chosen == null ? 'မရွေးရသေးပါ' :
                        '${chosen.year}-${chosen.month.toString().padLeft(2, '0')}-${chosen.day.toString().padLeft(2, '0')}';
                      return Card(
                        child: ListTile(
                          title: Text('${row['product_name'] ?? 'ဆေးအမည်မရှိ'}'),
                          subtitle: Text('Batch #$id · မူရင်း: ${row['expiry_date']}\nပြင်ရန်: $chosenText'),
                          isThreeLine: true,
                          trailing: IconButton(
                            icon: const Icon(Icons.calendar_month),
                            onPressed: () async {
                              final picked = await showDatePicker(
                                context: context,
                                initialDate: chosen ?? DateTime.now(),
                                firstDate: DateTime(2000),
                                lastDate: DateTime(2100),
                                helpText: 'မှန်ကန်သော သက်တမ်းကုန်ရက် ရွေးပါ',
                              );
                              if (picked != null) setDialogState(() => selected[id] = picked);
                            },
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('နောက်မှပြင်မည်')),
            FilledButton(
              onPressed: selected.length == invalid.length
                  ? () => Navigator.pop(dialogContext, Map<int, DateTime>.from(selected))
                  : null,
              child: const Text('ပြင်ဆင်ပြီး ဆက်လုပ်မည်'),
            ),
          ],
        ),
      ),
    );
    if (corrections == null) return false;
    await CatalogueSyncService.instance.updateBatchExpiryDates(corrections);
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('${corrections.length} ခု၏ ရက်စွဲကို ပြင်ပြီးပါပြီ')),
      );
    }
    return true;
  }

  Future<void> _startCatalogueUpload() async {
    final datesCorrected = await _correctInvalidExpiryDates();
    if (!datesCorrected || !mounted) return;
    final preview = await CatalogueSyncService.instance.preview();
    if (!mounted) return;
    final approved = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Catalogue Data ကို Cloud သို့ တင်မည်'),
        content: Text(
          'အောက်ပါ Data များကို ချိတ်ဆက်ထားသော Cloud ဆေးဆိုင်သို့ Upload လုပ်ပါမည်။\\n\\n'
          'Supplier: ${preview['suppliers']}\\n'
          'ဆေးအမျိုးအစား: ${preview['products']}\\n'
          'Stock Batch: ${preview['batches']}\\n\\n'
          'အရောင်း၊ အဝယ်၊ အသုံးစရိတ်နှင့် Stock Movement မှတ်တမ်းများကို ယခုအဆင့်တွင် မတင်ပါ။ '
          'ဆက်လုပ်ရန် အတည်ပြုပါ။'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('မလုပ်သေးပါ')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Upload အတည်ပြုမည်')),
        ],
      ),
    );
    if (approved != true || !mounted) return;
    setState(() { uploadingCatalogue = true; error = null; });
    try {
      final result = await CatalogueSyncService.instance.uploadCatalogue();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Catalogue Sync: ${result['status'] ?? 'ပြီးပါပြီ'}')),
      );
      await _load();
    } catch (e) {
      if (mounted) setState(() { error = 'Catalogue Upload မအောင်မြင်ပါ: $e'; });
    } finally {
      if (mounted) setState(() { uploadingCatalogue = false; });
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
        const Text('Sync Queue', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
        Card(child: Column(children: [
          _line('Queue စုစုပေါင်း', '${status['outbox'] ?? 0}'),
          _line('ပို့ရန်ကျန်', '${status['pending'] ?? 0}'),
          _line('Conflict', '${status['conflicts'] ?? 0}'),
        ])),
        const SizedBox(height: 12),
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

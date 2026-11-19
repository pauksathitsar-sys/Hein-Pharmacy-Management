import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:sqflite/sqflite.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';
import '../database/database_helper.dart';
import '../services/cloud_sync_coordinator.dart';
import '../services/android_cloud_pull_service.dart';
import '../services/android_catalogue_seed_service.dart';
import '../services/cloud_data_compatibility_service.dart';
import 'cloud_mismatch_repair_screen.dart';

class CloudSyncStatusScreen extends StatefulWidget {
  const CloudSyncStatusScreen({super.key});
  @override
  State<CloudSyncStatusScreen> createState() => _CloudSyncStatusScreenState();
}

class _CloudSyncStatusScreenState extends State<CloudSyncStatusScreen> {
  bool loading = true;
  bool syncing = false;
  bool fullSyncing = false;
  bool pulling = false;
  bool batchPreviewing = false;
  bool identityPreviewing = false;
  bool catalogueUploading = false;
  bool compatibilityLoading = false;
  Map<String, dynamic> compatibilityReport = {};
  String? compatibilityError;
  Map<String, dynamic> batchPreview = {};
  Map<String, dynamic> identityPreview = {};
  String? error;
  Map<String, Object?> status = {};
  List<Map<String, Object?>> conflictRows = [];
  bool runningDiagnostics = false;
  String diagnosticsReport = '';

  @override
  void initState() { super.initState(); _load(); }

  Future<void> _loginToCloud() async {
    final emailController = TextEditingController();
    final passwordController = TextEditingController();
    final pharmacyController = TextEditingController(text: 'Hein ဆေးဆိုင်');
    var createAccount = false;
    try {
      final credentials = await showDialog<List<String>>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) => StatefulBuilder(
          builder: (context, setDialogState) => AlertDialog(
            title: Text(createAccount ? 'Cloud အကောင့်အသစ်ဖွင့်ရန်' : 'Cloud အကောင့် Login'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text('Production Cloud အကောင့်ကို အသုံးပြုပါမည်။ ဤလုပ်ဆောင်မှုများကြောင့် ဖုန်းထဲရှိ Local Data များ မဖျက်ပါ။'),
                  const SizedBox(height: 12),
                  SegmentedButton<bool>(
                    segments: const [
                      ButtonSegment(value: false, label: Text('Login')),
                      ButtonSegment(value: true, label: Text('အကောင့်အသစ်')),
                    ],
                    selected: {createAccount},
                    onSelectionChanged: (values) => setDialogState(() => createAccount = values.first),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: emailController,
                    keyboardType: TextInputType.emailAddress,
                    decoration: const InputDecoration(labelText: 'Email', border: OutlineInputBorder()),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: passwordController,
                    obscureText: true,
                    decoration: const InputDecoration(labelText: 'Password (အနည်းဆုံး ၆ လုံး)', border: OutlineInputBorder()),
                  ),
                  if (createAccount) ...[
                    const SizedBox(height: 12),
                    TextField(
                      controller: pharmacyController,
                      decoration: const InputDecoration(labelText: 'ဆေးဆိုင်အမည်', border: OutlineInputBorder()),
                    ),
                  ],
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: const Text('မလုပ်တော့ပါ'),
              ),
              FilledButton(
                onPressed: () {
                  final email = emailController.text.trim();
                  final password = passwordController.text;
                  if (email.isNotEmpty && password.length >= 6 &&
                      (!createAccount || pharmacyController.text.trim().length >= 2)) {
                    Navigator.pop(dialogContext, [
                      email, password, createAccount ? 'signup' : 'login',
                      pharmacyController.text.trim(),
                    ]);
                  }
                },
                child: Text(createAccount ? 'အကောင့်ဖွင့်မည်' : 'Login ဝင်မည်'),
              ),
            ],
          ),
        ),
      );
      if (credentials == null) return;
      setState(() => loading = true);
      final auth = Supabase.instance.client.auth;
      if (credentials[2] == 'signup') {
        final result = await auth.signUp(email: credentials[0], password: credentials[1]);
        if (result.session == null) {
          if (mounted) {
            setState(() => loading = false);
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('အကောင့်ဖွင့်ရန် အီးမေးလ်အတည်ပြုချက် လိုအပ်ပါသည်။ Email ကိုအတည်ပြုပြီး Cloud Login မှတစ်ဆင့် ဝင်ပါ။'), duration: Duration(seconds: 8)),
            );
          }
          return;
        }
        final db = await DatabaseHelper.instance.database;
        final rows = await db.query('sync_state', columns: ['value'],
            where: 'key = ?', whereArgs: ['device_uuid'], limit: 1);
        final deviceId = rows.isNotEmpty && (rows.first['value'] ?? '').toString().isNotEmpty
            ? rows.first['value'].toString()
            : const Uuid().v4();
        await db.insert('sync_state', {
          'key': 'device_uuid', 'value': deviceId,
          'updated_at': DateTime.now().toUtc().toIso8601String(),
        }, conflictAlgorithm: ConflictAlgorithm.replace);
        final platform = Theme.of(context).platform == TargetPlatform.android ? 'android' : 'web';
        final pharmacyId = await Supabase.instance.client.rpc(
          'create_pharmacy_for_current_user',
          params: {
            'p_name': credentials[3],
            'p_device_id': deviceId,
            'p_device_label': 'Hein Pharmacy Android',
            'p_platform': platform,
          },
        );
        final now = DateTime.now().toUtc().toIso8601String();
        final identity = {
          'pharmacy_id': pharmacyId.toString(),
          'cloud_enabled': 'true',
          'cloud_user_id': result.user!.id,
          'pharmacy_name': credentials[3],
        };
        for (final entry in identity.entries) {
          await db.insert('sync_state', {
            'key': entry.key, 'value': entry.value, 'updated_at': now,
          }, conflictAlgorithm: ConflictAlgorithm.replace);
        }
      } else {
        await auth.signInWithPassword(email: credentials[0], password: credentials[1]);
      }
      await _load();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(credentials[2] == 'signup'
            ? 'Cloud အကောင့်နှင့် ဆေးဆိုင်ဖန်တီးမှု အောင်မြင်ပါသည်'
            : 'Cloud အကောင့် Login အောင်မြင်ပါသည်')),
      );
    } on AuthException catch (e) {
      if (mounted) {
        setState(() => loading = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Cloud အကောင့်လုပ်ဆောင်မှု မအောင်မြင်ပါ: ${e.message}')),
        );
      }
    } catch (e) {
      if (mounted) {
        setState(() => loading = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Cloud အကောင့်လုပ်ဆောင်မှု မအောင်မြင်ပါ: $e')),
        );
      }
    } finally {
      emailController.dispose();
      passwordController.dispose();
      pharmacyController.dispose();
    }
  }

  Future<void> _load() async {
    setState(() { loading = true; error = null; });
    try {
      final db = await DatabaseHelper.instance.database;
      Future<int> count(String table) async =>
          Sqflite.firstIntValue(await db.rawQuery('SELECT COUNT(*) FROM $table')) ?? 0;
      final rows = await db.query('sync_state',
          where: 'key IN (?, ?, ?, ?)', whereArgs: ['pharmacy_id', 'device_uuid', 'cloud_enabled', 'catalogue_seed_completed_at']);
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
            deviceId = const Uuid().v4();
            await db.insert('sync_state', {
              'key': 'device_uuid', 'value': deviceId,
              'updated_at': DateTime.now().toUtc().toIso8601String(),
            }, conflictAlgorithm: ConflictAlgorithm.replace);
          }
          await client.rpc('register_pharmacy_device', params: {
            'p_pharmacy_id': state['pharmacy_id']!,
            'p_device_id': deviceId,
            'p_device_label': 'Hein Pharmacy Android',
            'p_platform': 'android',
          });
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
          'catalogue_seeded': (state['catalogue_seed_completed_at'] ?? '').isNotEmpty,
        };
        loading = false;
      });
      final counts = {
        'products': await count('products'),
        'batches': await count('batches'),
        'suppliers': await count('suppliers'),
        'outbox': await count('sync_outbox'),
        'conflicts': Sqflite.firstIntValue(await db.rawQuery(
          'SELECT COUNT(*) FROM sync_conflicts WHERE resolved_at IS NULL')) ?? 0,
      };
      final preflight = await DatabaseHelper.instance.cloudSyncPreflight();
      final conflicts = await db.query('sync_conflicts',
          orderBy: 'created_at DESC, id DESC', limit: 50);
      if (mounted) setState(() {
        status.addAll(counts);
        status.addAll(preflight);
        conflictRows = conflicts;
      });
      await _checkCompatibility(silent: true);
    } catch (e) {
      if (mounted) setState(() { error = e.toString(); loading = false; });
    }
  }


  Future<void> _checkCompatibility({bool silent = false}) async {
    if (compatibilityLoading) return;
    if (mounted) setState(() { compatibilityLoading = true; compatibilityError = null; });
    try {
      final report = await CloudDataCompatibilityService.instance.check();
      if (!mounted) return;
      setState(() { compatibilityReport = report; compatibilityLoading = false; });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        compatibilityError = e.toString();
        compatibilityLoading = false;
        compatibilityReport = {};
      });
      if (!silent) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Data ကိုက်ညီမှု စစ်ဆေးမရပါ: $e')),
        );
      }
    }
  }

  Future<void> _pullNow() async {
    if (pulling) return;
    setState(() => pulling = true);
    try {
      final coordinated = await CloudSyncCoordinator.instance.pullOnly();
      if (!mounted) return;
      if (coordinated['status'] == 'busy') {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Cloud Data ပြန်ယူခြင်း လုပ်ဆောင်နေပြီးဖြစ်သည်')),
        );
        return;
      }
      final result = Map<String, dynamic>.from(coordinated['pull'] as Map);
      final results = Map<String, dynamic>.from(result['results'] as Map? ?? {});
      final errors = Map<String, dynamic>.from(result['errors'] as Map? ?? {});
      String countFor(String key, String field) =>
          '${(results[key] as Map?)?[field] ?? 0}';
      final message = [
        'ဆေး/Supplier: ${countFor('catalogue', 'updated')}',
        'Stock Batch: ${countFor('batches', 'inserted')} အသစ်',
        'Expense: ${countFor('expenses', 'inserted')} အသစ်',
        'Movement: ${countFor('movements', 'inserted')} အသစ်',
        'Adjustment: ${countFor('adjustments', 'inserted')} အသစ်',
        'Conflict: ${results.values.fold<int>(0, (sum, item) => sum + ((item['conflicts'] as num?)?.toInt() ?? 0))}',
        if (errors.isNotEmpty) 'အမှား: ${errors.length} မျိုး',
      ].join(' • ');
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(message), duration: const Duration(seconds: 8)),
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



  /// Runs supported Local -> Cloud dispatch first, then Cloud -> Local pull.
  /// Unsupported outbox entities remain queued; this is not a destructive reset.
  Future<void> _fullSyncNow() async {
    if (fullSyncing || syncing || pulling) return;
    if (compatibilityReport['ready'] != true) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Full Sync မလုပ်မီ Data ကိုက်ညီမှုစစ်ဆေးပြီး ပြဿနာများကို အရင်ဖြေရှင်းပါ။')),
      );
      await _checkCompatibility();
      return;
    }
    setState(() => fullSyncing = true);
    try {
      final coordinated = await CloudSyncCoordinator.instance.fullSync(limit: 100);
      if (!mounted) return;
      if (coordinated['status'] == 'busy') {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('အခြား Sync လုပ်ငန်းတစ်ခု လုပ်ဆောင်နေပြီးဖြစ်သည်။ ပြီးဆုံးမှ ထပ်ကြိုးစားပါ။')),
        );
        return;
      }
      final push = Map<String, dynamic>.from(coordinated['push'] as Map? ?? {});
      final pull = Map<String, dynamic>.from(coordinated['pull'] as Map? ?? {});
      final results = Map<String, dynamic>.from(pull['results'] as Map? ?? {});
      final errors = Map<String, dynamic>.from(pull['errors'] as Map? ?? {});
      int sumField(String field) => results.values.fold<int>(0, (sum, value) {
        final row = value is Map ? value : const <String, dynamic>{};
        return sum + ((row[field] as num?)?.toInt() ?? 0);
      });
      final pulled = sumField('inserted') + sumField('updated');
      final pullConflicts = sumField('conflicts');
      final sent = (push['sent'] as num?)?.toInt() ?? 0;
      final failed = (push['failed'] as num?)?.toInt() ?? 0;
      final deferred = (push['deferred'] as num?)?.toInt() ?? 0;
      final message = 'Cloud သို့ပို့ပြီး $sent ခု • Push အမှား $failed ခု • '
          'မပံ့ပိုးသေး/စောင့်ဆိုင်း $deferred ခု • Cloud မှရရှိ $pulled ခု • '
          'Pull Conflict $pullConflicts ခု • Pull Error ${errors.length} မျိုး';
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(message), duration: const Duration(seconds: 10)),
      );
      await _load();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('နှစ်ဘက် Sync မအောင်မြင်ပါ: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => fullSyncing = false);
    }
  }



  bool _isValidIsoExpiryDate(String value) {
    final match = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$').firstMatch(value.trim());
    if (match == null) return false;
    final year = int.parse(match.group(1)!);
    final month = int.parse(match.group(2)!);
    final day = int.parse(match.group(3)!);
    final parsed = DateTime(year, month, day);
    return parsed.year == year && parsed.month == month && parsed.day == day;
  }

  /// Let the user correct malformed batch expiry dates before the atomic seed.
  /// Corrections are saved locally immediately; no stock quantities are changed.
  Future<bool> _repairInvalidBatchExpiryDates(Database db) async {
    final rows = await db.rawQuery('''
      SELECT b.id, b.expiry_date, b.supplier, p.name AS product_name
      FROM batches b
      JOIN products p ON p.id = b.product_id
      WHERE b.expiry_date IS NOT NULL
        AND TRIM(CAST(b.expiry_date AS TEXT)) <> ''
      ORDER BY p.name COLLATE NOCASE, b.id
    ''');
    final invalidRows = rows.where((row) =>
      !_isValidIsoExpiryDate((row['expiry_date'] ?? '').toString())).toList();
    if (invalidRows.isEmpty) return true;

    for (final row in invalidRows) {
      if (!mounted) return false;
      final medicine = (row['product_name'] ?? 'မသိရသောဆေး').toString();
      final supplier = (row['supplier'] ?? '').toString();
      final oldDate = (row['expiry_date'] ?? '').toString();
      final shouldChoose = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) => AlertDialog(
          title: const Text('သက်တမ်းကုန်ရက် ပြင်ဆင်ရန်'),
          content: Text(
            'ရက်စွဲမမှန်သော Stock Batch တစ်ခု တွေ့ရှိပါသည်။\n\n'
            'ဆေးအမည်: ' + medicine + '\n'
            'Supplier: ' + (supplier.isEmpty ? 'မဖော်ပြထား' : supplier) + '\n'
            'လက်ရှိရက်စွဲ: ' + oldDate + '\n\n'
            'မှန်ကန်သော သက်တမ်းကုန်ရက်ကို ရွေးချယ်ပါ။ မူရင်းရက်စွဲကို အလိုအလျောက် မပြောင်းပါ။',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('Upload ရပ်မည်'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('ရက်စွဲရွေးမည်'),
            ),
          ],
        ),
      );
      if (shouldChoose != true || !mounted) return false;

      final picked = await showDatePicker(
        context: context,
        initialDate: DateTime.now(),
        firstDate: DateTime(1900),
        lastDate: DateTime(2100),
        helpText: medicine + ' — သက်တမ်းကုန်ရက်',
        cancelText: 'မလုပ်တော့ပါ',
        confirmText: 'သိမ်းမည်',
      );
      if (picked == null) return false;
      final corrected = picked.year.toString().padLeft(4, '0') + '-' +
          picked.month.toString().padLeft(2, '0') + '-' +
          picked.day.toString().padLeft(2, '0');
      await db.update(
        'batches',
        {'expiry_date': corrected},
        where: 'id = ?',
        whereArgs: [row['id']],
      );
    }

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('ရက်စွဲမှားနေသော Batch ' +
          invalidRows.length.toString() +
          ' ခုကို Local Database ထဲတွင် ပြင်ဆင်သိမ်းဆည်းပြီးပါပြီ။')),
      );
    }
    return true;
  }

  Future<void> _seedCatalogueNow() async {
    if (catalogueUploading || fullSyncing || syncing || pulling || loading) return;
    if (Supabase.instance.client.auth.currentUser == null ||
        status['reachable'] != true) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Production Cloud Login နှင့် Device ချိတ်ဆက်မှု လိုအပ်ပါသည်')),
      );
      return;
    }
    final db = await DatabaseHelper.instance.database;
    final datesReady = await _repairInvalidBatchExpiryDates(db);
    if (!datesReady || !mounted) return;
    Future<int> count(String table) async =>
        Sqflite.firstIntValue(await db.rawQuery('SELECT COUNT(*) FROM $table')) ?? 0;
    final supplierCount = await count('suppliers');
    final productCount = await count('products');
    final barcodeCount = await count('product_barcodes');
    final batchCount = await count('batches');
    if (!mounted) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Cloud Catalogue ကို ပထမအကြိမ် Upload လုပ်မည်'),
        content: Text(
          'Cloud သို့ အောက်ပါ Local Catalogue Snapshot ကို တစ်ကြိမ်သာ တင်ပါမည်။\n\n'
          'Supplier: $supplierCount\n'
          'ဆေးစာရင်း: $productCount\n'
          'Barcode: $barcodeCount\n'
          'Stock Batch: $batchCount\n\n'
          'လက်ရှိ Batch လက်ကျန် Qty ကို Cloud ၏ စတင်လက်ကျန်အဖြစ် တင်ပါမည်။ '
          'အရောင်း/အဝယ်/Expense မှတ်တမ်းများကို ဤလုပ်ဆောင်ချက်က မတင်ပါ။ '
          'တင်ပြီးနောက် Batch လက်ကျန်ကို ထပ်မံ Snapshot အဖြစ် အစားမထိုးနိုင်ပါ။ '
          'Local ဆေးစာရင်း၊ Supplier၊ Stock နှင့် မှတ်တမ်းများကို မဖျက်/မပြောင်းပါ။ '
          'Production Cloud Catalogue လုံးဝအလွတ်ဖြစ်မှသာ Server က လက်ခံပါမည်။',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('မလုပ်တော့ပါ'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('အတည်ပြုပြီး Upload လုပ်မည်'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => catalogueUploading = true);
    try {
      final result = await AndroidCatalogueSeedService.instance.uploadInitialCatalogue();
      if (!mounted) return;
      final unresolved = (result['unresolved_supplier_names'] as num?)?.toInt() ?? 0;
      final message = 'Catalogue Upload အောင်မြင်ပါသည် • Supplier ' +
          (result['suppliers'] ?? '') .toString() + ' • ဆေး ' +
          (result['products'] ?? '').toString() + ' • Barcode ' +
          (result['barcodes'] ?? '').toString() + ' • Batch ' +
          (result['batches'] ?? '').toString() +
          (unresolved > 0 ? ' • Supplier ID မချိတ်နိုင်သော Batch ' +
            unresolved.toString() + ' ခု (အမည် Snapshot သိမ်းထားသည်)' : '');
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(message), duration: const Duration(seconds: 12)),
      );
      await _load();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Catalogue Upload မအောင်မြင်ပါ: $e'), duration: const Duration(seconds: 12)),
        );
      }
    } finally {
      if (mounted) setState(() => catalogueUploading = false);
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
      // Include the actual dispatcher/RPC exception, but never queued transaction payloads.
      final outboxErrorDetails = await db.rawQuery("""
        SELECT entity_type, status, attempts, last_error, created_at
        FROM sync_outbox
        WHERE status IN ('pending','failed','conflict','in_progress')
          AND last_error IS NOT NULL AND TRIM(last_error) <> ''
        ORDER BY CASE status WHEN 'failed' THEN 0 WHEN 'conflict' THEN 1 ELSE 2 END,
          created_at DESC, id DESC
        LIMIT 20
      """);
      final errorClasses = await db.rawQuery("""
        SELECT entity_type, status,
          CASE
            WHEN lower(last_error) LIKE '%foreign key%' OR lower(last_error) LIKE '%23503%' THEN 'FOREIGN_KEY'
            WHEN lower(last_error) LIKE '%duplicate%' OR lower(last_error) LIKE '%23505%' OR lower(last_error) LIKE '%unique constraint%' THEN 'DUPLICATE'
            WHEN lower(last_error) LIKE '%401%' OR lower(last_error) LIKE '%403%' OR lower(last_error) LIKE '%auth%' OR lower(last_error) LIKE '%permission%' THEN 'AUTH_OR_PERMISSION'
            WHEN lower(last_error) LIKE '%timeout%' OR lower(last_error) LIKE '%socket%' OR lower(last_error) LIKE '%network%' OR lower(last_error) LIKE '%connection%' THEN 'NETWORK_OR_TIMEOUT'
            WHEN lower(last_error) LIKE '%invalid%' OR lower(last_error) LIKE '%not null%' OR lower(last_error) LIKE '%22023%' THEN 'INVALID_DATA'
            ELSE 'OTHER'
          END AS error_class,
          COUNT(*) AS total
        FROM sync_outbox
        WHERE status IN ('pending','failed','in_progress')
          AND last_error IS NOT NULL AND TRIM(last_error) <> ''
        GROUP BY entity_type, status, error_class
        ORDER BY entity_type, status, error_class
      """);
      final stuckAtLimit = await count(
        "SELECT COUNT(*) FROM sync_outbox WHERE status IN ('pending','failed','in_progress') AND attempts >= 5");
      final identity = await AndroidCloudPullService.instance.previewCatalogueIdentityMatches();
      final batch = await AndroidCloudPullService.instance.previewBatchPull();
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
        'Error အမျိုးအစားအလိုက် (မူရင်း Error စာသား/ကိုယ်ရေးဒေတာ မဖော်ပြ):',
        ...errorClasses.map((e) => '  ${e['entity_type']} / ${e['status']} / ${e['error_class']}: ${e['total']}'),
        '--- မူရင်း Error အသေးစိတ် (နောက်ဆုံး ၂၀ ခု၊ Queue Payload မပါ) ---',
        ...(outboxErrorDetails.isEmpty
            ? ['မူရင်း Error မှတ်တမ်း မရှိပါ။ Sync လုပ်ပြီးနောက် ပြန်စစ်ပါ။']
            : outboxErrorDetails.map((e) {
                var detail = (e['last_error'] ?? '').toString().trim();
                // Redact bearer tokens without relying on unsupported inline regex flags.
                detail = detail.replaceAll(
                  RegExp(r'bearer\s+[A-Za-z0-9._~+/-]+=*', caseSensitive: false),
                  'Bearer [REDACTED]',
                );
                if (detail.length > 1200) {
                  detail = '${detail.substring(0, 1200)}… [ဖြတ်တောက်ထားသည်]';
                }
                return '  ${e['entity_type']} / ${e['status']} / ကြိုးစားမှု ${e['attempts']} ကြိမ်\n'
                    '  Error: $detail';
              })),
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
        '--- Cloud Catalogue / Batch Read-only စစ်ဆေးမှု ---',
        'Cloud ဆေးစာရင်း: ${identity['cloud_products'] ?? 'မရရှိ'}',
        'ဆေးအမည်/Barcode ကိုက်ညီ: ${identity['product_name_matches'] ?? 'မရရှိ'}',
        'ဆေးအမည် မရှင်းလင်း/ထပ်နေ: ${identity['product_ambiguous'] ?? 'မရရှိ'}',
        'Local ဆေး မတွေ့: ${identity['product_unmatched'] ?? 'မရရှိ'}',
        'Cloud Supplier: ${identity['cloud_suppliers'] ?? 'မရရှိ'}',
        'Supplier အမည် ကိုက်ညီ: ${identity['supplier_name_matches'] ?? 'မရရှိ'}',
        'Supplier မရှင်းလင်း/ထပ်နေ: ${identity['supplier_ambiguous'] ?? 'မရရှိ'}',
        'Local Supplier မတွေ့: ${identity['supplier_unmatched'] ?? 'မရရှိ'}',
        'Cloud Batch: ${batch['cloud_batches'] ?? 'မရရှိ'}',
        'Local Batch စုစုပေါင်း: ${batch['local_batch_count'] ?? 'မရရှိ'}',
        'Cloud Batch UUID တူညီ: ${batch['cloud_batch_uuid_matched'] ?? 'မရရှိ'}',
        'Source Key ဖြင့် Local Batch ကိုက်ညီ: ${batch['batch_comparable_by_source_key'] ?? 'မရရှိ'}',
        'Cloud Product FK မှန်ကန်: ${batch['cloud_product_fk_valid'] ?? 'မရရှိ'}',
        'Cloud Product FK မရှိ: ${batch['cloud_product_fk_orphan'] ?? 'မရရှိ'}',
        'Local Product UUID ဖြင့် မချိတ်ဆက်နိုင်: ${batch['missing_products'] ?? 'မရရှိ'}',
        'Cloud Supplier FK မှန်ကန်: ${batch['cloud_supplier_fk_valid'] ?? 'မရရှိ'}',
        'Cloud Supplier FK မရှိ: ${batch['cloud_supplier_fk_orphan'] ?? 'မရရှိ'}',
        'Local Supplier UUID ဖြင့် မချိတ်ဆက်နိုင်: ${batch['missing_suppliers'] ?? 'မရရှိ'}',
        'Batch Source Key ထပ်နေ: ${batch['source_key_collisions'] ?? 'မရရှိ'}',
        'Batch Product မတူ: ${batch['batch_product_mismatch'] ?? 'မရရှိ'}',
        'Batch Supplier မတူ: ${batch['batch_supplier_mismatch'] ?? 'မရရှိ'}',
        'Cloud မှ Batch အသစ်အဖြစ် ယူနိုင်မည့်အရေအတွက် (Preview): ${batch['safe_import_preview'] ?? 'မရရှိ'}',
        'Local Product UUID ဖြင့် မချိတ်ဆက်နိုင်သော Batch: ${batch['missing_products'] ?? 'မရရှိ'}',
        'Cloud Product FK အမှန်တကယ် မရှိသော Batch: ${batch['cloud_product_fk_orphan'] ?? 'မရရှိ'}',
        'Batch Qty မတူမှု: ${batch['batch_qty_mismatch'] ?? 'မရရှိ'}',
        'Batch ဝယ်ရင်းဈေး မတူမှု: ${batch['batch_buying_cost_mismatch'] ?? 'မရရှိ'}',
        'Batch ရောင်းဈေး မတူမှု: ${batch['batch_selling_price_mismatch'] ?? 'မရရှိ'}',
        'Batch Expiry မတူမှု: ${batch['batch_expiry_mismatch'] ?? 'မရရှိ'}',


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
      final coordinated = await CloudSyncCoordinator.instance.pushOnly();
      if (!mounted) return;
      final result = Map<String, dynamic>.from(coordinated['push'] as Map? ?? {});
      final message = coordinated['status'] == 'busy'
          ? 'အခြား Sync လုပ်ငန်းတစ်ခု လုပ်ဆောင်နေပြီးဖြစ်သည်'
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

  void _showConflictDetails(Map<String, Object?> row) {
    final entity = (row['entity_type'] ?? 'Data').toString();
    final uuid = (row['entity_uuid'] ?? '').toString();
    final reason = (row['reason'] ?? 'အကြောင်းရင်း မဖော်ပြထားပါ').toString();
    final createdAt = (row['created_at'] ?? '').toString();
    final localPayload = (row['local_payload'] ?? '').toString();
    final serverPayload = (row['server_payload'] ?? 'Cloud Data မရှိပါ').toString();

    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('$entity Conflict အသေးစိတ်'),
        content: SizedBox(
          width: double.maxFinite,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text('အမျိုးအစား', style: TextStyle(fontWeight: FontWeight.bold)),
                SelectableText(entity),
                const SizedBox(height: 8),
                const Text('Record UUID', style: TextStyle(fontWeight: FontWeight.bold)),
                SelectableText(uuid.isEmpty ? '-' : uuid),
                const SizedBox(height: 8),
                const Text('ဖြစ်ရသည့်အကြောင်းရင်း', style: TextStyle(fontWeight: FontWeight.bold)),
                SelectableText(reason),
                const SizedBox(height: 8),
                const Text('ဖြစ်ပွားသည့်အချိန်', style: TextStyle(fontWeight: FontWeight.bold)),
                SelectableText(createdAt.isEmpty ? '-' : createdAt),
                const Divider(height: 24),
                const Text('Local Data', style: TextStyle(fontWeight: FontWeight.bold)),
                SelectableText(localPayload.isEmpty ? '-' : localPayload),
                const Divider(height: 24),
                const Text('Cloud Data', style: TextStyle(fontWeight: FontWeight.bold)),
                SelectableText(serverPayload),
                const SizedBox(height: 8),
                const Text(
                  'ဤစာမျက်နှာသည် ကြည့်ရှုရန်သာဖြစ်ပြီး Data ကို ပြင်ဆင်ခြင်း/ဖျက်ခြင်း မလုပ်ပါ။',
                  style: TextStyle(color: Colors.deepOrange, fontSize: 12),
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('ပိတ်ရန်'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Cloud Sync အခြေအနေ'),
      actions: [IconButton(onPressed: loading ? null : _load,
        tooltip: 'ပြန်စစ်ရန်', icon: const Icon(Icons.refresh))]),
    body: loading ? const Center(child: CircularProgressIndicator())
      : error != null ? Center(child: Padding(padding: const EdgeInsets.all(20), child: Text(error!)))
      : ListView(padding: const EdgeInsets.all(16), children: [
        if (Supabase.instance.client.auth.currentUser == null)
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text('Cloud အကောင့် Login မဝင်ရသေးပါ', style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
                  const SizedBox(height: 6),
                  const Text('Sync မလုပ်မီ Cloud အကောင့်သို့ Login ဝင်ရန် လိုအပ်ပါသည်။ Login ဝင်ခြင်းကြောင့် ဖုန်းထဲရှိ Local Data များ မပျက်ပါ။'),
                  const SizedBox(height: 12),
                  FilledButton.icon(
                    onPressed: _loginToCloud,
                    icon: const Icon(Icons.login),
                    label: const Text('Cloud Login ဝင်ရန်'),
                  ),
                ],
              ),
            ),
          ),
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
            const Text('Full Sync မတိုင်မီ Data ကိုက်ညီမှု စစ်ဆေးခြင်း', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
            const SizedBox(height: 6),
            const Text('Local နှင့် Cloud ရှိ မှတ်တမ်းများကို အရေအတွက်တင်မက UUID အလိုက် တိုက်စစ်ပါမည်။ မည်သည့်ဘက်တွင်သာရှိနေသည့် Data၊ UUID မရှိသည့် Data နှင့် Sync Queue ပြဿနာများကို Full Sync မလုပ်မီ ပြသပေးပါမည်။ ဤစစ်ဆေးမှုသည် Data ကို မပြင်/မဖျက်ပါ။'),
            const SizedBox(height: 10),
            if (compatibilityLoading)
              const ListTile(leading: SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2)), title: Text('Local / Cloud Data ကို တိုက်စစ်နေသည်...'))
            else if (compatibilityError != null)
              ListTile(leading: const Icon(Icons.error_outline, color: Colors.red), title: const Text('စစ်ဆေးမှု မအောင်မြင်ပါ'), subtitle: Text(compatibilityError!))
            else if (compatibilityReport.isNotEmpty) ...[
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: Icon(compatibilityReport['ready'] == true ? Icons.verified : Icons.warning_amber_rounded,
                  color: compatibilityReport['ready'] == true ? Colors.green : Colors.deepOrange),
                title: Text(compatibilityReport['ready'] == true ? 'Data ကိုက်ညီပြီး Full Sync လုပ်နိုင်ပါသည်' : 'Data မကိုက်ညီသေးပါ — ပြင်ဆင်ရန်လိုသည်',
                  style: const TextStyle(fontWeight: FontWeight.bold)),
                subtitle: Text('Pending: ${compatibilityReport['pending'] ?? 0} • Conflict: ${compatibilityReport['conflicts'] ?? 0} • Integrity ပြဿနာ: ${compatibilityReport['integrity_problems'] ?? 0}'),
              ),
              ...((compatibilityReport['tables'] as Map<String, dynamic>? ?? {}).entries.map((entry) {
                final row = Map<String, dynamic>.from(entry.value as Map);
                final ok = row['matched'] == true;
                return ListTile(
                  dense: true,
                  contentPadding: const EdgeInsets.only(left: 8),
                  leading: Icon(ok ? Icons.check_circle_outline : Icons.report_problem_outlined,
                    color: ok ? Colors.green : Colors.deepOrange, size: 20),
                  title: Text(entry.key),
                  subtitle: Text('Local ${row['local_count']} • Cloud ${row['cloud_count']} • တူညီ ${row['matched_count']} • Local သာ ${row['local_only']} • Cloud သာ ${row['cloud_only']} • UUID မရှိ ${row['missing_uuid']}'),
                  trailing: (row['matched'] == true) ? null : const Icon(Icons.chevron_right),
                  onTap: row['matched'] == true ? null : () {
                    Navigator.push(context, MaterialPageRoute(
                      builder: (_) => CloudMismatchRepairScreen(initialTable: entry.key),
                    )).then((_) => _checkCompatibility(silent: true));
                  },
                );
              })),
            ],
            const SizedBox(height: 8),
            OutlinedButton.icon(
              onPressed: compatibilityLoading || fullSyncing || syncing || pulling ? null : () => _checkCompatibility(),
              icon: const Icon(Icons.fact_check_outlined),
              label: const Text('Data ကိုက်ညီမှု ပြန်စစ်ရန်'),
            ),
          ],
        ))),
        Card(child: Padding(padding: const EdgeInsets.all(16), child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text('နှစ်ဘက် Sync စမ်းသပ်ရန် (Push → Pull)', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            const Text(
              'အရင်ဆုံး Local မှ ပံ့ပိုးထားသော Queue များကို Cloud သို့ပို့ပြီး၊ ထို့နောက် Cloud မှ လက်ရှိပံ့ပိုးထားသော ဆေး၊ Supplier၊ Batch၊ အရောင်း၊ အဝယ်၊ အသုံးစရိတ်နှင့် Stock မှတ်တမ်းများကို ပြန်ယူပါမည်။ '
              'မပံ့ပိုးသေးသော Queue များကို မဖျက်ဘဲ စောင့်ဆိုင်းအဖြစ်ထားပါမည်။ Conflict ဖြစ်ပါက အလိုအလျောက် အစားမထိုးပါ။',
            ),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: fullSyncing || syncing || pulling || loading || compatibilityReport['ready'] != true ? null : _fullSyncNow,
              icon: fullSyncing
                  ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.sync_alt),
              label: Text(fullSyncing ? 'နှစ်ဘက် Sync လုပ်နေသည်...' : compatibilityReport['ready'] == true ? 'နှစ်ဘက် Full Sync လုပ်ရန်' : 'ကိုက်ညီမှုအောင်မြင်မှ Full Sync လုပ်နိုင်မည်'),
            ),
          ],
        ))),
        Card(child: Padding(padding: const EdgeInsets.all(16), child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text('Cloud မှ Data ပြန်ယူခြင်း', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            const Text(
              'Cloud မှ ဆေးစာရင်း၊ Supplier၊ Barcode၊ Stock Batch၊ အရောင်း/အဝယ်ဘောင်ချာ၊ အသုံးစရိတ်၊ Stock Movement နှင့် Stock Adjustment မှတ်တမ်းများကို အစဉ်လိုက် ပြန်ယူပါမည်။ '
              'မပြီးသေးသော Local ပြင်ဆင်ချက်များကို အစားမထိုးဘဲ Conflict အဖြစ် ထိန်းသိမ်းပြီး ထပ်မံနှိပ်လည်း UUID ဖြင့် ထပ်မပွားစေပါ။ '
              'အရောင်း/အဝယ်ဘောင်ချာများကို မှတ်တမ်းအဖြစ်သာ ပြန်ယူပြီး လက်ကျန် Qty ကို ထပ်မံပြောင်းလဲခြင်း မလုပ်ပါ။',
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
            const Text('Android Outbox Sync', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            const Text(
              'Supplier၊ ဆေးစာရင်းနှင့် Expense များကို တိုက်ရိုက် Sync လုပ်ပြီး '
              'Sale/Purchase/Stock လုပ်ငန်းများကို Atomic RPC ဖြင့် ပို့ပါမည်။ '
              'မအောင်မြင်ပါက မူရင်း Error အကြောင်းအရာကို စမ်းသပ်မှုရလဒ်တွင် ဖော်ပြပါမည်။',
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
              'ပထမအကြိမ်အတွက် Supplier၊ ဆေးစာရင်း၊ ထပ်ဆောင်း Barcode နှင့် လက်ရှိ Stock Batch Snapshot ကိုသာ တင်ပါမည်။ '
              'ဒီလုပ်ဆောင်ချက်သည် အရောင်း/အဝယ်/Expense မှတ်တမ်းများကို မတင်ပါ။ '
              'Cloud Catalogue အလွတ်ဖြစ်မှသာ Owner အကောင့်ဖြင့် တစ်ကြိမ်တည်း အောင်မြင်နိုင်ပြီး '
              'ရှိပြီးသား Cloud Stock ကို အစားမထိုးနိုင်ပါ။',
            ),
            const SizedBox(height: 12),
            if (status['catalogue_seeded'] == true)
              const ListTile(
                contentPadding: EdgeInsets.zero,
                leading: Icon(Icons.check_circle, color: Colors.green),
                title: Text('ဒီဖုန်းမှ Catalogue Seed အောင်မြင်ပြီးပါပြီ'),
              )
            else
              FilledButton.icon(
                onPressed: catalogueUploading || loading || status['reachable'] != true
                    ? null : _seedCatalogueNow,
                icon: catalogueUploading
                    ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.cloud_upload),
                label: Text(catalogueUploading ? 'Catalogue Upload လုပ်နေသည်...' : 'Catalogue ကို Cloud သို့ Upload လုပ်ရန်'),
              ),
          ],
        ))),
        if (error != null) Padding(padding: const EdgeInsets.all(8), child: Text(error!, style: const TextStyle(color: Colors.red))),
        const SizedBox(height: 12),
        const Text('Sync Conflict မှတ်တမ်းများ', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
        Card(child: Padding(padding: const EdgeInsets.all(12), child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('မဖြေရှင်းရသေးသော Conflict ${status['conflicts'] ?? 0} ခု • နောက်ဆုံး Conflict History ${conflictRows.length} ခုကို ပြသထားသည်။ Data တူညီကြောင်း အတည်ပြုပြီးမှသာ အဟောင်းကို ဖြေရှင်းပြီးအဖြစ် သတ်မှတ်သည်။'),
            if (conflictRows.isEmpty)
              const Padding(padding: EdgeInsets.symmetric(vertical: 12), child: Text('Conflict မှတ်တမ်း မရှိသေးပါ။'))
            else
              ...conflictRows.map((row) => Card(
                margin: const EdgeInsets.symmetric(vertical: 4),
                child: ListTile(
                  leading: Icon(
                    row['resolved_at'] == null
                        ? Icons.warning_amber_rounded
                        : Icons.check_circle_outline,
                    color: row['resolved_at'] == null
                        ? Colors.deepOrange
                        : Colors.green,
                  ),
                  title: Text(
                    '${row['entity_type'] ?? 'Data'} • ${row['entity_uuid'] ?? ''} • ${row['resolved_at'] == null ? 'မဖြေရှင်းရသေး' : 'ဖြေရှင်းပြီး'}',
                    maxLines: 2, overflow: TextOverflow.ellipsis),
                  subtitle: Text(
                    '${row['reason'] ?? 'အကြောင်းရင်း မဖော်ပြထားပါ'}'
                    '${row['resolved_at'] == null ? '' : '\\nဖြေရှင်းချိန်: ${row['resolved_at']}'}',
                    maxLines: 3, overflow: TextOverflow.ellipsis),
                  trailing: const Icon(Icons.open_in_new),
                  onTap: () => _showConflictDetails(row),
                ),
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
).firstMatch(value.trim());
    if (match == null) return false;
    final year = int.parse(match.group(1)!);
    final month = int.parse(match.group(2)!);
    final day = int.parse(match.group(3)!);
    final parsed = DateTime(year, month, day);
    return parsed.year == year && parsed.month == month && parsed.day == day;
  }

  /// Let the user correct malformed batch expiry dates before the atomic seed.
  /// Corrections are saved locally immediately; no stock quantities are changed.
  Future<bool> _repairInvalidBatchExpiryDates(Database db) async {
    final rows = await db.rawQuery('''
      SELECT b.id, b.expiry_date, b.supplier, p.name AS product_name
      FROM batches b
      JOIN products p ON p.id = b.product_id
      WHERE b.expiry_date IS NOT NULL
        AND TRIM(CAST(b.expiry_date AS TEXT)) <> ''
      ORDER BY p.name COLLATE NOCASE, b.id
    ''');
    final invalidRows = rows.where((row) =>
      !_isValidIsoExpiryDate((row['expiry_date'] ?? '').toString())).toList();
    if (invalidRows.isEmpty) return true;

    for (final row in invalidRows) {
      if (!mounted) return false;
      final medicine = (row['product_name'] ?? 'မသိရသောဆေး').toString();
      final supplier = (row['supplier'] ?? '').toString();
      final oldDate = (row['expiry_date'] ?? '').toString();
      final shouldChoose = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) => AlertDialog(
          title: const Text('သက်တမ်းကုန်ရက် ပြင်ဆင်ရန်'),
          content: Text(
            'ရက်စွဲမမှန်သော Stock Batch တစ်ခု တွေ့ရှိပါသည်။\\n\\n'
            'ဆေးအမည်: $medicine\\n'
            'Supplier: ${supplier.isEmpty ? 'မဖော်ပြထား' : supplier}\\n'
            'လက်ရှိရက်စွဲ: $oldDate\\n\\n'
            'မှန်ကန်သော သက်တမ်းကုန်ရက်ကို ရွေးချယ်ပါ။ မူရင်းရက်စွဲကို အလိုအလျောက် မပြောင်းပါ။',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('Upload ရပ်မည်'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('ရက်စွဲရွေးမည်'),
            ),
          ],
        ),
      );
      if (shouldChoose != true || !mounted) return false;

      final picked = await showDatePicker(
        context: context,
        initialDate: DateTime.now(),
        firstDate: DateTime(1900),
        lastDate: DateTime(2100),
        helpText: '$medicine — သက်တမ်းကုန်ရက်',
        cancelText: 'မလုပ်တော့ပါ',
        confirmText: 'သိမ်းမည်',
      );
      if (picked == null) return false;
      final corrected = '${picked.year.toString().padLeft(4, '0')}-'
          '${picked.month.toString().padLeft(2, '0')}-'
          '${picked.day.toString().padLeft(2, '0')}';
      await db.update(
        'batches',
        {'expiry_date': corrected},
        where: 'id = ?',
        whereArgs: [row['id']],
      );
    }

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('ရက်စွဲမှားနေသော Batch ${invalidRows.length} ခုကို Local Database ထဲတွင် ပြင်ဆင်သိမ်းဆည်းပြီးပါပြီ။')),
      );
    }
    return true;
  }

  Future<void> _seedCatalogueNow() async {
    if (catalogueUploading || fullSyncing || syncing || pulling || loading) return;
    if (Supabase.instance.client.auth.currentUser == null ||
        status['reachable'] != true) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Production Cloud Login နှင့် Device ချိတ်ဆက်မှု လိုအပ်ပါသည်')),
      );
      return;
    }
    final db = await DatabaseHelper.instance.database;
    Future<int> count(String table) async =>
        Sqflite.firstIntValue(await db.rawQuery('SELECT COUNT(*) FROM $table')) ?? 0;
    final supplierCount = await count('suppliers');
    final productCount = await count('products');
    final barcodeCount = await count('product_barcodes');
    final batchCount = await count('batches');
    if (!mounted) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Cloud Catalogue ကို ပထမအကြိမ် Upload လုပ်မည်'),
        content: Text(
          'Cloud သို့ အောက်ပါ Local Catalogue Snapshot ကို တစ်ကြိမ်သာ တင်ပါမည်။\n\n'
          'Supplier: $supplierCount\n'
          'ဆေးစာရင်း: $productCount\n'
          'Barcode: $barcodeCount\n'
          'Stock Batch: $batchCount\n\n'
          'လက်ရှိ Batch လက်ကျန် Qty ကို Cloud ၏ စတင်လက်ကျန်အဖြစ် တင်ပါမည်။ '
          'အရောင်း/အဝယ်/Expense မှတ်တမ်းများကို ဤလုပ်ဆောင်ချက်က မတင်ပါ။ '
          'တင်ပြီးနောက် Batch လက်ကျန်ကို ထပ်မံ Snapshot အဖြစ် အစားမထိုးနိုင်ပါ။ '
          'Local ဆေးစာရင်း၊ Supplier၊ Stock နှင့် မှတ်တမ်းများကို မဖျက်/မပြောင်းပါ။ '
          'Production Cloud Catalogue လုံးဝအလွတ်ဖြစ်မှသာ Server က လက်ခံပါမည်။',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('မလုပ်တော့ပါ'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('အတည်ပြုပြီး Upload လုပ်မည်'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => catalogueUploading = true);
    try {
      final result = await AndroidCatalogueSeedService.instance.uploadInitialCatalogue();
      if (!mounted) return;
      final unresolved = (result['unresolved_supplier_names'] as num?)?.toInt() ?? 0;
      final message = 'Catalogue Upload အောင်မြင်ပါသည် • '
          'Supplier ${result['suppliers']} • ဆေး ${result['products']} • '
          'Barcode ${result['barcodes']} • Batch ${result['batches']}'
          '${unresolved > 0 ? ' • Supplier ID မချိတ်နိုင်သော Batch $unresolved ခု (အမည် Snapshot သိမ်းထားသည်)' : ''}';
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(message), duration: const Duration(seconds: 12)),
      );
      await _load();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Catalogue Upload မအောင်မြင်ပါ: $e'), duration: const Duration(seconds: 12)),
        );
      }
    } finally {
      if (mounted) setState(() => catalogueUploading = false);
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
      // Include the actual dispatcher/RPC exception, but never queued transaction payloads.
      final outboxErrorDetails = await db.rawQuery("""
        SELECT entity_type, status, attempts, last_error, created_at
        FROM sync_outbox
        WHERE status IN ('pending','failed','conflict','in_progress')
          AND last_error IS NOT NULL AND TRIM(last_error) <> ''
        ORDER BY CASE status WHEN 'failed' THEN 0 WHEN 'conflict' THEN 1 ELSE 2 END,
          created_at DESC, id DESC
        LIMIT 20
      """);
      final errorClasses = await db.rawQuery("""
        SELECT entity_type, status,
          CASE
            WHEN lower(last_error) LIKE '%foreign key%' OR lower(last_error) LIKE '%23503%' THEN 'FOREIGN_KEY'
            WHEN lower(last_error) LIKE '%duplicate%' OR lower(last_error) LIKE '%23505%' OR lower(last_error) LIKE '%unique constraint%' THEN 'DUPLICATE'
            WHEN lower(last_error) LIKE '%401%' OR lower(last_error) LIKE '%403%' OR lower(last_error) LIKE '%auth%' OR lower(last_error) LIKE '%permission%' THEN 'AUTH_OR_PERMISSION'
            WHEN lower(last_error) LIKE '%timeout%' OR lower(last_error) LIKE '%socket%' OR lower(last_error) LIKE '%network%' OR lower(last_error) LIKE '%connection%' THEN 'NETWORK_OR_TIMEOUT'
            WHEN lower(last_error) LIKE '%invalid%' OR lower(last_error) LIKE '%not null%' OR lower(last_error) LIKE '%22023%' THEN 'INVALID_DATA'
            ELSE 'OTHER'
          END AS error_class,
          COUNT(*) AS total
        FROM sync_outbox
        WHERE status IN ('pending','failed','in_progress')
          AND last_error IS NOT NULL AND TRIM(last_error) <> ''
        GROUP BY entity_type, status, error_class
        ORDER BY entity_type, status, error_class
      """);
      final stuckAtLimit = await count(
        "SELECT COUNT(*) FROM sync_outbox WHERE status IN ('pending','failed','in_progress') AND attempts >= 5");
      final identity = await AndroidCloudPullService.instance.previewCatalogueIdentityMatches();
      final batch = await AndroidCloudPullService.instance.previewBatchPull();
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
        'Error အမျိုးအစားအလိုက် (မူရင်း Error စာသား/ကိုယ်ရေးဒေတာ မဖော်ပြ):',
        ...errorClasses.map((e) => '  ${e['entity_type']} / ${e['status']} / ${e['error_class']}: ${e['total']}'),
        '--- မူရင်း Error အသေးစိတ် (နောက်ဆုံး ၂၀ ခု၊ Queue Payload မပါ) ---',
        ...(outboxErrorDetails.isEmpty
            ? ['မူရင်း Error မှတ်တမ်း မရှိပါ။ Sync လုပ်ပြီးနောက် ပြန်စစ်ပါ။']
            : outboxErrorDetails.map((e) {
                var detail = (e['last_error'] ?? '').toString().trim();
                // Redact bearer tokens without relying on unsupported inline regex flags.
                detail = detail.replaceAll(
                  RegExp(r'bearer\s+[A-Za-z0-9._~+/-]+=*', caseSensitive: false),
                  'Bearer [REDACTED]',
                );
                if (detail.length > 1200) {
                  detail = '${detail.substring(0, 1200)}… [ဖြတ်တောက်ထားသည်]';
                }
                return '  ${e['entity_type']} / ${e['status']} / ကြိုးစားမှု ${e['attempts']} ကြိမ်\n'
                    '  Error: $detail';
              })),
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
        '--- Cloud Catalogue / Batch Read-only စစ်ဆေးမှု ---',
        'Cloud ဆေးစာရင်း: ${identity['cloud_products'] ?? 'မရရှိ'}',
        'ဆေးအမည်/Barcode ကိုက်ညီ: ${identity['product_name_matches'] ?? 'မရရှိ'}',
        'ဆေးအမည် မရှင်းလင်း/ထပ်နေ: ${identity['product_ambiguous'] ?? 'မရရှိ'}',
        'Local ဆေး မတွေ့: ${identity['product_unmatched'] ?? 'မရရှိ'}',
        'Cloud Supplier: ${identity['cloud_suppliers'] ?? 'မရရှိ'}',
        'Supplier အမည် ကိုက်ညီ: ${identity['supplier_name_matches'] ?? 'မရရှိ'}',
        'Supplier မရှင်းလင်း/ထပ်နေ: ${identity['supplier_ambiguous'] ?? 'မရရှိ'}',
        'Local Supplier မတွေ့: ${identity['supplier_unmatched'] ?? 'မရရှိ'}',
        'Cloud Batch: ${batch['cloud_batches'] ?? 'မရရှိ'}',
        'Local Batch စုစုပေါင်း: ${batch['local_batch_count'] ?? 'မရရှိ'}',
        'Cloud Batch UUID တူညီ: ${batch['cloud_batch_uuid_matched'] ?? 'မရရှိ'}',
        'Source Key ဖြင့် Local Batch ကိုက်ညီ: ${batch['batch_comparable_by_source_key'] ?? 'မရရှိ'}',
        'Cloud Product FK မှန်ကန်: ${batch['cloud_product_fk_valid'] ?? 'မရရှိ'}',
        'Cloud Product FK မရှိ: ${batch['cloud_product_fk_orphan'] ?? 'မရရှိ'}',
        'Local Product UUID ဖြင့် မချိတ်ဆက်နိုင်: ${batch['missing_products'] ?? 'မရရှိ'}',
        'Cloud Supplier FK မှန်ကန်: ${batch['cloud_supplier_fk_valid'] ?? 'မရရှိ'}',
        'Cloud Supplier FK မရှိ: ${batch['cloud_supplier_fk_orphan'] ?? 'မရရှိ'}',
        'Local Supplier UUID ဖြင့် မချိတ်ဆက်နိုင်: ${batch['missing_suppliers'] ?? 'မရရှိ'}',
        'Batch Source Key ထပ်နေ: ${batch['source_key_collisions'] ?? 'မရရှိ'}',
        'Batch Product မတူ: ${batch['batch_product_mismatch'] ?? 'မရရှိ'}',
        'Batch Supplier မတူ: ${batch['batch_supplier_mismatch'] ?? 'မရရှိ'}',
        'Cloud မှ Batch အသစ်အဖြစ် ယူနိုင်မည့်အရေအတွက် (Preview): ${batch['safe_import_preview'] ?? 'မရရှိ'}',
        'Local Product UUID ဖြင့် မချိတ်ဆက်နိုင်သော Batch: ${batch['missing_products'] ?? 'မရရှိ'}',
        'Cloud Product FK အမှန်တကယ် မရှိသော Batch: ${batch['cloud_product_fk_orphan'] ?? 'မရရှိ'}',
        'Batch Qty မတူမှု: ${batch['batch_qty_mismatch'] ?? 'မရရှိ'}',
        'Batch ဝယ်ရင်းဈေး မတူမှု: ${batch['batch_buying_cost_mismatch'] ?? 'မရရှိ'}',
        'Batch ရောင်းဈေး မတူမှု: ${batch['batch_selling_price_mismatch'] ?? 'မရရှိ'}',
        'Batch Expiry မတူမှု: ${batch['batch_expiry_mismatch'] ?? 'မရရှိ'}',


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
      final coordinated = await CloudSyncCoordinator.instance.pushOnly();
      if (!mounted) return;
      final result = Map<String, dynamic>.from(coordinated['push'] as Map? ?? {});
      final message = coordinated['status'] == 'busy'
          ? 'အခြား Sync လုပ်ငန်းတစ်ခု လုပ်ဆောင်နေပြီးဖြစ်သည်'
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

  void _showConflictDetails(Map<String, Object?> row) {
    final entity = (row['entity_type'] ?? 'Data').toString();
    final uuid = (row['entity_uuid'] ?? '').toString();
    final reason = (row['reason'] ?? 'အကြောင်းရင်း မဖော်ပြထားပါ').toString();
    final createdAt = (row['created_at'] ?? '').toString();
    final localPayload = (row['local_payload'] ?? '').toString();
    final serverPayload = (row['server_payload'] ?? 'Cloud Data မရှိပါ').toString();

    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('$entity Conflict အသေးစိတ်'),
        content: SizedBox(
          width: double.maxFinite,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text('အမျိုးအစား', style: TextStyle(fontWeight: FontWeight.bold)),
                SelectableText(entity),
                const SizedBox(height: 8),
                const Text('Record UUID', style: TextStyle(fontWeight: FontWeight.bold)),
                SelectableText(uuid.isEmpty ? '-' : uuid),
                const SizedBox(height: 8),
                const Text('ဖြစ်ရသည့်အကြောင်းရင်း', style: TextStyle(fontWeight: FontWeight.bold)),
                SelectableText(reason),
                const SizedBox(height: 8),
                const Text('ဖြစ်ပွားသည့်အချိန်', style: TextStyle(fontWeight: FontWeight.bold)),
                SelectableText(createdAt.isEmpty ? '-' : createdAt),
                const Divider(height: 24),
                const Text('Local Data', style: TextStyle(fontWeight: FontWeight.bold)),
                SelectableText(localPayload.isEmpty ? '-' : localPayload),
                const Divider(height: 24),
                const Text('Cloud Data', style: TextStyle(fontWeight: FontWeight.bold)),
                SelectableText(serverPayload),
                const SizedBox(height: 8),
                const Text(
                  'ဤစာမျက်နှာသည် ကြည့်ရှုရန်သာဖြစ်ပြီး Data ကို ပြင်ဆင်ခြင်း/ဖျက်ခြင်း မလုပ်ပါ။',
                  style: TextStyle(color: Colors.deepOrange, fontSize: 12),
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('ပိတ်ရန်'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Cloud Sync အခြေအနေ'),
      actions: [IconButton(onPressed: loading ? null : _load,
        tooltip: 'ပြန်စစ်ရန်', icon: const Icon(Icons.refresh))]),
    body: loading ? const Center(child: CircularProgressIndicator())
      : error != null ? Center(child: Padding(padding: const EdgeInsets.all(20), child: Text(error!)))
      : ListView(padding: const EdgeInsets.all(16), children: [
        if (Supabase.instance.client.auth.currentUser == null)
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text('Cloud အကောင့် Login မဝင်ရသေးပါ', style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
                  const SizedBox(height: 6),
                  const Text('Sync မလုပ်မီ Cloud အကောင့်သို့ Login ဝင်ရန် လိုအပ်ပါသည်။ Login ဝင်ခြင်းကြောင့် ဖုန်းထဲရှိ Local Data များ မပျက်ပါ။'),
                  const SizedBox(height: 12),
                  FilledButton.icon(
                    onPressed: _loginToCloud,
                    icon: const Icon(Icons.login),
                    label: const Text('Cloud Login ဝင်ရန်'),
                  ),
                ],
              ),
            ),
          ),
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
            const Text('Full Sync မတိုင်မီ Data ကိုက်ညီမှု စစ်ဆေးခြင်း', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
            const SizedBox(height: 6),
            const Text('Local နှင့် Cloud ရှိ မှတ်တမ်းများကို အရေအတွက်တင်မက UUID အလိုက် တိုက်စစ်ပါမည်။ မည်သည့်ဘက်တွင်သာရှိနေသည့် Data၊ UUID မရှိသည့် Data နှင့် Sync Queue ပြဿနာများကို Full Sync မလုပ်မီ ပြသပေးပါမည်။ ဤစစ်ဆေးမှုသည် Data ကို မပြင်/မဖျက်ပါ။'),
            const SizedBox(height: 10),
            if (compatibilityLoading)
              const ListTile(leading: SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2)), title: Text('Local / Cloud Data ကို တိုက်စစ်နေသည်...'))
            else if (compatibilityError != null)
              ListTile(leading: const Icon(Icons.error_outline, color: Colors.red), title: const Text('စစ်ဆေးမှု မအောင်မြင်ပါ'), subtitle: Text(compatibilityError!))
            else if (compatibilityReport.isNotEmpty) ...[
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: Icon(compatibilityReport['ready'] == true ? Icons.verified : Icons.warning_amber_rounded,
                  color: compatibilityReport['ready'] == true ? Colors.green : Colors.deepOrange),
                title: Text(compatibilityReport['ready'] == true ? 'Data ကိုက်ညီပြီး Full Sync လုပ်နိုင်ပါသည်' : 'Data မကိုက်ညီသေးပါ — ပြင်ဆင်ရန်လိုသည်',
                  style: const TextStyle(fontWeight: FontWeight.bold)),
                subtitle: Text('Pending: ${compatibilityReport['pending'] ?? 0} • Conflict: ${compatibilityReport['conflicts'] ?? 0} • Integrity ပြဿနာ: ${compatibilityReport['integrity_problems'] ?? 0}'),
              ),
              ...((compatibilityReport['tables'] as Map<String, dynamic>? ?? {}).entries.map((entry) {
                final row = Map<String, dynamic>.from(entry.value as Map);
                final ok = row['matched'] == true;
                return ListTile(
                  dense: true,
                  contentPadding: const EdgeInsets.only(left: 8),
                  leading: Icon(ok ? Icons.check_circle_outline : Icons.report_problem_outlined,
                    color: ok ? Colors.green : Colors.deepOrange, size: 20),
                  title: Text(entry.key),
                  subtitle: Text('Local ${row['local_count']} • Cloud ${row['cloud_count']} • တူညီ ${row['matched_count']} • Local သာ ${row['local_only']} • Cloud သာ ${row['cloud_only']} • UUID မရှိ ${row['missing_uuid']}'),
                  trailing: (row['matched'] == true) ? null : const Icon(Icons.chevron_right),
                  onTap: row['matched'] == true ? null : () {
                    Navigator.push(context, MaterialPageRoute(
                      builder: (_) => CloudMismatchRepairScreen(initialTable: entry.key),
                    )).then((_) => _checkCompatibility(silent: true));
                  },
                );
              })),
            ],
            const SizedBox(height: 8),
            OutlinedButton.icon(
              onPressed: compatibilityLoading || fullSyncing || syncing || pulling ? null : () => _checkCompatibility(),
              icon: const Icon(Icons.fact_check_outlined),
              label: const Text('Data ကိုက်ညီမှု ပြန်စစ်ရန်'),
            ),
          ],
        ))),
        Card(child: Padding(padding: const EdgeInsets.all(16), child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text('နှစ်ဘက် Sync စမ်းသပ်ရန် (Push → Pull)', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            const Text(
              'အရင်ဆုံး Local မှ ပံ့ပိုးထားသော Queue များကို Cloud သို့ပို့ပြီး၊ ထို့နောက် Cloud မှ လက်ရှိပံ့ပိုးထားသော ဆေး၊ Supplier၊ Batch၊ အရောင်း၊ အဝယ်၊ အသုံးစရိတ်နှင့် Stock မှတ်တမ်းများကို ပြန်ယူပါမည်။ '
              'မပံ့ပိုးသေးသော Queue များကို မဖျက်ဘဲ စောင့်ဆိုင်းအဖြစ်ထားပါမည်။ Conflict ဖြစ်ပါက အလိုအလျောက် အစားမထိုးပါ။',
            ),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: fullSyncing || syncing || pulling || loading || compatibilityReport['ready'] != true ? null : _fullSyncNow,
              icon: fullSyncing
                  ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.sync_alt),
              label: Text(fullSyncing ? 'နှစ်ဘက် Sync လုပ်နေသည်...' : compatibilityReport['ready'] == true ? 'နှစ်ဘက် Full Sync လုပ်ရန်' : 'ကိုက်ညီမှုအောင်မြင်မှ Full Sync လုပ်နိုင်မည်'),
            ),
          ],
        ))),
        Card(child: Padding(padding: const EdgeInsets.all(16), child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text('Cloud မှ Data ပြန်ယူခြင်း', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            const Text(
              'Cloud မှ ဆေးစာရင်း၊ Supplier၊ Barcode၊ Stock Batch၊ အရောင်း/အဝယ်ဘောင်ချာ၊ အသုံးစရိတ်၊ Stock Movement နှင့် Stock Adjustment မှတ်တမ်းများကို အစဉ်လိုက် ပြန်ယူပါမည်။ '
              'မပြီးသေးသော Local ပြင်ဆင်ချက်များကို အစားမထိုးဘဲ Conflict အဖြစ် ထိန်းသိမ်းပြီး ထပ်မံနှိပ်လည်း UUID ဖြင့် ထပ်မပွားစေပါ။ '
              'အရောင်း/အဝယ်ဘောင်ချာများကို မှတ်တမ်းအဖြစ်သာ ပြန်ယူပြီး လက်ကျန် Qty ကို ထပ်မံပြောင်းလဲခြင်း မလုပ်ပါ။',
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
            const Text('Android Outbox Sync', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            const Text(
              'Supplier၊ ဆေးစာရင်းနှင့် Expense များကို တိုက်ရိုက် Sync လုပ်ပြီး '
              'Sale/Purchase/Stock လုပ်ငန်းများကို Atomic RPC ဖြင့် ပို့ပါမည်။ '
              'မအောင်မြင်ပါက မူရင်း Error အကြောင်းအရာကို စမ်းသပ်မှုရလဒ်တွင် ဖော်ပြပါမည်။',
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
              'ပထမအကြိမ်အတွက် Supplier၊ ဆေးစာရင်း၊ ထပ်ဆောင်း Barcode နှင့် လက်ရှိ Stock Batch Snapshot ကိုသာ တင်ပါမည်။ '
              'ဒီလုပ်ဆောင်ချက်သည် အရောင်း/အဝယ်/Expense မှတ်တမ်းများကို မတင်ပါ။ '
              'Cloud Catalogue အလွတ်ဖြစ်မှသာ Owner အကောင့်ဖြင့် တစ်ကြိမ်တည်း အောင်မြင်နိုင်ပြီး '
              'ရှိပြီးသား Cloud Stock ကို အစားမထိုးနိုင်ပါ။',
            ),
            const SizedBox(height: 12),
            if (status['catalogue_seeded'] == true)
              const ListTile(
                contentPadding: EdgeInsets.zero,
                leading: Icon(Icons.check_circle, color: Colors.green),
                title: Text('ဒီဖုန်းမှ Catalogue Seed အောင်မြင်ပြီးပါပြီ'),
              )
            else
              FilledButton.icon(
                onPressed: catalogueUploading || loading || status['reachable'] != true
                    ? null : _seedCatalogueNow,
                icon: catalogueUploading
                    ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.cloud_upload),
                label: Text(catalogueUploading ? 'Catalogue Upload လုပ်နေသည်...' : 'Catalogue ကို Cloud သို့ Upload လုပ်ရန်'),
              ),
          ],
        ))),
        if (error != null) Padding(padding: const EdgeInsets.all(8), child: Text(error!, style: const TextStyle(color: Colors.red))),
        const SizedBox(height: 12),
        const Text('Sync Conflict မှတ်တမ်းများ', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
        Card(child: Padding(padding: const EdgeInsets.all(12), child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('မဖြေရှင်းရသေးသော Conflict ${status['conflicts'] ?? 0} ခု • နောက်ဆုံး Conflict History ${conflictRows.length} ခုကို ပြသထားသည်။ Data တူညီကြောင်း အတည်ပြုပြီးမှသာ အဟောင်းကို ဖြေရှင်းပြီးအဖြစ် သတ်မှတ်သည်။'),
            if (conflictRows.isEmpty)
              const Padding(padding: EdgeInsets.symmetric(vertical: 12), child: Text('Conflict မှတ်တမ်း မရှိသေးပါ။'))
            else
              ...conflictRows.map((row) => Card(
                margin: const EdgeInsets.symmetric(vertical: 4),
                child: ListTile(
                  leading: Icon(
                    row['resolved_at'] == null
                        ? Icons.warning_amber_rounded
                        : Icons.check_circle_outline,
                    color: row['resolved_at'] == null
                        ? Colors.deepOrange
                        : Colors.green,
                  ),
                  title: Text(
                    '${row['entity_type'] ?? 'Data'} • ${row['entity_uuid'] ?? ''} • ${row['resolved_at'] == null ? 'မဖြေရှင်းရသေး' : 'ဖြေရှင်းပြီး'}',
                    maxLines: 2, overflow: TextOverflow.ellipsis),
                  subtitle: Text(
                    '${row['reason'] ?? 'အကြောင်းရင်း မဖော်ပြထားပါ'}'
                    '${row['resolved_at'] == null ? '' : '\\nဖြေရှင်းချိန်: ${row['resolved_at']}'}',
                    maxLines: 3, overflow: TextOverflow.ellipsis),
                  trailing: const Icon(Icons.open_in_new),
                  onTap: () => _showConflictDetails(row),
                ),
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

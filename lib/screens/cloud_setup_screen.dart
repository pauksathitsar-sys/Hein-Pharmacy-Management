import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';
import 'package:sqflite/sqflite.dart';
import '../database/database_helper.dart';
import '../services/cloud_sync_coordinator.dart';
import '../main.dart';

class CloudSetupGate extends StatefulWidget {
  const CloudSetupGate({super.key});

  @override
  State<CloudSetupGate> createState() => _CloudSetupGateState();
}

class _CloudSetupGateState extends State<CloudSetupGate> with WidgetsBindingObserver {
  bool loading = true;
  bool needsFreshStart = false;
  String? error;
  String? pharmacyName;
  bool _autoSyncRunning = false;
  StreamSubscription<List<ConnectivityResult>>? _connectivitySubscription;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _connectivitySubscription = Connectivity().onConnectivityChanged.listen((results) {
      if (results.any((result) => result != ConnectivityResult.none)) {
        unawaited(_runAutoSync());
      }
    });
    _checkAccount();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _connectivitySubscription?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_runAutoSync());
    }
  }

  Future<void> _runAutoSync() async {
    if (_autoSyncRunning || !mounted ||
        Supabase.instance.client.auth.currentUser == null) return;
    _autoSyncRunning = true;
    try {
      final db = await DatabaseHelper.instance.database;
      final rows = await db.query('sync_state',
        columns: ['key', 'value'],
        where: 'key IN (?, ?, ?)',
        whereArgs: ['pharmacy_id', 'device_uuid', 'catalogue_seed_completed_at'],
      );
      final state = <String, String>{
        for (final row in rows)
          row['key'].toString(): (row['value'] ?? '').toString(),
      };
      if ((state['pharmacy_id'] ?? '').isEmpty ||
          (state['device_uuid'] ?? '').isEmpty) return;
      // A second phone has no local seed marker. Enable auto-sync only after
      // the shared Cloud catalogue exists, so an empty new pharmacy is never
      // populated from an unreviewed device in the background.
      final cloudProducts = await Supabase.instance.client
          .from('products').select('id')
          .eq('pharmacy_id', state['pharmacy_id']!).limit(1);
      if (cloudProducts.isEmpty) return;
      // A single coordinator serializes this workflow against manual Sync actions.
      await CloudSyncCoordinator.instance.autoSync();
    } catch (_) {
      // Keep offline-first use uninterrupted; diagnostics remain available
      // from the Cloud Sync screen when the network is restored.
    } finally {
      _autoSyncRunning = false;
    }
  }

  Future<void> _checkAccount() async {
    try {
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
        if (mounted) setState(() {
          needsFreshStart = true;
          loading = false;
        });
        return;
      }
      if (mounted && needsFreshStart) setState(() => needsFreshStart = false);
      // Read the last successfully authenticated pharmacy identity locally
      // before making any network request. This lets an already-registered
      // device open its local database while offline.
      final db = await DatabaseHelper.instance.database;
      final cachedRows = await db.query(
        'sync_state',
        columns: ['key', 'value'],
        where: 'key IN (?, ?, ?, ?)',
        whereArgs: [
          'pharmacy_id',
          'cloud_enabled',
          'cloud_user_id',
          'pharmacy_name',
        ],
      );
      final cached = <String, String>{
        for (final row in cachedRows)
          row['key'].toString(): (row['value'] ?? '').toString(),
      };

      final user = Supabase.instance.client.auth.currentUser;
      final cachedUserId = cached['cloud_user_id'] ?? '';
      final cachedPharmacyId = cached['pharmacy_id'] ?? '';
      final hasCachedIdentity = cached['cloud_enabled'] == 'true' &&
          cachedUserId.isNotEmpty &&
          cachedPharmacyId.isNotEmpty &&
          (user == null || user.id == cachedUserId);

      if (hasCachedIdentity) {
        if (mounted) {
          setState(() {
            pharmacyName = (cached['pharmacy_name'] ?? '').trim().isEmpty
                ? 'Hein ဆေးဆိုင်'
                : cached['pharmacy_name'];
            loading = false;
            error = null;
          });
        }

        // Refresh membership in the background when an auth session is
        // available. A temporary network failure must not block local use.
        if (user != null) {
          unawaited(_refreshCloudMembership(user.id));
        }
        return;
      }

      if (user == null) {
        if (mounted) setState(() => loading = false);
        return;
      }

      // First-time setup or a different signed-in account still requires
      // an online membership check.
      await _refreshCloudMembership(user.id);
    } catch (e) {
      if (mounted && pharmacyName == null) {
        setState(() {
          error = 'Local/Cloud account စစ်ဆေးမရပါ။\n$e';
          loading = false;
        });
      }
    }
  }

  Future<void> _refreshCloudMembership(String userId) async {
    try {
      final rows = await Supabase.instance.client
          .from('pharmacy_members')
          .select('pharmacy_id, role, pharmacies(name)')
          .eq('user_id', userId)
          .eq('active', true)
          .limit(1);

      if (rows.isEmpty) {
        await _clearCloudIdentity();
        if (mounted) {
          setState(() {
            pharmacyName = null;
            loading = false;
          });
        }
        return;
      }

      final row = Map<String, dynamic>.from(rows.first);
      final pharmacy = row['pharmacies'];
      final name = pharmacy is Map
          ? (pharmacy['name']?.toString() ?? 'Hein ဆေးဆိုင်')
          : 'Hein ဆေးဆိုင်';
      final pharmacyId = row['pharmacy_id'].toString();
      await _saveCloudIdentity(
        pharmacyId,
        userId: userId,
        name: name,
      );
      // Each installation keeps its own local UUID; never borrow another
      // phone's first registered device identity from the Cloud.
      final deviceId = await _deviceId();
      final platform = kIsWeb
          ? 'web'
          : defaultTargetPlatform == TargetPlatform.windows
              ? 'windows'
              : 'android';
      await Supabase.instance.client.rpc('register_pharmacy_device', params: {
        'p_pharmacy_id': pharmacyId,
        'p_device_id': deviceId,
        'p_device_label': platform == 'android'
            ? 'Hein Pharmacy Android'
            : platform == 'windows'
                ? 'Hein Pharmacy Windows'
                : 'Hein Pharmacy Web',
        'p_platform': platform,
      });
      unawaited(_runAutoSync());
      if (mounted) {
        setState(() {
          pharmacyName = name;
          loading = false;
          error = null;
        });
      }
    } catch (e) {
      // If a cached identity already opened the app, keep it available.
      // Only show an error when no trusted local identity exists yet.
      if (mounted && pharmacyName == null) {
        setState(() {
          error = 'Cloud account စစ်ဆေးမရပါ။ Internet ချိတ်ဆက်ပြီး ထပ်ကြိုးစားပါ။\n$e';
          loading = false;
        });
      }
    }
  }

  Future<String> _deviceId() async {
    final db = await DatabaseHelper.instance.database;
    final rows = await db.query('sync_state', where: 'key=?', whereArgs: ['device_uuid'], limit: 1);
    if (rows.isNotEmpty && (rows.first['value'] ?? '').toString().isNotEmpty) {
      return rows.first['value'].toString();
    }
    final id = const Uuid().v4();
    await db.insert('sync_state', {
      'key': 'device_uuid', 'value': id,
      'updated_at': DateTime.now().toUtc().toIso8601String(),
    });
    return id;
  }

  Future<void> _saveCloudIdentity(
    String pharmacyId, {
    required String userId,
    required String name,
  }) async {
    final db = await DatabaseHelper.instance.database;
    final now = DateTime.now().toUtc().toIso8601String();
    final values = {
      'pharmacy_id': pharmacyId,
      'cloud_enabled': 'true',
      'cloud_user_id': userId,
      'pharmacy_name': name,
    };
    for (final entry in values.entries) {
      await db.insert(
        'sync_state',
        {'key': entry.key, 'value': entry.value, 'updated_at': now},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
  }

  Future<void> _clearCloudIdentity() async {
    final db = await DatabaseHelper.instance.database;
    await db.delete(
      'sync_state',
      where: 'key IN (?, ?, ?, ?)',
      whereArgs: [
        'pharmacy_id',
        'cloud_enabled',
        'cloud_user_id',
        'pharmacy_name',
      ],
    );
  }

  Future<void> _createPharmacy(String name) async {
    final user = Supabase.instance.client.auth.currentUser;
    if (user == null) throw StateError('အကောင့်ဝင်ရန် လိုအပ်သည်');
    final id = await _deviceId();
    final platform = kIsWeb ? 'web' : defaultTargetPlatform == TargetPlatform.windows ? 'windows' : 'android';
    final result = await Supabase.instance.client.rpc('create_pharmacy_for_current_user', params: {
      'p_name': name.trim(),
      'p_device_id': id,
      'p_device_label': kIsWeb ? 'Hein Pharmacy Web' : 'Hein Pharmacy Android',
      'p_platform': platform,
    });
    await _saveCloudIdentity(
      result.toString(),
      userId: user.id,
      name: name.trim(),
    );
    if (mounted) setState(() { pharmacyName = name.trim(); error = null; });
  }

  @override
  Widget build(BuildContext context) {
    if (needsFreshStart) {
      return _FreshStartResetScreen(
        onCompleted: () async {
          if (mounted) setState(() => needsFreshStart = false);
          await _checkAccount();
        },
      );
    }
    if (loading) return const Scaffold(body: Center(child: CircularProgressIndicator()));
    if (pharmacyName != null) return const PharmacyHome();
    return _AccountScreen(
      error: error,
      onAuthenticated: () async {
        setState(() { loading = true; error = null; });
        await _checkAccount();
      },
      onCreatePharmacy: _createPharmacy,
      onSignOut: _clearCloudIdentity,
    );
  }
}

class _AccountScreen extends StatefulWidget {
  const _AccountScreen({
    required this.error,
    required this.onAuthenticated,
    required this.onCreatePharmacy,
    required this.onSignOut,
  });
  final String? error;
  final Future<void> Function() onAuthenticated;
  final Future<void> Function(String) onCreatePharmacy;
  final Future<void> Function() onSignOut;

  @override
  State<_AccountScreen> createState() => _AccountScreenState();
}

class _AccountScreenState extends State<_AccountScreen> {
  final email = TextEditingController();
  final password = TextEditingController();
  final pharmacy = TextEditingController(text: 'Hein ဆေးဆိုင်');
  bool creatingAccount = false;
  bool busy = false;
  bool needsPharmacy = false;
  String? message;

  @override
  void dispose() {
    email.dispose();
    password.dispose();
    pharmacy.dispose();
    super.dispose();
  }

  Future<void> _authenticate() async {
    setState(() { busy = true; message = null; });
    try {
      final auth = Supabase.instance.client.auth;
      if (creatingAccount) {
        final result = await auth.signUp(email: email.text.trim(), password: password.text);
        if (result.session == null) {
          setState(() => message = 'အီးမေးလ်သို့ အတည်ပြုရန်စာ ပို့ထားနိုင်ပါသည်။ အတည်ပြုပြီး Login ဝင်ပါ။');
        } else {
          await widget.onAuthenticated();
        }
      } else {
        await auth.signInWithPassword(email: email.text.trim(), password: password.text);
        await widget.onAuthenticated();
      }
    } on AuthException catch (e) {
      setState(() => message = e.message);
    } catch (e) {
      setState(() => message = 'အကောင့်ဝင်မရပါ: $e');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _makePharmacy() async {
    setState(() { busy = true; message = null; });
    try {
      await widget.onCreatePharmacy(pharmacy.text);
    } catch (e) {
      setState(() => message = 'ဆေးဆိုင်ဖန်တီးမရပါ။ Supabase SQL migration များကို အရင်တင်ရန် လိုနိုင်သည်.\n$e');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final user = Supabase.instance.client.auth.currentUser;
    final hasUser = user != null;
    return Scaffold(
      appBar: AppBar(title: const Text('Hein ဆေးဆိုင် — Cloud Sync')),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: ListView(
            padding: const EdgeInsets.all(24),
            shrinkWrap: true,
            children: [
              const Icon(Icons.cloud_sync_outlined, size: 64, color: Color(0xFF087F83)),
              const SizedBox(height: 14),
              const Text('ဖုန်းများနှင့် ကွန်ပျူတာ ချိတ်ဆက်ရန်', textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 21, fontWeight: FontWeight.bold)),
              const SizedBox(height: 8),
              const Text('Cloud အကောင့်တစ်ခုဖြင့် ဝင်ပါ။ လက်ရှိဖုန်းထဲရှိ ဆေးစာရင်းကို မဖျက်ပါ။ Cloud သို့ ဒေတာတင်ခြင်းကို သီးခြားအဆင့်အဖြစ် လုပ်ဆောင်မည်။',
                  textAlign: TextAlign.center),
              const SizedBox(height: 24),
              if (!hasUser) ...[
                SegmentedButton<bool>(
                  segments: const [
                    ButtonSegment(value: false, label: Text('Login')),
                    ButtonSegment(value: true, label: Text('အကောင့်ဖွင့်ရန်')),
                  ],
                  selected: {creatingAccount},
                  onSelectionChanged: busy ? null : (v) => setState(() => creatingAccount = v.first),
                ),
                const SizedBox(height: 16),
                TextField(controller: email, keyboardType: TextInputType.emailAddress,
                    decoration: const InputDecoration(labelText: 'Email', border: OutlineInputBorder())),
                const SizedBox(height: 12),
                TextField(controller: password, obscureText: true,
                    decoration: const InputDecoration(labelText: 'Password (အနည်းဆုံး ၆ လုံး)', border: OutlineInputBorder())),
                const SizedBox(height: 16),
                FilledButton(onPressed: busy ? null : _authenticate,
                    child: Text(busy ? 'ခဏစောင့်ပါ...' : creatingAccount ? 'အကောင့်ဖွင့်မည်' : 'Login ဝင်မည်')),
              ] else ...[
                Text('ဝင်ထားသောအကောင့်: ${user.email ?? user.id}', textAlign: TextAlign.center),
                const SizedBox(height: 16),
                TextField(controller: pharmacy, decoration: const InputDecoration(labelText: 'ဆေးဆိုင်အမည်', border: OutlineInputBorder())),
                const SizedBox(height: 12),
                FilledButton(onPressed: busy ? null : _makePharmacy,
                    child: Text(busy ? 'ဖန်တီးနေသည်...' : 'ဆေးဆိုင်နှင့် Device မှတ်ပုံတင်မည်')),
                TextButton(onPressed: busy ? null : () async {
                  await Supabase.instance.client.auth.signOut();
                  await widget.onSignOut();
                  if (mounted) setState(() { message = null; needsPharmacy = false; });
                }, child: const Text('အကောင့်ထွက်ရန်')),
              ],
              if (widget.error != null || message != null) ...[
                const SizedBox(height: 16),
                Text(message ?? widget.error!, style: const TextStyle(color: Colors.red)),
              ],
            ],
          ),
        ),
      ),
    );
  }
}


class _FreshStartResetScreen extends StatefulWidget {
  const _FreshStartResetScreen({required this.onCompleted});
  final Future<void> Function() onCompleted;

  @override
  State<_FreshStartResetScreen> createState() => _FreshStartResetScreenState();
}

class _FreshStartResetScreenState extends State<_FreshStartResetScreen> {
  bool busy = false;
  String? error;

  Future<void> _clearOldLocalData() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Local Data အဟောင်းများ ရှင်းလင်းမည်'),
        content: const Text(
          'ဒီစက်ထဲရှိ ဆေးစာရင်း၊ Stock၊ အဝယ်၊ အရောင်း၊ အသုံးစရိတ်၊ '
          'Supplier၊ Barcode၊ Sync Outbox နှင့် Conflict အဟောင်းများကို အပြီးဖျက်ပါမည်။\\n\\n'
          'Cloud Login၊ Pharmacy ID၊ Device ID နှင့် Local User အကောင့်များကို မဖျက်ပါ။ '
          'ဒီလုပ်ဆောင်ချက်ကို ပြန်ပြင်၍မရပါ။',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('မလုပ်တော့ပါ'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Local Data အဟောင်းများ ဖျက်မည်'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() { busy = true; error = null; });
    try {
      await DatabaseHelper.instance.clearLocalOperationalDataForFreshStart();
      await widget.onCompleted();
    } catch (e) {
      if (mounted) setState(() => error = e.toString());
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('စနစ်အသစ် စတင်ရန်')),
    body: Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.cloud_sync_outlined, size: 64, color: Color(0xFF087F83)),
              const SizedBox(height: 18),
              const Text(
                'Cloud Data အသစ်နှင့် စတင်အသုံးပြုရန်',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 12),
              const Text(
                'ဒီစက်မှာ ယခင်အသုံးပြုခဲ့တဲ့ Local Data နှင့် Sync Outbox များ ကျန်ရှိနေနိုင်ပါတယ်။ '
                'အဟောင်းတွေ Cloud ကို ပြန်မတက်စေရန် Sync ကို ယာယီပိတ်ထားပါတယ်။',
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 16),
              const Card(
                child: Padding(
                  padding: EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('ရှင်းလင်းမည့်အချက်များ', style: TextStyle(fontWeight: FontWeight.bold)),
                      SizedBox(height: 8),
                      Text('• ဆေးစာရင်း၊ Supplier၊ Barcode'),
                      Text('• Stock Batch၊ အဝယ်၊ အရောင်း၊ အသုံးစရိတ်'),
                      Text('• Stock Movement၊ Adjustment၊ Sync Outbox နှင့် Conflict'),
                      SizedBox(height: 10),
                      Text('မဖျက်ဘဲ ထိန်းသိမ်းမည့်အချက်များ', style: TextStyle(fontWeight: FontWeight.bold)),
                      SizedBox(height: 8),
                      Text('• Cloud Login နှင့် Pharmacy ID'),
                      Text('• ဒီစက်၏ Device ID နှင့် Local User အကောင့်'),
                    ],
                  ),
                ),
              ),
              if (error != null) ...[
                const SizedBox(height: 12),
                Text(error!, style: const TextStyle(color: Colors.red)),
              ],
              const SizedBox(height: 18),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: busy ? null : _clearOldLocalData,
                  icon: busy
                      ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.delete_sweep_outlined),
                  label: Text(busy ? 'ရှင်းလင်းနေသည်...' : 'Local Data အဟောင်းများ ရှင်းလင်းပြီး စတင်မည်'),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

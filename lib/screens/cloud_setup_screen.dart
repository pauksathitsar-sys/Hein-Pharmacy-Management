import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';
import 'package:sqflite/sqflite.dart';
import '../database/database_helper.dart';
import '../main.dart';

class CloudSetupGate extends StatefulWidget {
  const CloudSetupGate({super.key});

  @override
  State<CloudSetupGate> createState() => _CloudSetupGateState();
}

class _CloudSetupGateState extends State<CloudSetupGate> {
  bool loading = true;
  String? error;
  String? pharmacyName;

  @override
  void initState() {
    super.initState();
    _checkAccount();
  }

  Future<void> _checkAccount() async {
    try {
      final user = Supabase.instance.client.auth.currentUser;
      if (user == null) {
        if (mounted) setState(() => loading = false);
        return;
      }
      final rows = await Supabase.instance.client
          .from('pharmacy_members')
          .select('pharmacy_id, role, pharmacies(name)')
          .eq('user_id', user.id)
          .eq('active', true)
          .limit(1);
      if (rows.isNotEmpty) {
        final row = Map<String, dynamic>.from(rows.first);
        final pharmacy = row['pharmacies'];
        final name = pharmacy is Map ? pharmacy['name']?.toString() : null;
        await _saveCloudIdentity(row['pharmacy_id'].toString());
        if (mounted) setState(() { pharmacyName = name ?? 'Hein ဆေးဆိုင်'; loading = false; });
      } else if (mounted) {
        setState(() => loading = false);
      }
    } catch (e) {
      if (mounted) setState(() { error = 'Cloud account စစ်ဆေးမရပါ။ Supabase migration များ မတင်ရသေးခြင်း ဖြစ်နိုင်သည်။\n$e'; loading = false; });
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

  Future<void> _saveCloudIdentity(String pharmacyId) async {
    final db = await DatabaseHelper.instance.database;
    final now = DateTime.now().toUtc().toIso8601String();
    for (final entry in {'pharmacy_id': pharmacyId, 'cloud_enabled': 'true'}.entries) {
      await db.insert('sync_state', {'key': entry.key, 'value': entry.value, 'updated_at': now},
          conflictAlgorithm: ConflictAlgorithm.replace);
    }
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
    await _saveCloudIdentity(result.toString());
    if (mounted) setState(() { pharmacyName = name.trim(); error = null; });
  }

  @override
  Widget build(BuildContext context) {
    if (loading) return const Scaffold(body: Center(child: CircularProgressIndicator()));
    if (pharmacyName != null) return const PharmacyHome();
    return _AccountScreen(
      error: error,
      onAuthenticated: () async {
        setState(() { loading = true; error = null; });
        await _checkAccount();
      },
      onCreatePharmacy: _createPharmacy,
    );
  }
}

class _AccountScreen extends StatefulWidget {
  const _AccountScreen({required this.error, required this.onAuthenticated, required this.onCreatePharmacy});
  final String? error;
  final Future<void> Function() onAuthenticated;
  final Future<void> Function(String) onCreatePharmacy;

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
      setState(() => message = 'ဆေးဆိုင်ဖန်တီးမရပါ။ Supabase SQL migration များကို အရင်တင်ရန် လိုနိုင်သည်။\n$e');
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
              const Icon(Icons.cloud_sync_outlined, size: 64, color: Color(0xFF185447)),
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

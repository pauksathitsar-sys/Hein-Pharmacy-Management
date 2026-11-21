import 'dart:typed_data';

import 'package:supabase_flutter/supabase_flutter.dart';

import '../database/database_helper.dart';

class ExcelCloudSyncService {
  static const bucket = 'pharmacy-excel';
  static const templatePath = 'template/master.xlsx';
  static const latestPath = 'latest.xlsx';
  static const xlsxMime =
      'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet';

  Future<String> _pharmacyId() async {
    final user = Supabase.instance.client.auth.currentUser;
    if (user == null) throw Exception('Cloud Login ဝင်ထားရန် လိုအပ်ပါသည်');
    final db = await DatabaseHelper.instance.database;
    final rows = await db.query(
      'sync_state',
      columns: ['key', 'value'],
      where: 'key IN (?, ?, ?)',
      whereArgs: ['pharmacy_id', 'cloud_enabled', 'cloud_user_id'],
    );
    final state = <String, String>{
      for (final row in rows)
        row['key'].toString(): (row['value'] ?? '').toString(),
    };
    if (state['cloud_enabled'] != 'true' ||
        state['pharmacy_id']?.isEmpty != false ||
        state['cloud_user_id'] != user.id) {
      throw Exception('ဒီစက်၏ Cloud ဆေးဆိုင်အကောင့်ကို အရင်ချိတ်ဆက်ပါ');
    }
    return state['pharmacy_id']!;
  }

  Future<void> uploadTemplate(List<int> bytes) async {
    final pharmacyId = await _pharmacyId();
    await Supabase.instance.client.storage.from(bucket).uploadBinary(
      '$pharmacyId/$templatePath',
      Uint8List.fromList(bytes),
      fileOptions: const FileOptions(contentType: xlsxMime, upsert: true),
    );
  }

  Future<void> generate() async {
    final pharmacyId = await _pharmacyId();
    final response = await Supabase.instance.client.functions.invoke(
      'excel-sync',
      body: {'action': 'generate', 'pharmacy_id': pharmacyId},
    );
    if (response.status < 200 || response.status >= 300) {
      throw Exception('Cloud Excel Export မအောင်မြင်ပါ (${response.status})');
    }
    final data = response.data;
    if (data is Map && data['success'] != true) {
      throw Exception(data['error']?.toString() ?? 'Excel ဖိုင်ထုတ်မရပါ');
    }
  }

  Future<List<int>> downloadLatest() async {
    final pharmacyId = await _pharmacyId();
    return Supabase.instance.client.storage
        .from(bucket)
        .download('$pharmacyId/$latestPath');
  }
}

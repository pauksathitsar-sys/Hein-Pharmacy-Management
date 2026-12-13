import 'dart:io';
import 'dart:typed_data';

import 'package:excel_plus/excel_plus.dart';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'package:supabase_flutter/supabase_flutter.dart';

import '../database/database_helper.dart';

class BackupScreen extends StatefulWidget {
  const BackupScreen({super.key});

  @override
  State<BackupScreen> createState() => _BackupScreenState();
}

class _BackupScreenState extends State<BackupScreen> {
  bool busy = false;

  Future<void> exportBackup() async {
    if (busy) return;
    setState(() => busy = true);
    try {
      final file = await DatabaseHelper.instance.createBackup();
      final bytes = await file.readAsBytes();
      final stamp = DateTime.now().toIso8601String().substring(0, 10);
      final saved = await FilePicker.platform.saveFile(
        dialogTitle: 'ဆေးဆိုင် Backup သိမ်းရန်',
        fileName: 'Hein_Pharmacy_Backup_$stamp.json',
        bytes: bytes,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(saved == null
            ? 'Backup ဖိုင်ကို App အတွင်း သိမ်းထားပြီးပါပြီ'
            : 'Backup ဖိုင် ထုတ်ယူပြီးပါပြီ'),
      ));
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Backup မအောင်မြင်ပါ: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> exportAllDataToExcel() async {
    if (busy) return;
    setState(() => busy = true);
    try {
      final db = await DatabaseHelper.instance.database;
      // Shareable workbook: business records only, never login credentials
      // or internal synchronization queues.
      const exports = <String, String>{
        'products': 'ဆေးစာရင်း',
        'batches': 'Stock Batch',
        'suppliers': 'Supplier',
        'product_barcodes': 'Barcode များ',
        'purchase_headers': 'အဝယ်ခေါင်းစဉ်',
        'purchase_items': 'အဝယ်အသေးစိတ်',
        'sales': 'အရောင်းခေါင်းစဉ်',
        'sale_items': 'အရောင်းအသေးစိတ်',
        'stock_movements': 'Stock လှုပ်ရှားမှု',
        'stock_adjustments': 'Stock ချိန်ညှိမှု',
        'expenses': 'အသုံးစရိတ်',
      };
      final workbook = Excel.createExcel();
      workbook.delete('Sheet1');
      for (final entry in exports.entries) {
        final exists = await db.rawQuery(
          "SELECT name FROM sqlite_master WHERE type='table' AND name=?",
          [entry.key],
        );
        if (exists.isEmpty) continue;
        final rows = await db.query(entry.key);
        final sheet = workbook[entry.value];
        final columns = await db.rawQuery('PRAGMA table_info(${entry.key})');
        final names = columns.map((c) => c['name'].toString()).toList();
        sheet.appendRow(names.map((name) => TextCellValue(name)).toList());
        for (final row in rows) {
          sheet.appendRow(names.map((name) {
            final value = row[name];
            if (value == null) return TextCellValue('');
            if (value is bool) return BoolCellValue(value);
            if (value is int) return IntCellValue(value);
            if (value is num) return DoubleCellValue(value.toDouble());
            return TextCellValue(value.toString());
          }).toList());
        }
      }
      final bytes = workbook.encode();
      if (bytes == null) throw Exception('Excel ဖိုင်ဖန်တီးမရပါ');
      final stamp = DateTime.now().toIso8601String().substring(0, 10);
      final saved = await FilePicker.platform.saveFile(
        dialogTitle: 'ဆေးဆိုင် Data အားလုံးကို Excel သိမ်းရန်',
        fileName: 'Hein_Pharmacy_All_Data_$stamp.xlsx',
        bytes: Uint8List.fromList(bytes),
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(saved == null
            ? 'Excel ထုတ်ယူခြင်း ပယ်ဖျက်လိုက်သည်'
            : 'Data အားလုံးပါဝင်သော Excel ဖိုင် သိမ်းပြီးပါပြီ'),
      ));
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Excel ထုတ်ယူမရပါ: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> exportCloudToMasterTemplateExcel() async {
    if (busy) return;
    setState(() => busy = true);
    try {
      final db = await DatabaseHelper.instance.database;
      final stateRows = await db.query(
        'sync_state',
        columns: ['value'],
        where: 'key = ?',
        whereArgs: ['pharmacy_id'],
        limit: 1,
      );
      final pharmacyId = stateRows.isNotEmpty
          ? (stateRows.first['value'] ?? '').toString().trim()
          : '';
      if (pharmacyId.isEmpty) {
        throw Exception('Cloud ဆေးဆိုင်ကို ဒီဖုန်းမှာ ချိတ်ဆက်ထားခြင်း မရှိပါ');
      }
      final client = Supabase.instance.client;
      if (client.auth.currentSession == null) {
        throw Exception('Cloud Login ဝင်ပြီးမှ Excel ထုတ်ယူပါ');
      }

      final response = await client.functions.invoke(
        'excel-sync',
        body: {'action': 'generate', 'pharmacy_id': pharmacyId},
      );
      final data = response.data;
      if (response.status < 200 || response.status >= 300 ||
          data is! Map || data['success'] != true) {
        final message = data is Map
            ? (data['error'] ?? 'Cloud Excel ဖန်တီးမရပါ').toString()
            : 'Cloud Excel ဖန်တီးမရပါ';
        throw Exception(message);
      }
      final storagePath = (data['path'] ?? '').toString();
      if (storagePath.isEmpty) {
        throw Exception('Cloud မှ Excel ဖိုင်လမ်းကြောင်း မရရှိပါ');
      }

      final bytes = await client.storage
          .from('pharmacy-excel')
          .download(storagePath);
      final stamp = DateTime.now().toIso8601String().substring(0, 10);
      final saved = await FilePicker.platform.saveFile(
        dialogTitle: 'Cloud Data ကို မူရင်း Excel Template အတိုင်း သိမ်းရန်',
        fileName: 'Hein_Pharmacy_Cloud_Template_$stamp.xlsx',
        bytes: bytes,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        duration: const Duration(seconds: 7),
        content: Text(saved == null
            ? 'Excel ဖိုင် သိမ်းခြင်း ပယ်ဖျက်လိုက်သည်'
            : 'Cloud Data ကို မူရင်း Excel Template အတိုင်း ထုတ်ယူပြီးပါပြီ'),
      ));
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            duration: const Duration(seconds: 9),
            content: Text('Cloud Excel ထုတ်ယူမရပါ: $e'),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> restoreBackup() async {
    if (busy) return;
    final picked = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['json'],
      withData: true,
    );
    if (picked == null || picked.files.single.bytes == null || !mounted) return;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Backup ပြန်ထည့်မည်လား'),
        content: const Text(
          'လက်ရှိဆေးစာရင်းနှင့် အရောင်း/အဝယ်မှတ်တမ်းများကို ရွေးထားသော Backup ဖြင့် အစားထိုးပါမည်။ '
          'အရင်ဒေတာကို Safety Backup အဖြစ် အလိုအလျောက် သိမ်းထားမည်။ '
          'မှန်ကန်သော Backup ဖိုင်ဖြစ်ကြောင်း သေချာပါသလား။',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('မလုပ်တော့ပါ'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Restore လုပ်မည်'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => busy = true);
    File? tempFile;
    try {
      final tempDir = await getTemporaryDirectory();
      tempFile = File(p.join(
        tempDir.path,
        'hein-restore-${DateTime.now().microsecondsSinceEpoch}.json',
      ));
      await tempFile.writeAsBytes(picked.files.single.bytes!, flush: true);
      final safetyBackup =
          await DatabaseHelper.instance.restoreBackup(tempFile);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        duration: const Duration(seconds: 8),
        content: Text('Restore အောင်မြင်ပါပြီ။ မူလဒေတာ Safety Backup: ${p.basename(safetyBackup.path)}'),
      ));
      Navigator.pop(context, true);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Restore မအောင်မြင်ပါ။ လက်ရှိဒေတာကို မပြောင်းထားပါ: $e')),
        );
      }
    } finally {
      if (tempFile != null && await tempFile.exists()) {
        await tempFile.delete();
      }
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Backup / Restore')),
        body: ListView(
          padding: const EdgeInsets.all(20),
          children: [
            const Icon(Icons.backup_outlined, size: 58, color: Color(0xFF087F83)),
            const SizedBox(height: 12),
            const Text(
              'ဆေးဆိုင်ဒေတာ လုံခြုံရေး',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 21, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 8),
            const Text(
              'ဆေးစာရင်း၊ Stock Batch၊ Stock ချိန်ညှိမှုမှတ်တမ်း၊ Supplier၊ အရောင်း/အဝယ်၊ အသုံးစရိတ်နှင့် Sync မှတ်တမ်းများကို JSON Backup အဖြစ် သိမ်းနိုင်ပါသည်။',
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 24),
            Card(
              child: ListTile(
                leading: const Icon(Icons.file_download_outlined),
                title: const Text('Backup ထုတ်ယူရန်'),
                subtitle: const Text('ဖိုင်ကို ဖုန်း သို့မဟုတ် အခြားနေရာတွင် သိမ်းပါ'),
                trailing: const Icon(Icons.chevron_right),
                onTap: busy ? null : exportBackup,
              ),
            ),
            Card(
              child: ListTile(
                leading: const Icon(Icons.table_view_outlined),
                title: const Text('Data အားလုံးကို Excel ထုတ်ယူရန်'),
                subtitle: const Text('ဆေးစာရင်း၊ Supplier၊ အဝယ်/အရောင်း၊ Stock၊ အသုံးစရိတ် စသည်တို့ကို Sheet ခွဲ၍ .xlsx ဖိုင်တစ်ခုတည်းတွင် သိမ်းပါ'),
                trailing: const Icon(Icons.chevron_right),
                onTap: busy ? null : exportAllDataToExcel,
              ),
            ),
            Card(
              child: ListTile(
                leading: const Icon(Icons.cloud_download_outlined),
                title: const Text('Cloud မှ မူရင်း Excel Template အတိုင်း ထုတ်ယူရန်'),
                subtitle: const Text('Cloud Data များကို မူရင်း Excel Template ထဲသို့ ပြန်ထည့်ပြီး .xlsx ဖိုင်အဖြစ် သိမ်းပါ'),
                trailing: const Icon(Icons.chevron_right),
                onTap: busy ? null : exportCloudToMasterTemplateExcel,
              ),
            ),
            Card(
              child: ListTile(
                leading: const Icon(Icons.restore_page_outlined),
                title: const Text('Backup ပြန်ထည့်ရန်'),
                subtitle: const Text('JSON Backup ဖိုင်မှ ဒေတာပြန်ယူပါ'),
                trailing: const Icon(Icons.chevron_right),
                onTap: busy ? null : restoreBackup,
              ),
            ),
            if (busy) ...[
              const SizedBox(height: 20),
              const Center(child: CircularProgressIndicator()),
              const SizedBox(height: 8),
              const Text('လုပ်ဆောင်နေပါသည်…', textAlign: TextAlign.center),
            ],
            const SizedBox(height: 18),
            Text(
              'သတိပြုရန်: Restore လုပ်ခြင်းသည် လက်ရှိဒေတာကို Backup ထဲရှိ ဒေတာဖြင့် အစားထိုးမည်။ မသေချာပါက Restore မလုပ်ပါနှင့်။',
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ],
        ),
      );
}

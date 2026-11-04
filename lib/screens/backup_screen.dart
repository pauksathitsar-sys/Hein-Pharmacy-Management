import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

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
            const Icon(Icons.backup_outlined, size: 58, color: Color(0xFF28594F)),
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
            const Text(
              'သတိပြုရန်: Restore လုပ်ခြင်းသည် လက်ရှိဒေတာကို Backup ထဲရှိ ဒေတာဖြင့် အစားထိုးမည်။ မသေချာပါက Restore မလုပ်ပါနှင့်။',
              style: TextStyle(color: Colors.redAccent),
            ),
          ],
        ),
      );
}

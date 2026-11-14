import 'package:flutter/material.dart';
import '../services/test_data_cleanup_service.dart';

class TestDataCleanupScreen extends StatefulWidget {
  const TestDataCleanupScreen({super.key});
  @override
  State<TestDataCleanupScreen> createState() => _TestDataCleanupScreenState();
}

class _TestDataCleanupScreenState extends State<TestDataCleanupScreen> {
  Map<String, dynamic>? preview;
  bool loading = false;
  bool completed = false;
  String? backupPath;\n  String? cloudBackupPath;

  static const labels = <String, String>{
    'sales': 'အရောင်းစာရင်း', 'sale_items': 'အရောင်းအသေးစိတ်',
    'purchase_headers': 'အဝယ်စာရင်း', 'purchase_items': 'အဝယ်အသေးစိတ်',
    'expenses': 'အသုံးစရိတ်', 'stock_movements': 'Stock လှုပ်ရှားမှု',
    'stock_adjustments': 'Stock ချိန်ညှိမှတ်တမ်း', 'batches': 'Stock Batch',
  };

  @override
  void initState() {
    super.initState();
    loadPreview();
  }

  Future<void> loadPreview() async {
    setState(() => loading = true);
    try {
      final value = await TestDataCleanupService.instance.preview();
      if (mounted) setState(() => preview = value);
    } catch (e) {
      if (mounted) _message('စစ်ဆေးမရပါ: $e');
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  void _message(String value) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(value), duration: const Duration(seconds: 5)));
  }

  Future<void> runCleanup() async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Test Data အားလုံး ရှင်းလင်းမည်'),
        content: const Text(
          'Local နှင့် Cloud နှစ်ဖက်လုံးမှ အရောင်း၊ အဝယ်၊ Stock Batch၊ '
          'Stock Movement၊ Stock Adjustment နှင့် အသုံးစရိတ်များကို ဖျက်ပါမည်။\n\n'
          'ဆေး Master၊ Barcode၊ Supplier စာရင်းများကို မဖျက်ပါ။ '
          'Backup အရင်ယူပါမည်။ ဤလုပ်ဆောင်ချက်ကို ပြန်ဖျက်၍မရပါ။ '
          'သေချာစစ်ဆေးပြီးမှ ဆက်လုပ်ပါ။'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false),
            child: const Text('မလုပ်တော့ပါ')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true),
            child: const Text('အတည်ပြု၍ ဆက်လုပ်မည်')),
        ],
      ),
    );
    if (confirm != true) return;
    setState(() => loading = true);
    try {
      final result = await TestDataCleanupService.instance.backupAndClear();
      backupPath = result['backup_path']?.toString();\n      cloudBackupPath = result['cloud_backup_path']?.toString();
      completed = true;
      if (mounted) {
        setState(() {});
        _message('Local နှင့် Cloud ရှင်းလင်းမှု အောင်မြင်ပါသည်။ Backup နှစ်ဖိုင် သိမ်းဆည်းပြီးပါပြီ။');
      }
    } catch (e) {
      if (mounted) _message('ရှင်းလင်းမှု မပြီးမြောက်ပါ: $e');
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  Widget _countSection(String title, Map<String, dynamic> values) {
    return Card(child: Padding(
      padding: const EdgeInsets.all(12),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(title, style: const TextStyle(fontWeight: FontWeight.bold)),
        const SizedBox(height: 8),
        ...labels.entries.map((entry) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 3),
          child: Row(children: [
            Expanded(child: Text(entry.value)),
            Text('${values[entry.key] ?? 0}',
              style: const TextStyle(fontWeight: FontWeight.w600)),
          ]),
        )),
      ]),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final value = preview;
    final local = Map<String, dynamic>.from(value?['local'] as Map? ?? {});
    final cloud = Map<String, dynamic>.from(value?['cloud'] as Map? ?? {});
    final can = value?['can_cleanup'] == true;
    return Scaffold(
      appBar: AppBar(title: const Text('Test Data ရှင်းလင်းခြင်း'),
        actions: [IconButton(onPressed: loading ? null : loadPreview,
          icon: const Icon(Icons.refresh))]),
      body: loading
        ? const Center(child: CircularProgressIndicator())
        : ListView(padding: const EdgeInsets.all(16), children: [
          const Text('မရှင်းလင်းခင် Local နှင့် Cloud စာရင်းကို နှိုင်းယှဉ်စစ်ဆေးပါ။',
            style: TextStyle(fontSize: 15)),
          const SizedBox(height: 10),
          if (value != null) ...[
            _countSection('ဒီဖုန်း Local စာရင်း', local),
            _countSection('Supabase Cloud စာရင်း', cloud),
            Card(child: Padding(padding: const EdgeInsets.all(12),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('မပို့ရသေးသော Sync: ${value['outbox_pending'] ?? 0}'),
                Text('Sync Conflict: ${value['outbox_conflicts'] ?? 0}'),
                Text('လစဉ်စာရင်းပိတ်ထားမှု: ${value['monthly_closings'] ?? 0}'),
              ]))),
            const Card(child: Padding(padding: EdgeInsets.all(12),
              child: Text('မဖျက်မည့်အချက်အလက်များ: ဆေး Master၊ Barcode၊ Supplier၊ '
                'ဆိုင်အဖွဲ့ဝင်နှင့် Sync Audit မှတ်တမ်းများ',
                style: TextStyle(fontWeight: FontWeight.w600)))),
            if (!can) const Card(color: Color(0xFFFFF0D9),
              child: Padding(padding: EdgeInsets.all(12),
                child: Text('ရှင်းလင်းမှုကို ယာယီပိတ်ထားသည်။ Sync မပြီးသေးသောစာရင်း၊ '
                  'Conflict သို့မဟုတ် လစဉ်စာရင်းပိတ်မှတ်တမ်းကို အရင်စစ်ဆေးပါ။'))),
            if (completed) const ListTile(
              leading: Icon(Icons.check_circle, color: Colors.green),
              title: Text('ရှင်းလင်းမှု ပြီးပါပြီ')),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: can && !completed ? runCleanup : null,
              icon: const Icon(Icons.delete_sweep),
              label: const Text('Backup ယူပြီး Local + Cloud ရှင်းလင်းမည်')),
            const SizedBox(height: 8),
            OutlinedButton(onPressed: loadPreview,
              child: const Text('စာရင်း ပြန်စစ်မည်')),
            if (backupPath != null) SelectableText('Local Backup: $backupPath'),\n            if (cloudBackupPath != null) SelectableText('Cloud Backup: $cloudBackupPath'),
          ] else const Text('Preview ကို မရရှိသေးပါ။'),
        ]),
    );
  }
}

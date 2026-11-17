import 'package:flutter/material.dart';
import '../services/cloud_mismatch_repair_service.dart';

class CloudMismatchRepairScreen extends StatefulWidget {
  final String? initialTable;
  const CloudMismatchRepairScreen({super.key, this.initialTable});
  @override
  State<CloudMismatchRepairScreen> createState() => _CloudMismatchRepairScreenState();
}

class _CloudMismatchRepairScreenState extends State<CloudMismatchRepairScreen> {
  late String table;
  String kind = 'local_only';
  bool loading = false;
  String? error;
  List<Map<String, dynamic>> rows = [];

  @override
  void initState() { super.initState(); table = CloudMismatchRepairService.tables.contains(widget.initialTable) ? widget.initialTable! : CloudMismatchRepairService.tables.first; _load(); }

  Future<void> _load() async {
    setState(() { loading = true; error = null; });
    try {
      final result = await CloudMismatchRepairService.instance.mismatchRows(table, kind);
      if (mounted) setState(() { rows = result; loading = false; });
    } catch (e) {
      if (mounted) setState(() { error = e.toString(); loading = false; rows = []; });
    }
  }

  String _summary(Map<String, dynamic> row) {
    const preferred = ['name', 'supplier', 'receipt_number', 'category',
      'description', 'barcode', 'kind', 'reason', 'created_at', 'expiry_date'];
    final parts = <String>[];
    for (final key in preferred) {
      final value = row[key];
      if (value != null && value.toString().trim().isNotEmpty) {
        parts.add('$key: $value');
      }
      if (parts.length == 3) break;
    }
    if (kind == 'field_mismatch') {
      final diffs = row['_diff_fields'] as Map? ?? {};
      final details = diffs.entries.map((e) =>
        '${e.key}: Local=${e.value['local']} / Cloud=${e.value['cloud']}').join(' • ');
      return '${parts.isEmpty ? 'ID: ${row['id']}' : parts.join(' • ')} — $details';
    }
    return parts.isEmpty ? 'ID: ${row['id']}' : parts.join(' • ');
  }

  Future<void> _delete(Map<String, dynamic> row) async {
    if (kind == 'field_mismatch') return;
    final isCloud = kind == 'cloud_only';
    Map<String, int> dependencies = {};
    if (!isCloud) {
      try {
        dependencies = await CloudMismatchRepairService.instance.localDependencies(
          table, (row['id'] as num).toInt());
      } catch (_) {}
    }
    final dependencyText = dependencies.entries
        .where((e) => e.value > 0)
        .map((e) => '${e.key}: ${e.value}')
        .join(' • ');
    final title = isCloud ? 'Cloud မှတ်တမ်းဖျက်မည်' : 'ဒီဖုန်းမှတ်တမ်းဖျက်မည်';
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text('${CloudMismatchRepairService.labels[table] ?? table}\n${_summary(row)}\n\n'
          '${isCloud ? 'Cloud မှာသာရှိသော ဒီမှတ်တမ်းတစ်ခုတည်း' : 'ဒီဖုန်း Local မှာရှိသော ဒီမှတ်တမ်းတစ်ခုတည်း'} ကိုသာ ဖျက်ပါမည်။ '
          '${dependencyText.isEmpty ? 'ဆက်စပ်မှတ်တမ်း မတွေ့ပါ။' : 'ဆက်စပ်စာရင်း — $dependencyText'}\\n'
          '${table == 'products' ? 'ဆေးကိုဖျက်ရာတွင် အရောင်း/Stock History သို့မဟုတ် လက်ကျန်ရှိပါက ဖျက်ခြင်းကို တားမြစ်ပါမည်။ အရောင်းမှတ်တမ်းကို မဖျက်ပါ။' : table == 'purchase_headers' ? 'အဝယ်အသေးစိတ်နှင့် လက်ကျန်မရှိ၊ အရောင်း/Stock movement မချိတ်ထားသော Batch များကိုသာ အတူဖယ်ရှားပါမည်။' : 'ဆက်စပ်မှတ်တမ်း မလုံခြုံပါက ဖျက်ခြင်းကို တားမြစ်ပါမည်။'} '
          'ပြန်မရနိုင်သောလုပ်ဆောင်ချက်ဖြစ်သည်။'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('မလုပ်တော့ပါ')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true),
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            child: const Text('ဒီတစ်ခုကို ဖျက်မည်')),
        ],
      ),
    );
    if (confirm != true) return;
    setState(() => loading = true);
    try {
      if (isCloud) {
        await CloudMismatchRepairService.instance.deleteCloud(table, row['id'].toString());
      } else {
        await CloudMismatchRepairService.instance.deleteLocal(
          table, (row['id'] as num).toInt(),
          cloudUuid: (row['cloud_uuid'] ?? '').toString());
      }
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('ရွေးချယ်ထားသော မှတ်တမ်းတစ်ခုကို ဖျက်ပြီးပါပြီ')));
      await _load();
    } catch (e) {
      if (mounted) {
        setState(() { loading = false; error = e.toString(); });
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('မဖျက်နိုင်ပါ: $e')));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Data မကိုက်ညီမှု ပြင်ဆင်ရန်'),
        actions: [IconButton(onPressed: loading ? null : _load, icon: const Icon(Icons.refresh))]),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        const Text('Table တစ်ခုနှင့် မကိုက်ညီမှုအမျိုးအစားကို ရွေးပြီး မှတ်တမ်းတစ်ခုချင်းစီကို အသေးစိတ်စစ်ဆေးပါ။ ဖျက်ခြင်းမပြုမီ အတည်ပြုချက်တောင်းပါမည်။'),
        const SizedBox(height: 12),
        DropdownButtonFormField<String>(
          value: table,
          isExpanded: true,
          decoration: const InputDecoration(labelText: 'စာရင်းအမျိုးအစား', border: OutlineInputBorder()),
          items: CloudMismatchRepairService.tables.map((t) => DropdownMenuItem(
            value: t, child: Text(CloudMismatchRepairService.labels[t] ?? t))).toList(),
          onChanged: loading ? null : (v) { if (v != null) setState(() => table = v); _load(); },
        ),
        const SizedBox(height: 12),
        SegmentedButton<String>(
          segments: const [
            ButtonSegment(value: 'local_only', label: Text('Local သာ')),
            ButtonSegment(value: 'cloud_only', label: Text('Cloud သာ')),
            ButtonSegment(value: 'missing_uuid', label: Text('UUID မရှိ')),
            ButtonSegment(value: 'field_mismatch', label: Text('အချက်အလက်မတူ')),
          ],
          selected: {kind},
          onSelectionChanged: loading ? null : (v) { setState(() => kind = v.first); _load(); },
        ),
        const SizedBox(height: 12),
        if (error != null) Card(color: Colors.red.shade50, child: Padding(
          padding: const EdgeInsets.all(12), child: Text(error!))),
        if (loading) const Center(child: Padding(
          padding: EdgeInsets.all(24), child: CircularProgressIndicator())),
        if (!loading && rows.isEmpty) const Card(child: Padding(
          padding: EdgeInsets.all(16), child: Text('ဒီအမျိုးအစားတွင် မကိုက်ညီသောမှတ်တမ်း မရှိပါ။'))),
        if (!loading) ...rows.map((row) => Card(
          child: ListTile(
            leading: Icon(kind == 'cloud_only' ? Icons.cloud_outlined : Icons.phone_android),
            title: Text(_summary(row), maxLines: 2, overflow: TextOverflow.ellipsis),
            subtitle: Text('ID: ${row['id']} • UUID: ${(row['cloud_uuid'] ?? row['id'] ?? '').toString()}'),
            isThreeLine: false,
            trailing: kind == 'field_mismatch'
                ? const Icon(Icons.compare_arrows, color: Colors.orange)
                : IconButton(
                    tooltip: 'ဒီမှတ်တမ်းကို ဖျက်ရန်',
                    onPressed: () => _delete(row),
                    icon: const Icon(Icons.delete_outline, color: Colors.red),
                  ),
          ),
        )),
      ]),
    );
  }
}

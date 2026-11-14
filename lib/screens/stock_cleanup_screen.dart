import 'package:flutter/material.dart';
import '../database/database_helper.dart';

/// Safe stock cleanup for mistaken/imported batches and missing suppliers.
class StockCleanupScreen extends StatefulWidget {
  const StockCleanupScreen({super.key});
  @override
  State<StockCleanupScreen> createState() => _StockCleanupScreenState();
}

class _StockCleanupScreenState extends State<StockCleanupScreen> {
  final search = TextEditingController();
  bool missingSupplierOnly = false;
  bool busy = false;
  List<Map<String, Object?>> rows = [];

  @override
  void initState() {
    super.initState();
    load();
  }

  @override
  void dispose() {
    search.dispose();
    super.dispose();
  }

  Future<void> load() async {
    try {
      final result = await DatabaseHelper.instance.stockBatchesForCleanup(
        search.text.trim(),
        missingSupplierOnly: missingSupplierOnly,
      );
      if (mounted) setState(() => rows = result);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('စာရင်းဖတ်မရပါ: $e')),
        );
      }
    }
  }

  int number(Object? value) => (value as num?)?.toInt() ?? 0;

  Future<void> removeBatch(Map<String, Object?> row) async {
    final refs = number(row['purchase_refs']) +
        number(row['sale_refs']) + number(row['movement_refs']);
    final allowed = refs == 0;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Batch ဖယ်ရှားရန် အတည်ပြုပါ'),
        content: Text(
          '${row['product_name']}\n'
          'Supplier: ${(row['supplier'] ?? '').toString().trim().isEmpty ? 'မရှိ' : row['supplier']}\n'
          'လက်ကျန်: ${row['qty']}\n\n'
          '${allowed ? 'ဒီ Batch မှာ အဝယ်/အရောင်းမှတ်တမ်း မရှိပါ။ ဖျက်ထားသည့်အဖြစ် မှတ်တမ်းတင်ပြီး Sync လုပ်မည်။' : 'ဒီ Batch ကို Transaction မှတ်တမ်းများက အသုံးပြုထားသောကြောင့် တိုက်ရိုက်ဖျက်၍မရပါ။'}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('မလုပ်တော့ပါ'),
          ),
          FilledButton(
            onPressed: allowed ? () => Navigator.pop(dialogContext, true) : null,
            child: const Text('ဖယ်ရှားမည်'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    setState(() => busy = true);
    try {
      await DatabaseHelper.instance.softDeleteUnreferencedBatch(
        number(row['batch_id']),
      );
      await load();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Batch ကို ဖယ်ရှားပြီး Sync စာရင်းထဲ ထည့်ပြီးပါပြီ')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('ဖယ်ရှားမရပါ: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Stock ရှင်းလင်းခြင်း')),
    body: Column(children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
        child: TextField(
          controller: search,
          decoration: const InputDecoration(
            labelText: 'ဆေးအမည် / Supplier / Barcode / Batch ID',
            prefixIcon: Icon(Icons.search),
            border: OutlineInputBorder(),
          ),
          onChanged: (_) => load(),
        ),
      ),
      SwitchListTile(
        title: const Text('Supplier အမည်မပါသော Stock သာပြရန်'),
        value: missingSupplierOnly,
        onChanged: busy ? null : (value) {
          setState(() => missingSupplierOnly = value);
          load();
        },
      ),
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
        child: Align(
          alignment: Alignment.centerLeft,
          child: Text('တွေ့ရှိသော Batch: ${rows.length} ခု'),
        ),
      ),
      Expanded(
        child: busy
            ? const Center(child: CircularProgressIndicator())
            : rows.isEmpty
                ? const Center(child: Text('ကိုက်ညီသော Stock မတွေ့ပါ'))
                : ListView.separated(
                    itemCount: rows.length,
                    separatorBuilder: (_, __) => const Divider(height: 1),
                    itemBuilder: (context, index) {
                      final row = rows[index];
                      final supplier = (row['supplier'] ?? '').toString().trim();
                      final refs = number(row['purchase_refs']) +
                          number(row['sale_refs']) + number(row['movement_refs']);
                      return ListTile(
                        title: Text('${row['product_name']}'),
                        subtitle: Text(
                          'Supplier: ${supplier.isEmpty ? 'မပါ' : supplier}\n'
                          'Batch #${row['batch_id']} · Qty: ${row['qty']} · '
                          'Expiry: ${row['expiry_date'] ?? '-'}\n'
                          'ချိတ်ဆက်မှတ်တမ်း: $refs',
                        ),
                        isThreeLine: true,
                        trailing: IconButton(
                          tooltip: refs == 0 ? 'Batch ဖယ်ရှားရန်' : 'မှတ်တမ်းရှိ၍ ဖျက်မရပါ',
                          icon: Icon(
                            Icons.delete_outline,
                            color: refs == 0 ? Theme.of(context).colorScheme.error : Colors.grey,
                          ),
                          onPressed: busy ? null : () => removeBatch(row),
                        ),
                      );
                    },
                  ),
      ),
    ]),
  );
}

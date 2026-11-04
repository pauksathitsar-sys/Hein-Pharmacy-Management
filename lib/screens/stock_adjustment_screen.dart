import 'package:flutter/material.dart';
import '../database/database_helper.dart';

class StockAdjustmentScreen extends StatefulWidget {
  const StockAdjustmentScreen({super.key});
  @override
  State<StockAdjustmentScreen> createState() => _StockAdjustmentScreenState();
}

class _StockAdjustmentScreenState extends State<StockAdjustmentScreen> {
  final search = TextEditingController();
  final counted = TextEditingController();
  final reason = TextEditingController();
  List<Map<String, Object?>> products = [];
  Map<String, Object?>? selected;
  bool busy = false;

  Future<void> load() async {
    final rows = await DatabaseHelper.instance.products(search.text.trim());
    if (mounted) setState(() => products = rows);
  }

  @override
  void initState() { super.initState(); load(); }
  @override
  void dispose() { search.dispose(); counted.dispose(); reason.dispose(); super.dispose(); }

  double get currentQty => (selected?['qty'] as num?)?.toDouble() ?? 0;
  double? get difference {
    final value = double.tryParse(counted.text.trim());
    return value == null ? null : value - currentQty;
  }

  Future<void> save() async {
    if (selected == null) return;
    final actual = double.tryParse(counted.text.trim());
    if (actual == null || actual < 0 || reason.text.trim().isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('အမှန်တကယ်လက်ကျန်နှင့် အကြောင်းရင်း ဖြည့်ပါ')));
      return;
    }
    final ok = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(
      title: const Text('Stock ချိန်ညှိမှု အတည်ပြုရန်'),
      content: Text('လက်ရှိ: $currentQty ခု\nအမှန်တကယ်: $actual ခု\nပြောင်းလဲမှု: ${(actual-currentQty).toStringAsFixed(2)} ခု\n\nမှတ်တမ်းအဖြစ် သိမ်းမည်။'),
      actions: [TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('မလုပ်တော့ပါ')), FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('အတည်ပြုသိမ်းမည်'))],
    ));
    if (ok != true) return;
    setState(() => busy = true);
    try {
      final result = await DatabaseHelper.instance.adjustStock(productId: selected!['id'] as int, countedQty: actual, reason: reason.text);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Stock ချိန်ညှိပြီးပါပြီ။ ပြောင်းလဲမှု: ${result['difference']} ခု')));
      Navigator.pop(context, true);
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('မအောင်မြင်ပါ: $e')));
    } finally { if (mounted) setState(() => busy = false); }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Stock စာရင်းချိန်ညှိခြင်း')),
    body: ListView(padding: const EdgeInsets.all(16), children: [
      const Text('ဆေးကိုရွေးပြီး လက်တွေ့ရေတွက်ထားသော အရေအတွက်ကို ထည့်ပါ။ မူလ Stock နှင့် ကွာခြားချက်ကို မှတ်တမ်းတင်ထားမည်။'),
      const SizedBox(height: 12),
      TextField(controller: search, decoration: const InputDecoration(labelText: 'ဆေးအမည်ရှာရန်', prefixIcon: Icon(Icons.search), border: OutlineInputBorder()), onChanged: (_) => load()),
      const SizedBox(height: 8),
      if (selected == null) ...products.take(30).map((p) => ListTile(
        title: Text('${p['name']}'), subtitle: Text('လက်ရှိလက်ကျန်: ${p['qty']} ခု'),
        trailing: const Icon(Icons.chevron_right), onTap: () => setState(() { selected = p; counted.text = '${p['qty']}'; }),
      )) else ...[
        Card(child: ListTile(title: Text('${selected!['name']}'), subtitle: Text('App လက်ကျန်: $currentQty ခု'), trailing: TextButton(onPressed: () => setState(() { selected = null; counted.clear(); }), child: const Text('ပြောင်းရွေးမည်')))),
        TextField(controller: counted, keyboardType: const TextInputType.numberWithOptions(decimal: true), decoration: const InputDecoration(labelText: 'လက်တွေ့ရေတွက်ထားသော အရေအတွက်', border: OutlineInputBorder()), onChanged: (_) => setState(() {})),
        const SizedBox(height: 10),
        Text('ကွာခြားချက်: ${difference?.toStringAsFixed(2) ?? '-'} ခု'),
        const SizedBox(height: 10),
        TextField(controller: reason, maxLines: 2, decoration: const InputDecoration(labelText: 'ချိန်ညှိရသည့်အကြောင်းရင်း *', hintText: 'ဥပမာ - လက်တွေ့ရေတွက်ရာတွင် ၂ ခု လျော့နေသည်', border: OutlineInputBorder())),
        const SizedBox(height: 16),
        FilledButton.icon(onPressed: busy ? null : save, icon: const Icon(Icons.save), label: const Text('Stock ချိန်ညှိပြီး သိမ်းမည်')),
      ],
      const Divider(height: 28),
      const Text('နောက်ဆုံး Stock ချိန်ညှိမှုမှတ်တမ်း', style: TextStyle(fontWeight: FontWeight.bold)),
      FutureBuilder<List<Map<String, Object?>>>(future: DatabaseHelper.instance.stockAdjustmentHistory(), builder: (context, snap) {
        if (!snap.hasData) return const LinearProgressIndicator();
        if (snap.data!.isEmpty) return const Text('မှတ်တမ်းမရှိသေးပါ');
        return Column(children: snap.data!.take(20).map((r) => ListTile(
          dense: true, title: Text('${r['product_name']}'),
          subtitle: Text('${r['system_qty']} → ${r['counted_qty']} ခု | ${r['reason']}'),
          trailing: Text('${r['created_at']}'),
        )).toList());
      }),
    ]),
  );
}

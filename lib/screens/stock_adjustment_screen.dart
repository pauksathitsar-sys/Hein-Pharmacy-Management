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
  final buyingCost = TextEditingController();
  final sellingPrice = TextEditingController();
  List<Map<String, Object?>> products = [];
  List<Map<String, Object?>> batches = [];
  Map<String, Object?>? selectedBatch;
  Map<String, Object?>? selected;
  bool busy = false;

  Future<void> load() async {
    final rows = await DatabaseHelper.instance.products(search.text.trim());
    if (mounted) setState(() => products = rows);
  }

  @override
  void initState() { super.initState(); load(); }
  @override
  void dispose() { search.dispose(); counted.dispose(); reason.dispose(); buyingCost.dispose(); sellingPrice.dispose(); super.dispose(); }

  String money(Object? value) {
    if (value is! num) return '';
    final number = value.toDouble();
    return number.toStringAsFixed(number % 1 == 0 ? 0 : 2);
  }

  Future<void> loadBatches(int productId) async {
    final rows = await DatabaseHelper.instance.stockAdjustmentBatches(productId);
    if (!mounted) return;
    setState(() {
      batches = rows;
      selectedBatch = null;
      buyingCost.clear();
      sellingPrice.clear();
    });
  }

  void chooseBatch(Map<String, Object?> batch) {
    setState(() {
      selectedBatch = batch;
      buyingCost.text = money(batch['buying_cost']);
      sellingPrice.text = money(batch['selling_price']);
    });
  }

  Future<void> saveBatchPrices() async {
    final product = selected;
    final batch = selectedBatch;
    if (product == null || batch == null) return;
    final costText = buyingCost.text.trim();
    final priceText = sellingPrice.text.trim();
    final cost = costText.isEmpty ? null : double.tryParse(costText);
    final price = priceText.isEmpty ? null : double.tryParse(priceText);
    if ((costText.isNotEmpty && (cost == null || !cost.isFinite || cost < 0)) ||
        (priceText.isNotEmpty && (price == null || !price.isFinite || price < 0)) ||
        (cost == null && price == null)) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('ဝယ်ဈေး သို့မဟုတ် ရောင်းဈေးကို မှန်ကန်စွာ ဖြည့်ပါ')));
      return;
    }
    final oldCost = batch['buying_cost'];
    final oldPrice = batch['selling_price'];
    final ok = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(
      title: const Text('Batch ဈေးနှုန်းပြောင်းလဲမှု အတည်ပြုရန်'),
      content: Text('Batch ID: ${batch['id']}\nလက်ကျန်: ${batch['qty']} ခု\nဝယ်ဈေး: ${cost == null ? money(oldCost) : money(cost)} MMK\nရောင်းဈေး: ${price == null ? money(oldPrice) : money(price)} MMK\n\nရွေးချယ်ထားသော Batch တစ်ခုတည်းကိုသာ ပြောင်းလဲမည်။ အရင်အရောင်း/အဝယ်မှတ်တမ်းများ မပြောင်းပါ။'),
      actions: [TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('မလုပ်တော့ပါ')), FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('အတည်ပြုသိမ်းမည်'))],
    ));
    if (ok != true) return;
    setState(() => busy = true);
    try {
      await DatabaseHelper.instance.adjustBatchPrices(
        productId: product['id'] as int,
        batchId: batch['id'] as int,
        buyingCost: cost,
        sellingPrice: price,
      );
      await loadBatches(product['id'] as int);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('ရွေးချယ်ထားသော Batch ၏ ဈေးနှုန်းများ ပြင်ဆင်ပြီးပါပြီ။ Cloud Sync အတွက် စာရင်းသွင်းထားပါသည်။')));
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('ဈေးနှုန်းပြင်ဆင်မှု မအောင်မြင်ပါ: $e')));
    } finally { if (mounted) setState(() => busy = false); }
  }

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
        trailing: const Icon(Icons.chevron_right), onTap: () { setState(() { selected = p; counted.text = '${p['qty']}'; }); loadBatches(p['id'] as int); },
      )) else ...[
        Card(child: ListTile(title: Text('${selected!['name']}'), subtitle: Text('App လက်ကျန်: $currentQty ခု'), trailing: TextButton(onPressed: () => setState(() { selected = null; selectedBatch = null; batches = []; counted.clear(); buyingCost.clear(); sellingPrice.clear(); }), child: const Text('ပြောင်းရွေးမည်')))),
        const SizedBox(height: 8),
        const Text('Batch ဈေးနှုန်း ချိန်ညှိရန်', style: TextStyle(fontWeight: FontWeight.bold)),
        const Text('ဆေးတစ်မျိုးလုံးကို မပြောင်းဘဲ ရွေးချယ်ထားသော Batch တစ်ခုတည်းကိုသာ ပြင်ဆင်ပါမည်။'),
        if (batches.isEmpty) const Padding(padding: EdgeInsets.symmetric(vertical: 8), child: Text('ပြင်ဆင်နိုင်သော လက်ကျန် Batch မရှိပါ။')),
        ...batches.map((batch) => Card(
          child: ListTile(
            selected: selectedBatch?['id'] == batch['id'],
            title: Text('Batch #${batch['id']}  •  လက်ကျန် ${batch['qty']} ခု'),
            subtitle: Text('သက်တမ်း: ${batch['expiry_date'] ?? 'မသတ်မှတ်'} | ဝယ်ဈေး ${money(batch['buying_cost'])} | ရောင်းဈေး ${money(batch['selling_price'])}'),
            trailing: const Icon(Icons.edit),
            onTap: () => chooseBatch(batch),
          ),
        )),
        if (selectedBatch != null) ...[
          Text('ရွေးထားသော Batch #${selectedBatch!['id']} အတွက် ဈေးနှုန်း', style: const TextStyle(fontWeight: FontWeight.w600)),
          TextField(controller: buyingCost, keyboardType: const TextInputType.numberWithOptions(decimal: true), decoration: const InputDecoration(labelText: 'ဝယ်ဈေး (MMK) — မပြောင်းလိုပါက မဖျက်ပါနှင့်', border: OutlineInputBorder())),
          const SizedBox(height: 8),
          TextField(controller: sellingPrice, keyboardType: const TextInputType.numberWithOptions(decimal: true), decoration: const InputDecoration(labelText: 'ရောင်းဈေး (MMK) — မပြောင်းလိုပါက မဖျက်ပါနှင့်', border: OutlineInputBorder())),
          const SizedBox(height: 8),
          FilledButton.icon(onPressed: busy ? null : saveBatchPrices, icon: const Icon(Icons.price_change), label: const Text('ရွေးထားသော Batch ဈေးနှုန်း သိမ်းမည်')),
        ],
        const Divider(height: 24),
        const Text('Stock အရေအတွက် ချိန်ညှိရန်', style: TextStyle(fontWeight: FontWeight.bold)),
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

import 'package:flutter/material.dart';
import '../database/database_helper.dart';

class OperationsScreen extends StatefulWidget {
  final String mode;
  const OperationsScreen({super.key, required this.mode});
  @override
  State<OperationsScreen> createState() => _OperationsScreenState();
}

class _OperationsScreenState extends State<OperationsScreen> {
  final name = TextEditingController();
  final barcode = TextEditingController();
  final minStock = TextEditingController(text: '0');
  final qty = TextEditingController();
  final cost = TextEditingController();
  final price = TextEditingController();
  final expiry = TextEditingController();
  final supplier = TextEditingController();
  final category = TextEditingController();
  final amount = TextEditingController();
  final description = TextEditingController();
  int? productId;
  bool busy = false;

  @override
  void dispose() {
    for (final c in [name, barcode, minStock, qty, cost, price, expiry, supplier, category, amount, description]) {
      c.dispose();
    }
    super.dispose();
  }

  String get title => switch (widget.mode) {
    'Medicines' => 'ဆေးအသစ်ထည့်ရန်',
    'Sales' => 'ဆေးရောင်းရန်',
    'Purchases' => 'ဆေးဝယ် / Stock ဖြည့်ရန်',
    'Expenses' => 'အသုံးစရိတ်ထည့်ရန်',
    _ => 'အစီရင်ခံစာ',
  };

  Future<void> save() async {
    if (busy) return;
    setState(() => busy = true);
    try {
      if (widget.mode == 'Medicines') {
        if (name.text.trim().isEmpty) throw Exception('ဆေးအမည် ဖြည့်ပါ');
        await DatabaseHelper.instance.addProduct(name: name.text, barcode: barcode.text, minStock: double.tryParse(minStock.text) ?? 0);
      } else if (widget.mode == 'Purchases') {
        if (productId == null) throw Exception('ဆေးရွေးပါ');
        await DatabaseHelper.instance.receiveStock(productId: productId!, qty: double.parse(qty.text), cost: double.parse(cost.text), price: double.parse(price.text), expiry: expiry.text.trim().isEmpty ? null : expiry.text.trim(), supplier: supplier.text.trim());
      } else if (widget.mode == 'Sales') {
        if (productId == null) throw Exception('ဆေးရွေးပါ');
        final result = await DatabaseHelper.instance.sell(productId: productId!, qty: double.parse(qty.text), price: double.parse(price.text));
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('ဘောင်ချာ: ${result['receipt']} | စုစုပေါင်း: ${result['total']} MMK')));
        return;
      } else if (widget.mode == 'Expenses') {
        await DatabaseHelper.instance.addExpense(category: category.text.trim(), amount: double.parse(amount.text), description: description.text.trim());
      }
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('သိမ်းဆည်းပြီးပါပြီ')));
      Navigator.pop(context, true);
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('မအောင်မြင်ပါ: $e')));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Widget field(TextEditingController c, String label, {TextInputType type = TextInputType.text}) => Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: TextField(controller: c, keyboardType: type, decoration: InputDecoration(labelText: label, border: const OutlineInputBorder())),
  );

  @override
  Widget build(BuildContext context) {
    if (widget.mode == 'Reports') return reportPage();
    return Scaffold(
      appBar: AppBar(title: Text(title)),
      body: ListView(padding: const EdgeInsets.all(18), children: [
        if (widget.mode == 'Medicines') ...[
          field(name, 'ဆေးအမည် *'),
          field(barcode, 'Barcode (ရှိလျှင်)'),
          field(minStock, 'အနည်းဆုံးလက်ကျန်', type: TextInputType.number),
        ] else if (widget.mode == 'Sales' || widget.mode == 'Purchases') ...[
          FutureBuilder<List<Map<String, Object?>>>(
            future: DatabaseHelper.instance.products(''),
            builder: (context, s) {
              final rows = s.data ?? [];
              return DropdownButtonFormField<int>(
                value: productId,
                decoration: const InputDecoration(labelText: 'ဆေးရွေးရန်', border: OutlineInputBorder()),
                items: rows.map((p) => DropdownMenuItem<int>(value: p['id'] as int, child: Text('${p['name']} (လက်ကျန် ${p['qty']})', overflow: TextOverflow.ellipsis))).toList(),
                onChanged: (v) => setState(() => productId = v),
              );
            },
          ),
          const SizedBox(height: 12),
          field(qty, 'အရေအတွက်', type: const TextInputType.numberWithOptions(decimal: true)),
          if (widget.mode == 'Purchases') ...[
            field(cost, 'တစ်ခုဝယ်ဈေး (MMK)', type: TextInputType.number),
            field(price, 'တစ်ခုရောင်းဈေး (MMK)', type: TextInputType.number),
            field(expiry, 'သက်တမ်းကုန်ရက် (YYYY-MM-DD)'),
            field(supplier, 'Supplier'),
          ] else
            field(price, 'တစ်ခုရောင်းဈေး (MMK)', type: TextInputType.number),
        ] else ...[
          field(category, 'အသုံးစရိတ်အမျိုးအစား'),
          field(amount, 'ငွေပမာဏ (MMK)', type: TextInputType.number),
          field(description, 'မှတ်ချက်'),
        ],
        const SizedBox(height: 8),
        FilledButton.icon(onPressed: busy ? null : save, icon: const Icon(Icons.save), label: Text(busy ? 'သိမ်းဆည်းနေသည်...' : 'သိမ်းမည်')),
      ]),
    );
  }

  Widget reportPage() => Scaffold(
    appBar: AppBar(title: const Text('အစီရင်ခံစာ')),
    body: FutureBuilder<Map<String, double>>(
      future: DatabaseHelper.instance.report(),
      builder: (context, s) {
        if (!s.hasData) return const Center(child: CircularProgressIndicator());
        final r = s.data!;
        return ListView(padding: const EdgeInsets.all(18), children: [
          Text('ယနေ့စာရင်း', style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 12),
          reportTile('ယနေ့အရောင်း', r['sales']!),
          reportTile('ယနေ့အမြတ်', r['profit']!),
          reportTile('ယနေ့အသုံးစရိတ်', r['expenses']!),
          reportTile('ယနေ့ အသုံးစရိတ်နုတ်ပြီး အမြတ်', r['profit']! - r['expenses']!),
          const Divider(height: 28),
          Text('ယခုလစာရင်း', style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 10),
          reportTile('လစဉ်အရောင်း', r['monthSales']!),
          reportTile('လစဉ်အမြတ်', r['monthProfit']!),
          reportTile('လစဉ်အသုံးစရိတ်', r['monthExpenses']!),
          reportTile('လစဉ် အသုံးစရိတ်နုတ်ပြီး အမြတ်', r['monthProfit']! - r['monthExpenses']!),
          const Padding(padding: EdgeInsets.only(top: 12), child: Text('မှတ်ချက် - အမြတ်ကို ရောင်းချခဲ့သော Batch တစ်ခုချင်းစီ၏ ဝယ်ဈေးအပေါ်တွက်ချက်ထားသည်။')),
        ]);
      },
    ),
  );

  Widget reportTile(String label, double value) => Card(child: ListTile(title: Text(label), trailing: Text('${value.toStringAsFixed(0)} MMK', style: const TextStyle(fontWeight: FontWeight.bold))));
}

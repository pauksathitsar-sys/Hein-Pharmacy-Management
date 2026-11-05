import 'package:flutter/material.dart';
import '../database/database_helper.dart';
import 'barcode_scanner_screen.dart';

class MultiSaleScreen extends StatefulWidget {
  const MultiSaleScreen({super.key});
  @override
  State<MultiSaleScreen> createState() => _MultiSaleScreenState();
}

class _MultiSaleScreenState extends State<MultiSaleScreen> {
  final search = TextEditingController();
  final qty = TextEditingController(text: '1');
  final price = TextEditingController();
  List<Map<String, Object?>> products = [];
  final List<Map<String, Object?>> cart = [];
  int? selectedId;
  bool loading = true;
  bool saving = false;

  @override
  void initState() {
    super.initState();
    loadProducts();
  }

  Future<void> loadProducts() async {
    try {
      final rows = await DatabaseHelper.instance.products('');
      if (!mounted) return;
      setState(() { products = rows; loading = false; });
    } catch (e) {
      if (mounted) setState(() => loading = false);
    }
  }

  @override
  void dispose() {
    search.dispose();
    qty.dispose();
    price.dispose();
    super.dispose();
  }

  double get total => cart.fold<double>(0, (sum, item) =>
    sum + ((item['qty'] as num).toDouble() * (item['price'] as num).toDouble()));

  Future<void> scanBarcode() async {
    final value = await Navigator.push<String>(
      context,
      MaterialPageRoute(builder: (_) => const BarcodeScannerScreen()),
    );
    if (!mounted || value == null || value.trim().isEmpty) return;
    final scanned = value.trim();
    try {
      final product = await DatabaseHelper.instance.productByAnyBarcode(scanned);
      if (!mounted) return;
      if (product == null) {
        setState(() => search.text = scanned);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('ဒီ Barcode / QR ကို ဆေးစာရင်းမှာ မတွေ့ပါ။')),
        );
        return;
      }
      final id = (product['id'] as num).toInt();
      final exists = products.any((p) => (p['id'] as num).toInt() == id);
      if (!exists) {
        await loadProducts();
      }
      if (!mounted) return;
      setState(() {
        search.text = scanned;
        selectedId = id;
        price.text = ((product['price'] as num?)?.toString() ?? '0');
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('${product['name']} ကို ရွေးချယ်ပြီးပါပြီ')),
      );
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Scan ဖတ်မရပါ: $e')),
      );
    }
  }

  void chooseProduct(int? id) {
    final row = products.where((p) => p['id'] == id).firstOrNull;
    setState(() {
      selectedId = id;
      price.text = row == null ? '' : ((row['price'] as num?)?.toString() ?? '0');
    });
  }

  void addItem() {
    final id = selectedId;
    if (id == null) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('ဆေးရွေးပါ')));
      return;
    }
    final row = products.firstWhere((p) => p['id'] == id);
    final amount = double.tryParse(qty.text.trim()) ?? 0;
    final unitPrice = double.tryParse(price.text.trim()) ?? -1;
    final available = (row['qty'] as num?)?.toDouble() ?? 0;
    if (amount <= 0 || unitPrice < 0) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('အရေအတွက်နှင့် ရောင်းဈေး မှန်ကန်စွာ ဖြည့်ပါ')));
      return;
    }
    final existingIndex = cart.indexWhere((e) => e['product_id'] == id);
    final oldQty = existingIndex < 0 ? 0.0 : (cart[existingIndex]['qty'] as num).toDouble();
    if (oldQty + amount > available) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('လက်ကျန်မလုံလောက်ပါ။ လက်ကျန် $available ခုသာရှိသည်')));
      return;
    }
    setState(() {
      if (existingIndex >= 0) {
        cart[existingIndex]['qty'] = oldQty + amount;
        cart[existingIndex]['price'] = unitPrice;
      } else {
        cart.add({'product_id': id, 'name': row['name'], 'qty': amount, 'price': unitPrice, 'available': available});
      }
      selectedId = null;
      search.clear();
      qty.text = '1';
      price.clear();
    });
  }

  void changeQty(int index, double delta) {
    final item = cart[index];
    final next = (item['qty'] as num).toDouble() + delta;
    final available = (item['available'] as num).toDouble();
    if (next <= 0) {
      setState(() => cart.removeAt(index));
    } else if (next <= available) {
      setState(() => item['qty'] = next);
    } else {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('လက်ကျန်ထက် ပိုမရောင်းနိုင်ပါ')));
    }
  }

  Future<void> checkout() async {
    if (cart.isEmpty || saving) return;
    setState(() => saving = true);
    try {
      final result = await DatabaseHelper.instance.sellMany(cart.map((e) => <String, Object?>{
        'product_id': e['product_id'], 'qty': e['qty'], 'price': e['price'],
      }).toList());
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) {
          final lines = result['items'] as List;
          return AlertDialog(
            title: const Row(children: [Icon(Icons.receipt_long), SizedBox(width: 8), Text('အရောင်းဘောင်ချာ')]),
            content: SizedBox(
              width: 420,
              child: SingleChildScrollView(
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  const Center(child: Text('HEIN ဆေးဆိုင်', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold))),
                  const Divider(),
                  Text('ဘောင်ချာအမှတ်: ${result['receipt']}'),
                  Text('ရက်စွဲ: ${DateTime.now().toString().substring(0, 16)}'),
                  const Divider(),
                  ...lines.map((raw) {
                    final line = Map<String, Object?>.from(raw as Map);
                    return Padding(
                      padding: const EdgeInsets.symmetric(vertical: 5),
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(line['name'].toString(), style: const TextStyle(fontWeight: FontWeight.w600)),
                        Text('${line['qty']} × ${(line['price'] as num).toStringAsFixed(0)} = ${(line['line_total'] as num).toStringAsFixed(0)} MMK'),
                      ]),
                    );
                  }),
                  const Divider(),
                  Text('စုစုပေါင်း: ${(result['total'] as num).toStringAsFixed(0)} MMK',
                    textAlign: TextAlign.end, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 18)),
                  const Center(child: Padding(padding: EdgeInsets.only(top: 12), child: Text('ဝယ်ယူအားပေးမှုအတွက် ကျေးဇူးတင်ပါသည်'))),
                ]),
              ),
            ),
            actions: [
              FilledButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('ပြီးပါပြီ')),
            ],
          );
        },
      );
      if (!mounted) return;
      Navigator.pop(context, true);
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('အရောင်းမအောင်မြင်ပါ: $e')));
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final q = search.text.trim().toLowerCase();
    final filtered = products.where((p) => (p['name'] ?? '').toString().toLowerCase().contains(q) ||
      (p['barcode'] ?? '').toString().toLowerCase().contains(q) ||
      (p['manufacturer_barcodes'] ?? '').toString().toLowerCase().contains(q)).toList();
    return Scaffold(
      appBar: AppBar(title: const Text('ဆေးရောင်းရန်')),
      body: loading ? const Center(child: CircularProgressIndicator()) : ListView(
        padding: const EdgeInsets.all(16),
        children: [
          TextField(controller: search, onChanged: (_) => setState(() {}),
            decoration: InputDecoration(
              labelText: 'ဆေးအမည် / Barcode ရှာရန်',
              prefixIcon: const Icon(Icons.search),
              suffixIcon: IconButton(
                tooltip: 'Barcode / QR Scan ဖတ်ရန်',
                onPressed: scanBarcode,
                icon: const Icon(Icons.qr_code_scanner),
              ),
              border: const OutlineInputBorder(),
            )),
          const SizedBox(height: 10),
          DropdownButtonFormField<int>(
            value: filtered.any((p) => p['id'] == selectedId) ? selectedId : null,
            isExpanded: true,
            decoration: const InputDecoration(labelText: 'ဆေးရွေးရန်', border: OutlineInputBorder()),
            items: filtered.map((p) => DropdownMenuItem<int>(value: p['id'] as int,
              child: Text('${p['name']} (လက်ကျန် ${p['qty']})', overflow: TextOverflow.ellipsis))).toList(),
            onChanged: chooseProduct,
          ),
          const SizedBox(height: 10),
          Row(children: [
            Expanded(child: TextField(controller: qty, keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: const InputDecoration(labelText: 'အရေအတွက်', border: OutlineInputBorder()))),
            const SizedBox(width: 8),
            Expanded(child: TextField(controller: price, keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: const InputDecoration(labelText: 'တစ်ခုရောင်းဈေး (MMK)', border: OutlineInputBorder()))),
          ]),
          const SizedBox(height: 8),
          FilledButton.icon(onPressed: addItem, icon: const Icon(Icons.add), label: const Text('ဆေးကို ဘောင်ချာထဲ ထည့်ရန်')),
          const Divider(height: 28),
          Row(children: [
            Text('ရောင်းမည့်ဆေးစာရင်း (${cart.length})', style: Theme.of(context).textTheme.titleMedium),
            const Spacer(),
            TextButton.icon(onPressed: cart.isEmpty ? null : () => setState(cart.clear),
              icon: const Icon(Icons.delete_outline), label: const Text('အားလုံးဖယ်ရန်')),
          ]),
          if (cart.isEmpty) const Padding(padding: EdgeInsets.all(24), child: Center(child: Text('ဆေးရွေးပြီး + နှိပ်ကာ ဘောင်ချာထဲ ထည့်ပါ'))),
          ...List.generate(cart.length, (i) {
            final item = cart[i];
            final line = (item['qty'] as num).toDouble() * (item['price'] as num).toDouble();
            return Card(child: ListTile(
              title: Text(item['name'].toString()),
              subtitle: Text('${(item['price'] as num).toStringAsFixed(0)} MMK × ${item['qty']} = ${line.toStringAsFixed(0)} MMK'),
              leading: IconButton(onPressed: () => changeQty(i, -1), icon: const Icon(Icons.remove_circle_outline)),
              trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                IconButton(onPressed: () => changeQty(i, 1), icon: const Icon(Icons.add_circle_outline)),
                IconButton(onPressed: () => setState(() => cart.removeAt(i)), icon: const Icon(Icons.close)),
              ]),
            ));
          }),
          Card(color: Theme.of(context).colorScheme.primaryContainer, child: ListTile(
            title: const Text('စုစုပေါင်း ကျသင့်ငွေ'),
            trailing: Text('${total.toStringAsFixed(0)} MMK', style: Theme.of(context).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.bold)),
          )),
          const SizedBox(height: 10),
          FilledButton.icon(onPressed: cart.isEmpty || saving ? null : checkout,
            icon: const Icon(Icons.receipt_long), label: Text(saving ? 'ငွေရှင်းနေသည်...' : 'ငွေရှင်းပြီး ဘောင်ချာထုတ်ရန်')),
        ],
      ),
    );
  }
}

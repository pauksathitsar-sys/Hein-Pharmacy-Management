import 'package:flutter/material.dart';
import '../database/database_helper.dart';

// Supplier directory with edit-safe purchase history.
class SuppliersScreen extends StatefulWidget {
  const SuppliersScreen({super.key});
  @override
  State<SuppliersScreen> createState() => _SuppliersScreenState();
}

class _SuppliersScreenState extends State<SuppliersScreen> {
  final search = TextEditingController();
  Future<List<Map<String, Object?>>>? loading;

  @override
  void initState() {
    super.initState();
    refresh();
  }

  void refresh() => loading = DatabaseHelper.instance.suppliers(search.text.trim());

  @override
  void dispose() {
    search.dispose();
    super.dispose();
  }

  Future<void> editSupplier({Map<String, Object?>? supplier}) async {
    final name = TextEditingController(text: '${supplier?['name'] ?? ''}');
    final phone = TextEditingController(text: '${supplier?['phone'] ?? ''}');
    final address = TextEditingController(text: '${supplier?['address'] ?? ''}');
    final note = TextEditingController(text: '${supplier?['note'] ?? ''}');
    final formKey = GlobalKey<FormState>();
    final result = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(supplier == null ? 'Supplier အသစ်ထည့်ရန်' : 'Supplier ပြင်ဆင်ရန်'),
        content: Form(
          key: formKey,
          child: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, children: [
            TextFormField(controller: name, decoration: const InputDecoration(labelText: 'Supplier အမည် *'), validator: (v) => v == null || v.trim().isEmpty ? 'အမည်ဖြည့်ပါ' : null),
            TextFormField(controller: phone, decoration: const InputDecoration(labelText: 'ဖုန်းနံပါတ်')),
            TextFormField(controller: address, decoration: const InputDecoration(labelText: 'လိပ်စာ')),
            TextFormField(controller: note, decoration: const InputDecoration(labelText: 'မှတ်ချက်'), maxLines: 2),
          ])),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('မလုပ်တော့ပါ')),
          FilledButton(onPressed: () {
            if (formKey.currentState!.validate()) Navigator.pop(dialogContext, true);
          }, child: const Text('သိမ်းမည်')),
        ],
      ),
    );
    if (result == true) {
      try {
        final supplierId = (supplier?['id'] as num?)?.toInt() ?? 0;
        if (supplier == null || supplierId == 0) {
          // Historical supplier found in a batch/purchase row but missing
          // from the supplier master: create its editable directory record.
          await DatabaseHelper.instance.addSupplier(name: name.text, phone: phone.text, address: address.text, note: note.text);
        } else {
          await DatabaseHelper.instance.updateSupplier(id: supplierId, name: name.text, phone: phone.text, address: address.text, note: note.text);
        }
        if (mounted) {
          setState(refresh);
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Supplier အချက်အလက် သိမ်းပြီးပါပြီ')));
        }
      } catch (e) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('မအောင်မြင်ပါ: $e')));
      }
    }
    name.dispose(); phone.dispose(); address.dispose(); note.dispose();
  }

  Future<void> removeSupplier(Map<String, Object?> row) async {
    final ok = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(
      title: const Text('Supplier ဖျက်မည်လား?'),
      content: Text('${row['name']} ကို ဖျက်ရန် သေချာပါသလား?'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('မဖျက်ပါ')),
        FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('ဖျက်မည်')),
      ],
    ));
    if (ok != true) return;
    try {
      await DatabaseHelper.instance.deleteSupplier(row['id'] as int);
      if (mounted) setState(refresh);
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$e')));
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Supplier စီမံခန့်ခွဲမှု'), actions: [
      IconButton(onPressed: () => editSupplier(), icon: const Icon(Icons.add), tooltip: 'Supplier အသစ်ထည့်ရန်'),
    ]),
    body: Column(children: [
      Padding(padding: const EdgeInsets.all(12), child: TextField(
        controller: search,
        onChanged: (_) => setState(refresh),
        decoration: const InputDecoration(prefixIcon: Icon(Icons.search), hintText: 'Supplier အမည်ရှာရန်', border: OutlineInputBorder()),
      )),
      Expanded(child: FutureBuilder<List<Map<String, Object?>>>(
        future: loading,
        builder: (context, snapshot) {
          if (snapshot.connectionState == ConnectionState.waiting) return const Center(child: CircularProgressIndicator());
          if (snapshot.hasError) return Center(child: Text('ဖတ်မရပါ: ${snapshot.error}'));
          final rows = snapshot.data ?? [];
          if (rows.isEmpty) return const Center(child: Text('Supplier မရှိသေးပါ'));
          return ListView.builder(itemCount: rows.length, itemBuilder: (context, index) {
            final row = rows[index];
            final phone = (row['phone'] ?? '').toString();
            final address = (row['address'] ?? '').toString();
            return Card(margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 5), child: ListTile(
              leading: const CircleAvatar(child: Icon(Icons.local_shipping_outlined)),
              title: Text('${row['name']}', style: const TextStyle(fontWeight: FontWeight.w600)),
              subtitle: Text([
                if (phone.isNotEmpty) phone,
                if (address.isNotEmpty) address,
                'Stock Batch: ${row['batch_count']} ခု  •  လက်ကျန်: ${row['stock_qty']}',
                'ဝယ်ယူမှုစုစုပေါင်း: ${(row['purchase_total'] as num? ?? 0).toStringAsFixed(0)} MMK',
              ].join('\n')),
              isThreeLine: true,
              trailing: PopupMenuButton<String>(
                onSelected: (v) => v == 'edit' ? editSupplier(supplier: row) : removeSupplier(row),
                itemBuilder: (_) => const [
                  PopupMenuItem(value: 'edit', child: Text('ပြင်ဆင်ရန်')),
                  PopupMenuItem(value: 'delete', child: Text('ဖျက်ရန်')),
                ],
              ),
            ));
          });
        },
      )),
    ]),
    floatingActionButton: FloatingActionButton.extended(onPressed: () => editSupplier(), icon: const Icon(Icons.add), label: const Text('Supplier ထည့်ရန်')),
  );
}

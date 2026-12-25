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

  Future<void> showSupplierMedicines(Map<String, Object?> supplier) async {
    final supplierName = (supplier['name'] ?? '').toString();
    final medicineSearch = TextEditingController();
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => StatefulBuilder(
        builder: (sheetContext, refreshSheet) => SafeArea(
          child: SizedBox(
            height: MediaQuery.of(sheetContext).size.height * 0.88,
            child: Column(children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                child: Row(children: [
                  const Icon(Icons.medication_outlined),
                  const SizedBox(width: 8),
                  Expanded(child: Text('$supplierName - ဆက်စပ်ဆေးစာရင်း',
                    style: Theme.of(sheetContext).textTheme.titleMedium)),
                  IconButton(onPressed: () => Navigator.pop(sheetContext),
                    icon: const Icon(Icons.close)),
                ]),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
                child: TextField(
                  controller: medicineSearch,
                  onChanged: (_) => refreshSheet(() {}),
                  decoration: InputDecoration(
                    prefixIcon: const Icon(Icons.search),
                    hintText: 'ဒီ Supplier ထဲက ဆေးအမည် ရှာရန်',
                    suffixIcon: medicineSearch.text.isEmpty ? null : IconButton(
                      onPressed: () {
                        medicineSearch.clear();
                        refreshSheet(() {});
                      },
                      icon: const Icon(Icons.clear),
                    ),
                    border: const OutlineInputBorder(),
                  ),
                ),
              ),
              Expanded(child: FutureBuilder<List<Map<String, Object?>>>(
                future: DatabaseHelper.instance.supplierMedicines(
                  supplierName, search: medicineSearch.text.trim(),
                ),
                builder: (context, snapshot) {
                  if (snapshot.connectionState == ConnectionState.waiting) {
                    return const Center(child: CircularProgressIndicator());
                  }
                  if (snapshot.hasError) {
                    return Center(child: Text('ဆေးစာရင်း ဖတ်မရပါ: ${snapshot.error}'));
                  }
                  final medicines = snapshot.data ?? [];
                  if (medicines.isEmpty) {
                    return const Center(child: Text('ဒီ Supplier နဲ့ သက်ဆိုင်တဲ့ ဆေး မတွေ့ပါ'));
                  }
                  return ListView.builder(
                    itemCount: medicines.length,
                    itemBuilder: (context, index) {
                      final medicine = medicines[index];
                      final qty = (medicine['stock_qty'] as num?)?.toDouble() ?? 0;
                      return Card(
                        margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                        child: ListTile(
                          leading: const CircleAvatar(child: Icon(Icons.medication)),
                          title: Text('${medicine['product_name']}',
                            style: const TextStyle(fontWeight: FontWeight.w600)),
                          subtitle: Text('လက်ကျန်: ${qty.toStringAsFixed(qty % 1 == 0 ? 0 : 2)} ခု  •  Batch: ${medicine['batch_count']} ခု'),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () async {
                            final changed = await _showSupplierMedicineBatches(
                              supplierName, medicine,
                            );
                            if (changed && mounted) refreshSheet(() {});
                          },
                        ),
                      );
                    },
                  );
                },
              )),
              const Padding(
                padding: EdgeInsets.fromLTRB(16, 6, 16, 12),
                child: Text(
                  'ဆေးတစ်မျိုးကိုနှိပ်ပြီး Batch တစ်ခုချင်းစီ၏ အရေအတွက်၊ ဝယ်ဈေး၊ ရောင်းဈေးနှင့် သက်တမ်းကုန်ရက်ကို ပြင်နိုင်ပါသည်။',
                  style: TextStyle(fontSize: 12, color: Colors.grey),
                ),
              ),
            ]),
          ),
        ),
      ),
    );
    medicineSearch.dispose();
  }

  Future<bool> _showSupplierMedicineBatches(
    String supplierName, Map<String, Object?> medicine,
  ) async {
    final productId = (medicine['product_id'] as num).toInt();
    Future<List<Map<String, Object?>>> batchesFuture =
        DatabaseHelper.instance.supplierMedicineBatches(supplierName, productId);
    var changed = false;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, refreshDialog) => AlertDialog(
          title: Text('${medicine['product_name']} - Batch စာရင်း'),
          content: SizedBox(
            width: 520,
            height: 420,
            child: FutureBuilder<List<Map<String, Object?>>>(
              future: batchesFuture,
              builder: (context, snapshot) {
                if (snapshot.connectionState == ConnectionState.waiting) {
                  return const Center(child: CircularProgressIndicator());
                }
                if (snapshot.hasError) {
                  return Center(child: Text('Batch စာရင်း ဖတ်မရပါ: ${snapshot.error}'));
                }
                final batches = snapshot.data ?? [];
                if (batches.isEmpty) return const Center(child: Text('Batch မရှိတော့ပါ'));
                return ListView.separated(
                  itemCount: batches.length,
                  separatorBuilder: (_, __) => const Divider(height: 1),
                  itemBuilder: (context, index) {
                    final batch = batches[index];
                    final expiry = (batch['expiry_date'] ?? '').toString();
                    String money(Object? value) =>
                        (value as num? ?? 0).toStringAsFixed(0);
                    return ListTile(
                      title: Text('Batch #${batch['batch_id']}  •  ${batch['qty']} ခု'),
                      subtitle: Text(
                        'ဝယ်ဈေး: ${money(batch['buying_cost'])} MMK  •  ရောင်းဈေး: ${money(batch['selling_price'])} MMK'
                        '\nသက်တမ်းကုန်ရက်: ${expiry.isEmpty ? 'မသတ်မှတ်' : expiry}',
                      ),
                      isThreeLine: true,
                      trailing: IconButton(
                        tooltip: 'Batch ပြင်ရန်',
                        icon: const Icon(Icons.edit_outlined),
                        onPressed: () async {
                          final saved = await _editSupplierBatch(supplierName, productId, batch);
                          if (saved) {
                            changed = true;
                            refreshDialog(() {
                              batchesFuture = DatabaseHelper.instance.supplierMedicineBatches(
                                supplierName, productId,
                              );
                            });
                          }
                        },
                      ),
                    );
                  },
                );
              },
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialogContext),
              child: const Text('ပိတ်မည်')),
          ],
        ),
      ),
    );
    return changed;
  }

  double? _parseSupplierNumber(String? value) {
    var raw = (value ?? '').trim();
    const burmese = '၀၁၂၃၄၅၆၇၈၉';
    for (var i = 0; i < burmese.length; i++) {
      raw = raw.replaceAll(burmese[i], '$i');
    }
    return double.tryParse(raw.replaceAll(',', '').replaceAll(' ', ''));
  }

  Future<bool> _editSupplierBatch(
    String supplierName, int productId, Map<String, Object?> batch,
  ) async {
    final qty = TextEditingController(text: '${batch['qty'] ?? 0}');
    final cost = TextEditingController(text: '${batch['buying_cost'] ?? 0}');
    final price = TextEditingController(text: '${batch['selling_price'] ?? 0}');
    final expiry = TextEditingController(text: (batch['expiry_date'] ?? '').toString());
    final formKey = GlobalKey<FormState>();
    var busy = false;
    final saved = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, refreshDialog) => AlertDialog(
          title: Text('Batch #${batch['batch_id']} ပြင်ဆင်ရန်'),
          content: SizedBox(
            width: 420,
            child: Form(
              key: formKey,
              child: SingleChildScrollView(child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextFormField(
                    controller: qty,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    decoration: const InputDecoration(labelText: 'အရေအတွက် (ခု)'),
                    validator: (v) {
                      final n = _parseSupplierNumber(v);
                      return n == null || !n.isFinite || n < 0 ? 'အရေအတွက် မှန်ကန်စွာ ဖြည့်ပါ' : null;
                    },
                  ),
                  TextFormField(
                    controller: cost,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    decoration: const InputDecoration(labelText: 'ဝယ်ဈေး (MMK)'),
                    validator: (v) {
                      final n = double.tryParse((v ?? '').trim());
                      return n == null || !n.isFinite || n < 0 ? 'ဝယ်ဈေး မှန်ကန်စွာ ဖြည့်ပါ' : null;
                    },
                  ),
                  TextFormField(
                    controller: price,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    decoration: const InputDecoration(labelText: 'ရောင်းဈေး (MMK)'),
                    validator: (v) {
                      final n = double.tryParse((v ?? '').trim());
                      return n == null || !n.isFinite || n < 0 ? 'ရောင်းဈေး မှန်ကန်စွာ ဖြည့်ပါ' : null;
                    },
                  ),
                  TextFormField(
                    controller: expiry,
                    readOnly: true,
                    decoration: InputDecoration(
                      labelText: 'သက်တမ်းကုန်ရက်',
                      hintText: 'YYYY-MM-DD',
                      suffixIcon: Row(mainAxisSize: MainAxisSize.min, children: [
                        IconButton(
                          tooltip: 'ရက်စွဲရွေးရန်',
                          icon: const Icon(Icons.calendar_month),
                          onPressed: () async {
                            final parsed = DateTime.tryParse(expiry.text);
                            final today = DateTime.now();
                            final current = parsed == null ||
                                    parsed.isBefore(DateTime(2000)) ||
                                    parsed.isAfter(DateTime(2100))
                                ? today
                                : parsed;
                            final picked = await showDatePicker(
                              context: dialogContext,
                              initialDate: current,
                              firstDate: DateTime(2000),
                              lastDate: DateTime(2100),
                            );
                            if (picked != null) refreshDialog(() {
                              expiry.text = '${picked.year.toString().padLeft(4, '0')}-${picked.month.toString().padLeft(2, '0')}-${picked.day.toString().padLeft(2, '0')}';
                            });
                          },
                        ),
                        IconButton(
                          tooltip: 'ရက်စွဲရှင်းရန်',
                          icon: const Icon(Icons.clear),
                          onPressed: () => refreshDialog(expiry.clear),
                        ),
                      ]),
                      border: const OutlineInputBorder(),
                    ),
                  ),
                ],
              )),
            ),
          ),
          actions: [
            TextButton(
              onPressed: busy ? null : () => Navigator.pop(dialogContext, false),
              child: const Text('မလုပ်တော့ပါ'),
            ),
            FilledButton(
              onPressed: busy ? null : () async {
                if (!formKey.currentState!.validate()) return;
                refreshDialog(() => busy = true);
                try {
                  await DatabaseHelper.instance.updateSupplierBatch(
                    supplierName: supplierName,
                    productId: productId,
                    batchId: (batch['batch_id'] as num).toInt(),
                    qty: _parseSupplierNumber(qty.text)!,
                    buyingCost: _parseSupplierNumber(cost.text)!,
                    sellingPrice: _parseSupplierNumber(price.text)!,
                    expiryDate: expiry.text.trim().isEmpty ? null : expiry.text.trim(),
                  );
                  if (dialogContext.mounted) Navigator.pop(dialogContext, true);
                } catch (e) {
                  if (dialogContext.mounted) {
                    refreshDialog(() => busy = false);
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: Text('မသိမ်းနိုင်ပါ: $e')),
                    );
                  }
                }
              },
              child: Text(busy ? 'သိမ်းဆည်းနေသည်...' : 'သိမ်းမည်'),
            ),
          ],
        ),
      ),
    );
    qty.dispose(); cost.dispose(); price.dispose(); expiry.dispose();
    return saved == true;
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
        decoration: const InputDecoration(prefixIcon: Icon(Icons.search), hintText: 'Supplier သို့မဟုတ် ဆေးအမည် ရှာရန်', helperText: 'ဆေးအမည်ဖြင့် ရှာလျှင် သက်ဆိုင်ရာ Supplier အချက်အလက်များပါ ပြပါမည်', border: OutlineInputBorder()),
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
              onTap: () => showSupplierMedicines(row),
              leading: const CircleAvatar(child: Icon(Icons.local_shipping_outlined)),
              title: Text('${row['name']}', style: const TextStyle(fontWeight: FontWeight.w600)),
              subtitle: Text([
                if (phone.isNotEmpty) phone,
                if (address.isNotEmpty) address,
                'Stock Batch: ${row['batch_count']} ခု  •  လက်ကျန်: ${row['stock_qty']}',
                if ((row['matched_medicines'] ?? '').toString().isNotEmpty)
                  'ကိုက်ညီသောဆေး: ${row['matched_medicines']}',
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

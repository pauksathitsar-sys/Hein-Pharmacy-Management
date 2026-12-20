import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:excel_plus/excel_plus.dart';
import 'package:csv/csv.dart';
import 'dart:convert';
import 'package:file_picker/file_picker.dart';
import '../database/database_helper.dart';
import 'barcode_scanner_screen.dart';
import 'medicine_qr_codes_screen.dart';
import 'multi_sale_screen.dart';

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
  final medicineSearch = TextEditingController();
  List<Map<String, Object?>> medicineRows = [];
  bool busy = false;

  double get saleTotal {
    final q = double.tryParse(qty.text.trim()) ?? 0;
    final p = double.tryParse(price.text.trim()) ?? 0;
    return q * p;
  }

  String _formatMoney(Object? value) {
    if (value is! num) return '';
    final number = value.toDouble();
    return number.toStringAsFixed(number % 1 == 0 ? 0 : 2);
  }

  void _setControllerTextIfChanged(TextEditingController controller, String value) {
    // Assigning TextEditingController.text from inside onChanged resets the
    // composing range and can interrupt Burmese/IME input even when text is
    // identical. Preserve the active composing region whenever possible.
    if (controller.text != value) {
      controller.value = TextEditingValue(
        text: value,
        selection: TextSelection.collapsed(offset: value.length),
      );
    }
  }

  void _selectMedicine(Map<String, Object?> row) {
    final selectedId = (row['id'] as num).toInt();
    final selectedName = row['name']?.toString() ?? '';
    setState(() {
      productId = selectedId;
      _setControllerTextIfChanged(medicineSearch, selectedName);
      if (widget.mode == 'Purchases') {
        _setControllerTextIfChanged(cost, _formatMoney(row['latest_buying_cost']));
        _setControllerTextIfChanged(price, _formatMoney(row['latest_selling_price']));
        _setControllerTextIfChanged(supplier, (row['latest_supplier'] ?? '').toString());
      } else if (widget.mode == 'Sales') {
        _setControllerTextIfChanged(price, _formatMoney(row['price']));
      }
    });
  }

  void _onMedicineSearchChanged(String value) {
    final composing = medicineSearch.value.composing;
    if (composing.isValid && !composing.isCollapsed) {
      // Do not auto-select/rewrite the field while the keyboard is composing
      // a multi-codepoint Myanmar character.
      return;
    }
    final query = value.trim().toLowerCase();
    if (query.isEmpty) {
      setState(() {
        productId = null;
        if (widget.mode == 'Purchases') {
          cost.clear();
          price.clear();
          supplier.clear();
        }
      });
      return;
    }
    final exact = medicineRows.where((row) {
      final name = (row['name'] ?? '').toString().trim().toLowerCase();
      final barcodeValue = (row['barcode'] ?? '').toString().trim().toLowerCase();
      final manufacturerCodes = (row['manufacturer_barcodes'] ?? '')
          .toString().split(',').map((code) => code.trim().toLowerCase());
      return name == query || barcodeValue == query ||
          manufacturerCodes.contains(query);
    }).toList();
    if (exact.length == 1) {
      _selectMedicine(exact.first);
      return;
    }
    // Rebuild the filtered dropdown on every completed keystroke.
    // Previously this only rebuilt when a medicine was already selected,
    // so typing a partial medicine name left the old full list on screen.
    setState(() {
      productId = null;
      if (widget.mode == 'Purchases') {
        cost.clear();
        price.clear();
        supplier.clear();
      }
    });
  }

  String _priceDifference(String label, Object? previousValue,
      TextEditingController currentController) {
    if (previousValue is! num) return '$label: ယခင်မှတ်တမ်း မရှိသေးပါ';
    final current = double.tryParse(currentController.text.trim());
    if (current == null) return '$label: အသစ်ထည့်ရန်';
    final difference = current - previousValue.toDouble();
    if (difference == 0) return '$label: မပြောင်းပါ';
    return '$label: ${difference > 0 ? 'တိုး' : 'လျော့'} ${_formatMoney(difference.abs())} MMK';
  }

  Widget _purchaseHistoryCard(Map<String, Object?> row) {
    return ListenableBuilder(
      listenable: Listenable.merge([cost, price, supplier]),
      builder: (context, _) {
        final oldSupplier = (row['latest_supplier'] ?? '').toString().trim();
        final newSupplier = supplier.text.trim();
        final supplierChanged = oldSupplier.toLowerCase() != newSupplier.toLowerCase();
        final date = DateTime.tryParse((row['latest_purchase_date'] ?? '').toString());
        final dateLabel = date == null
            ? 'ရက်စွဲ မသိ'
            : '${date.year}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')}';
        final hasHistory = row['latest_buying_cost'] is num ||
            row['latest_selling_price'] is num || oldSupplier.isNotEmpty;
        return Card(
          margin: const EdgeInsets.only(bottom: 12),
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(children: [
                  const Icon(Icons.history),
                  const SizedBox(width: 8),
                  Text('နောက်ဆုံးဝယ်ယူမှု အချက်အလက်',
                      style: Theme.of(context).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.bold)),
                ]),
                const SizedBox(height: 8),
                if (hasHistory) ...[
                  Text('ရက်စွဲ: $dateLabel'),
                  Text('အရင် Supplier: ${oldSupplier.isEmpty ? 'မရှိ' : oldSupplier}'),
                  Text('အရင်ဝယ်ဈေး: ${_formatMoney(row['latest_buying_cost']).isEmpty ? 'မရှိ' : _formatMoney(row['latest_buying_cost'])} MMK'),
                  Text('အရင်ရောင်းဈေး: ${_formatMoney(row['latest_selling_price']).isEmpty ? 'မရှိ' : _formatMoney(row['latest_selling_price'])} MMK'),
                ] else
                  const Text('ဒီဆေးအတွက် အရင်ဝယ်ယူမှု မှတ်တမ်းမရှိသေးပါ။'),
                const Divider(height: 18),
                Text('ယခုထည့်မည့် အချက်အလက် ကွာခြားမှု',
                    style: Theme.of(context).textTheme.labelLarge),
                const SizedBox(height: 4),
                Text(_priceDifference('ဝယ်ဈေး', row['latest_buying_cost'], cost)),
                Text(_priceDifference('ရောင်းဈေး', row['latest_selling_price'], price)),
                Text(supplierChanged
                    ? 'Supplier: ${oldSupplier.isEmpty ? 'အသစ်' : oldSupplier} → ${newSupplier.isEmpty ? 'မရွေးရသေး' : newSupplier}'
                    : 'Supplier: မပြောင်းပါ'),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> chooseExpiryDate() async {
    final now = DateTime.now();
    final parsed = DateTime.tryParse(expiry.text.trim());
    final picked = await showDatePicker(
      context: context,
      initialDate: parsed ?? now,
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
      helpText: 'သက်တမ်းကုန်ရက် ရွေးချယ်ပါ',
      cancelText: 'မလုပ်တော့ပါ',
      confirmText: 'ရွေးမည်',
      builder: (context, child) => Theme(
        data: Theme.of(context),
        child: child!,
      ),
    );
    if (picked != null) {
      setState(() => expiry.text = '${picked.year.toString().padLeft(4, '0')}-${picked.month.toString().padLeft(2, '0')}-${picked.day.toString().padLeft(2, '0')}');
    }
  }

  @override
  void dispose() {
    for (final c in [name, barcode, minStock, qty, cost, price, expiry, supplier, category, amount, description, medicineSearch]) {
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

  String? _validatedExpiry(int year, int month, int day) {
    if (year < 2000 || year > 2100 || month < 1 || month > 12 || day < 1 || day > 31) {
      return null;
    }
    final date = DateTime(year, month, day);
    if (date.year != year || date.month != month || date.day != day) return null;
    return '${year.toString().padLeft(4, '0')}-${month.toString().padLeft(2, '0')}-${day.toString().padLeft(2, '0')}';
  }

  String? expiryText(dynamic value) {
    if (value == null) return null;
    try {
      final dt = (value as dynamic).asDateTimeLocal() as DateTime;
      return _validatedExpiry(dt.year, dt.month, dt.day);
    } catch (_) {
      // Support Excel serial dates and strict dd/mm/yyyy or yyyy-mm-dd text.
      if (value is num) {
        final serial = value.toDouble();
        if (serial > 0 && serial < 100000) {
          final dt = DateTime.utc(1899, 12, 30).add(Duration(milliseconds: (serial * 86400000).round()));
          return _validatedExpiry(dt.year, dt.month, dt.day);
        }
      }
      final raw = value.toString().trim();
      if (raw.isEmpty) return null;
      final parts = raw.split('/');
      if (parts.length == 3) {
        final day = int.tryParse(parts[0]);
        final month = int.tryParse(parts[1]);
        var year = int.tryParse(parts[2]);
        if (day != null && month != null && year != null) {
          if (year < 100) year += 2000;
          return _validatedExpiry(year, month, day);
        }
      }
      final isoMatch = RegExp(r'^(\d{4})-(\d{1,2})-(\d{1,2})').firstMatch(raw);
      if (isoMatch != null) {
        return _validatedExpiry(
          int.parse(isoMatch.group(1)!),
          int.parse(isoMatch.group(2)!),
          int.parse(isoMatch.group(3)!),
        );
      }
      final iso = DateTime.tryParse(raw);
      if (iso != null) return _validatedExpiry(iso.year, iso.month, iso.day);
      return null;
    }
  }

  double? parseNumber(dynamic value) {
    if (value == null) return null;
    if (value is FormulaCellValue) {
      return parseNumber(value.cachedValue);
    }
    var raw = value.toString().trim();
    const burmese = '၀၁၂၃၄၅၆၇၈၉';
    for (var i = 0; i < burmese.length; i++) {
      raw = raw.replaceAll(burmese[i], '$i');
    }
    raw = raw.replaceAll(',', '').replaceAll(' ', '');
    return double.tryParse(raw);
  }

  Future<void> importWorkbook() async {
    try {
      final picked = await FilePicker.platform.pickFiles(type: FileType.custom, allowedExtensions: ['xlsx', 'xls', 'csv'], withData: true);
      if (picked == null || picked.files.single.bytes == null) return;
      final bytes = picked.files.single.bytes!;
      final extension = (picked.files.single.extension ?? '').toLowerCase();
      late final Excel workbook;
      if (extension == 'csv') {
        final csvRows = const CsvToListConverter(eol: '\n').convert(utf8.decode(bytes, allowMalformed: true));
        workbook = Excel.createExcel();
        final csvSheet = workbook['Master_Sheet'];
        for (final csvRow in csvRows) {
          csvSheet.appendRow(csvRow.map((value) => TextCellValue(value?.toString().trim() ?? '')).toList());
        }
        workbook.delete('Sheet1');
      } else {
        // excel_plus detects XLSX and legacy XLS from their file signatures.
        // It also tolerates the malformed/custom number-format records that
        // caused the previous excel package to throw numFmtId errors.
        workbook = Excel.decodeBytes(bytes);
      }
      final rows = <Map<String, Object?>>[];
      final preparedProducts = workbook.tables['Products'];
      final preparedBatches = workbook.tables['Stock_Batches'];
      final master = workbook.tables['Master_Sheet'];
      final knownNames = <String>{};
      final invalidExpiryRows = <Map<String, Object?>>[];

      // Support the normalized preparation workbook produced for this app:
      // Products + Stock_Batches. Keep each stock batch separate and use
      // Current_Balance_Legacy as the opening quantity (not Opening_Qty).
      if (preparedProducts != null && preparedBatches != null) {
        final productRows = <String, Map<String, Object?>>{};
        for (var i = 1; i < preparedProducts.rows.length; i++) {
          final row = preparedProducts.rows[i];
          String cell(int index) => index < row.length
              ? row[index]?.value?.toString().trim() ?? ''
              : '';
          final medicine = cell(1);
          if (medicine.isEmpty) continue;
          final key = medicine.replaceAll(RegExp(r'\s+'), ' ').toLowerCase();
          knownNames.add(key);
          productRows[key] = {
            'source_key': '',
            'name': medicine,
            'qty': 0,
            'min': parseNumber(row.length > 3 ? row[3]?.value : null) ?? 0,
          };
        }
        for (var i = 1; i < preparedBatches.rows.length; i++) {
          final row = preparedBatches.rows[i];
          String cell(int index) => index < row.length
              ? row[index]?.value?.toString().trim() ?? ''
              : '';
          final medicine = cell(2);
          if (medicine.isEmpty) continue;
          final key = medicine.replaceAll(RegExp(r'\s+'), ' ').toLowerCase();
          knownNames.add(key);
          rows.add({
            'source_key': 'prepared:Stock_Batches:$i',
            'name': medicine,
            'cost': parseNumber(row.length > 4 ? row[4]?.value : null),
            'price': parseNumber(row.length > 5 ? row[5]?.value : null),
            'qty': parseNumber(row.length > 8 ? row[8]?.value : null) ??
                parseNumber(row.length > 6 ? row[6]?.value : null) ?? 0,
            'expiry': expiryText(row.length > 9 ? row[9]?.value : null),
            'min': productRows[key]?['min'] ?? 0,
            'supplier': cell(10).isEmpty ? null : cell(10),
          });
        }
        for (final entry in productRows.entries) {
          if (!rows.any((item) =>
              item['name'].toString().replaceAll(RegExp(r'\s+'), ' ').toLowerCase() == entry.key)) {
            rows.add(entry.value);
          }
        }
      } else if (master != null) {
        // Master_Sheet is the approved source of truth. Ignore Sheet1, Sales and Order.
        final stockSheet = master;

      void addStockRows(Sheet sheet) {
        for (var rowIndex = 1; rowIndex < sheet.rows.length; rowIndex++) {
          final row = sheet.rows[rowIndex];
          if (row.length < 15) continue;
          String cell(int i) => i < row.length ? row[i]?.value?.toString().trim() ?? '' : '';
          final medicine = cell(1);
          if (medicine.isEmpty) continue;
          final currentQty = parseNumber(row[6]?.value);
          final openingQty = parseNumber(row[5]?.value);
          final soldQty = parseNumber(row[4]?.value) ?? 0;
          final rawExpiry = row[8]?.value;
          final parsedExpiry = expiryText(rawExpiry);
          final importIndex = rows.length;
          if (rawExpiry != null && rawExpiry.toString().trim().isNotEmpty && parsedExpiry == null) {
            invalidExpiryRows.add({
              'name': medicine,
              'supplier': cell(11),
              'original': rawExpiry.toString(),
              'import_index': importIndex,
            });
          }
          rows.add({
            'source_key': 'excel:Master_Sheet:$rowIndex',
            'name': medicine,
            'cost': parseNumber(row[2]?.value),
            'price': parseNumber(row[3]?.value),
            // Use the formula's cached balance; otherwise derive Opening - Sold.
            'qty': currentQty ?? (openingQty == null ? 0 : openingQty - soldQty),
            'expiry': parsedExpiry,
            'min': parseNumber(row[10]?.value) ?? 0,
            'supplier': cell(11).isEmpty ? null : cell(11),
            'supplier_phone': cell(14).isEmpty ? null : cell(14),
          });
        }
      }

      addStockRows(stockSheet);
      } else {
        throw Exception('ဒီဖိုင်တွင် Master_Sheet မတွေ့ပါ။ Master_Sheet ပါသော Excel ဖိုင်ကို ရွေးပါ။');
      }

      // Correct invalid expiry dates manually. Cancelling any one stops the import.
      for (final invalid in invalidExpiryRows) {
        if (!mounted) return;
        final accepted = await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: const Text('သက်တမ်းကုန်ရက် မမှန်ပါ'),
            content: Text(
              'ဆေးအမည်: ${invalid['name']}\n'
              'Supplier: ${invalid['supplier']}\n'
              'Excel ရက်စွဲ: ${invalid['original']}\n\n'
              'မှန်ကန်သော သက်တမ်းကုန်ရက်ကို ကိုယ်တိုင်ရွေးချယ်ပါ။',
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('Import ပယ်ဖျက်မည်')),
              FilledButton(onPressed: () => Navigator.pop(dialogContext, true), child: const Text('ရက်စွဲရွေးမည်')),
            ],
          ),
        );
        if (accepted != true || !mounted) return;
        final picked = await showDatePicker(
          context: context,
          initialDate: DateTime.now(),
          firstDate: DateTime(2000),
          lastDate: DateTime(2100),
          helpText: 'မှန်ကန်သော သက်တမ်းကုန်ရက် ရွေးပါ',
        );
        if (picked == null) return;
        String two(int n) => n.toString().padLeft(2, '0');
        rows[invalid['import_index'] as int]['expiry'] =
            '${picked.year.toString().padLeft(4, '0')}-${two(picked.month)}-${two(picked.day)}';
      }

      final count = await DatabaseHelper.instance.importCatalogue(rows);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(
        'Master_Sheet မှ Stock Batch $count တန်းကို Import ပြီးပါပြီ။ ထပ် Import လုပ်လည်း Stock ထပ်မပေါင်းပါ။'
      )));
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Excel Import မအောင်မြင်ပါ: $e')));
    }
  }


  Future<void> scanBarcode({required bool medicineRegistration}) async {
    final value = await Navigator.push<String>(
      context,
      MaterialPageRoute(builder: (_) => const BarcodeScannerScreen()),
    );
    if (!mounted || value == null || value.trim().isEmpty) return;
    final scanned = value.trim();
    if (medicineRegistration) {
      setState(() => barcode.text = scanned);
      return;
    }

    final selected = await DatabaseHelper.instance.productByAnyBarcode(scanned);
    if (!mounted) return;
    if (selected != null) {
      medicineRows = [
        ...medicineRows.where((row) => row['id'] != selected['id']),
        selected,
      ];
      _selectMedicine(selected);
    } else {
      setState(() {
        productId = null;
        medicineSearch.text = scanned;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('ဒီ Barcode ကို ဆေးစာရင်းမှာ မတွေ့ပါ။ အရင် ဆေးစာရင်းထဲ ထည့်ပါ။')),
      );
    }
  }

  Future<void> scanAndLinkManufacturerBarcode() async {
    final scanned = await Navigator.push<String>(
      context,
      MaterialPageRoute(builder: (_) => const BarcodeScannerScreen()),
    );
    if (!mounted || scanned == null || scanned.trim().isEmpty) return;
    final rows = await DatabaseHelper.instance.products('');
    if (!mounted) return;
    int? selectedId;
    String medicineQuery = '';
    final medicineSearchController = TextEditingController();
    final chosen = await showDialog<int>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, refreshDialog) {
          final query = medicineQuery.trim().toLowerCase();
          final filteredRows = rows.where((row) =>
            (row['name'] ?? '').toString().toLowerCase().contains(query) ||
            (row['barcode'] ?? '').toString().toLowerCase().contains(query) ||
            (row['manufacturer_barcodes'] ?? '').toString().toLowerCase().contains(query)
          ).toList();
          return AlertDialog(
            title: const Text('မူရင်း Barcode ကို ဆေးအမည်နှင့် ချိတ်ရန်'),
            content: SizedBox(
              width: 420,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text('Scan ဖတ်ထားသော Barcode'),
                  SelectableText(scanned.trim(), style: const TextStyle(fontWeight: FontWeight.bold)),
                  const SizedBox(height: 12),
                  TextField(
                    controller: medicineSearchController,
                    autofocus: true,
                    onChanged: (value) => refreshDialog(() => medicineQuery = value),
                    decoration: InputDecoration(
                      labelText: 'ဆေးအမည် ရှာရန်',
                      hintText: 'ဆေးနာမည် သို့မဟုတ် Barcode ရိုက်ရှာပါ',
                      prefixIcon: const Icon(Icons.search),
                      suffixIcon: medicineQuery.isEmpty ? null : IconButton(
                        tooltip: 'ရှင်းရန်',
                        onPressed: () {
                          medicineSearchController.clear();
                          refreshDialog(() => medicineQuery = '');
                        },
                        icon: const Icon(Icons.clear),
                      ),
                      border: const OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text('တွေ့ရှိသောဆေး ${filteredRows.length} မျိုး'),
                  const SizedBox(height: 4),
                  SizedBox(
                    height: 280,
                    child: filteredRows.isEmpty
                      ? const Center(child: Text('ရှာတွေ့သောဆေးမရှိပါ'))
                      : ListView.builder(
                          itemCount: filteredRows.length,
                          itemBuilder: (context, index) {
                            final row = filteredRows[index];
                            final id = (row['id'] as num).toInt();
                            final selected = selectedId == id;
                            return ListTile(
                              dense: true,
                              selected: selected,
                              leading: Icon(selected ? Icons.radio_button_checked : Icons.radio_button_unchecked),
                              title: Text(row['name'].toString(), maxLines: 2, overflow: TextOverflow.ellipsis),
                              subtitle: Text('လက်ကျန် ${row['qty']}'),
                              onTap: () => refreshDialog(() => selectedId = id),
                            );
                          },
                        ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('မလုပ်တော့ပါ')),
              FilledButton(
                onPressed: selectedId == null ? null : () => Navigator.pop(dialogContext, selectedId),
                child: const Text('ဆေးနှင့်ချိတ်ပြီး Save'),
              ),
            ],
          );
        },
      ),
    );
    medicineSearchController.dispose();
    if (chosen == null || !mounted) return;
    try {
      await DatabaseHelper.instance.linkManufacturerBarcode(productId: chosen, barcode: scanned);
      if (!mounted) return;
      final product = rows.firstWhere((row) => row['id'] == chosen);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('${product['name']} နှင့် Barcode ချိတ်ဆက်သိမ်းပြီးပါပြီ')));
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Barcode ချိတ်မရပါ: $e')));
    }
  }

  Future<void> generateCodesForExistingMedicines() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Barcode မရှိသော ဆေးများအတွက် QR Code ထုတ်မည်'),
        content: const Text(
          'လက်ရှိဆေးစာရင်းထဲက Barcode / QR မရှိသေးသော ဆေးတိုင်းအတွက် HEIN ကိုယ်ပိုင် Code တစ်ခုစီ ထုတ်ပေးပါမည်။ ဆေးအမည်၊ ဈေးနှုန်း၊ လက်ကျန်နှင့် သက်တမ်းရက်များကို မပြောင်းပါ။',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('မလုပ်တော့ပါ')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, true), child: const Text('ထုတ်ပေးမည်')),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      final count = await DatabaseHelper.instance.generateMissingMedicineCodes();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(count == 0
          ? 'Barcode မရှိသော ဆေး မတွေ့ပါ။'
          : 'ဆေး $count မျိုးအတွက် HEIN Code ထုတ်ပေးပြီးပါပြီ။ QR စာရင်းကို ဖွင့်နေပါသည်။')),
      );
      await Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => const MedicineQrCodesScreen()),
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('QR Code ထုတ်မရပါ: $e')));
      }
    }
  }

  Future<void> save() async {
    if (busy) return;
    setState(() => busy = true);
    try {
      if (widget.mode == 'Medicines') {
        if (name.text.trim().isEmpty) throw Exception('ဆေးအမည် ဖြည့်ပါ');
        final manufacturerCode = barcode.text.trim();
        final newProductId = await DatabaseHelper.instance.addProduct(
          name: name.text,
          barcode: null,
          minStock: double.tryParse(minStock.text) ?? 0,
          generateBarcodeIfMissing: true,
        );
        if (manufacturerCode.isNotEmpty) {
          await DatabaseHelper.instance.linkManufacturerBarcode(productId: newProductId, barcode: manufacturerCode);
        }
        if (mounted) {
          final savedRows = await DatabaseHelper.instance.products('');
          final savedProduct = savedRows.firstWhere((row) => row['id'] == newProductId);
          final generatedCode = savedProduct['barcode']?.toString() ?? '';
          if (generatedCode.isNotEmpty) {
            await showDialog<void>(
              context: context,
              builder: (dialogContext) => AlertDialog(
                title: const Text('ဆေးအတွက် ကိုယ်ပိုင် QR Code'),
                content: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    QrImageView(data: generatedCode, version: QrVersions.auto, size: 220),
                    const SizedBox(height: 12),
                    SelectableText(generatedCode, textAlign: TextAlign.center),
                    const SizedBox(height: 8),
                    const Text('ဒီ QR Code ကို သိမ်းထားပါ။ နောက်တစ်ကြိမ် Scan လုပ်လျှင် ဒီဆေးကို ရှာတွေ့ပါမယ်။', textAlign: TextAlign.center),
                  ],
                ),
                actions: [
                  TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('ပြီးပါပြီ')),
                ],
              ),
            );
          }
        }
      } else if (widget.mode == 'Purchases') {
        if (productId == null) throw Exception('ဆေးရွေးပါ');
        final purchaseQty = double.parse(qty.text);
        final purchaseCost = double.parse(cost.text);
        final sellingPrice = double.parse(price.text);
        if (purchaseQty <= 0 || purchaseCost < 0 || sellingPrice < 0) throw Exception('အရေအတွက်နှင့် ဈေးနှုန်း မှန်ကန်စွာ ဖြည့်ပါ');
        await DatabaseHelper.instance.receiveStock(productId: productId!, qty: purchaseQty, cost: purchaseCost, price: sellingPrice, expiry: expiry.text.trim().isEmpty ? null : expiry.text.trim(), supplier: supplier.text.trim());
      } else if (widget.mode == 'Sales') {
        if (productId == null) throw Exception('ဆေးရွေးပါ');
        final saleQty = double.parse(qty.text);
        final salePrice = double.parse(price.text);
        if (saleQty <= 0 || salePrice < 0) throw Exception('အရေအတွက်နှင့် ရောင်းဈေး မှန်ကန်စွာ ဖြည့်ပါ');
        final result = await DatabaseHelper.instance.sell(productId: productId!, qty: saleQty, price: salePrice);
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('ဘောင်ချာ: ${result['receipt']} | စုစုပေါင်း: ${result['total']} MMK')));
        Navigator.pop(context, true);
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

  Widget field(TextEditingController c, String label, {TextInputType type = TextInputType.text, ValueChanged<String>? onChanged}) => Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: TextField(controller: c, keyboardType: type, onChanged: onChanged, decoration: InputDecoration(labelText: label, border: const OutlineInputBorder())),
  );

  @override
  Widget build(BuildContext context) {
    if (widget.mode == 'Sales') return const MultiSaleScreen();
    if (widget.mode == 'Reports') return reportPage();
    if (widget.mode == 'Expenses') {
      return Scaffold(
        appBar: AppBar(title: Text(title)),
        body: ListView(padding: const EdgeInsets.all(18), children: [
          field(category, 'အသုံးစရိတ်အမျိုးအစား'),
          field(amount, 'ငွေပမာဏ (MMK)', type: TextInputType.number),
          field(description, 'မှတ်ချက်'),
          const SizedBox(height: 8),
          FilledButton.icon(
            onPressed: busy ? null : save,
            icon: const Icon(Icons.save),
            label: Text(busy ? 'သိမ်းဆည်းနေသည်...' : 'အသုံးစရိတ် သိမ်းမည်'),
          ),
          const Divider(height: 32),
          Text('အသုံးစရိတ်မှတ်တမ်း',
              style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 8),
          expenseHistory(),
        ]),
      );
    }
    return Scaffold(
      appBar: AppBar(title: Text(title)),
      body: ListView(padding: const EdgeInsets.all(18), children: [
        if (widget.mode == 'Medicines') ...[
          OutlinedButton.icon(onPressed: importWorkbook, icon: const Icon(Icons.file_upload_outlined), label: const Text('Excel မှ ဆေးစာရင်း Import လုပ်ရန်')),
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: generateCodesForExistingMedicines,
            icon: const Icon(Icons.qr_code_2),
            label: const Text('ရှိပြီးသား Barcode မရှိသော ဆေးများအတွက် Code ထုတ်ရန်'),
          ),
          const SizedBox(height: 12),
          OutlinedButton.icon(onPressed: scanAndLinkManufacturerBarcode, icon: const Icon(Icons.qr_code_scanner), label: const Text('ရှိပြီးသားဆေးအတွက် မူရင်း Barcode Scan ဖတ်ပြီး ချိတ်ရန်')),
          const SizedBox(height: 8),
          field(name, 'ဆေးအမည် *'),
          Row(children: [
            Expanded(child: field(barcode, 'Barcode / QR နံပါတ်')),
            const SizedBox(width: 8),
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: IconButton.filledTonal(
                tooltip: 'Barcode / QR Scan',
                onPressed: () => scanBarcode(medicineRegistration: true),
                icon: const Icon(Icons.qr_code_scanner),
              ),
            ),
          ]),
          field(minStock, 'အနည်းဆုံးလက်ကျန်', type: TextInputType.number),
        ] else if (widget.mode == 'Sales' || widget.mode == 'Purchases') ...[
          FutureBuilder<List<Map<String, Object?>>>(
            future: DatabaseHelper.instance.products(''),
            builder: (context, snapshot) {
              if (snapshot.connectionState == ConnectionState.waiting && medicineRows.isEmpty) {
                return const LinearProgressIndicator();
              }
              if (snapshot.hasError) {
                return Text('ဆေးစာရင်း ဖတ်မရပါ: ${snapshot.error}');
              }
              if (snapshot.hasData) medicineRows = snapshot.data!;
              final query = medicineSearch.text.trim().toLowerCase();
              final filtered = medicineRows.where((p) =>
                (p['name'] ?? '').toString().toLowerCase().contains(query) ||
                (p['barcode'] ?? '').toString().toLowerCase().contains(query) ||
                (p['manufacturer_barcodes'] ?? '').toString().toLowerCase().contains(query)
              ).toList();
              return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                TextField(
                  controller: medicineSearch,
                  onChanged: (value) {
                    if (widget.mode == 'Purchases') {
                      _onMedicineSearchChanged(value);
                    } else {
                      setState(() {});
                    }
                  },
                  decoration: InputDecoration(
                    labelText: 'ဆေးအမည်ရှာရန်',
                    hintText: 'ဆေးနာမည် သို့မဟုတ် Barcode ရိုက်ရှာပါ',
                    prefixIcon: const Icon(Icons.search),
                    suffixIcon: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          tooltip: 'Barcode / QR Scan',
                          onPressed: () => scanBarcode(medicineRegistration: false),
                          icon: const Icon(Icons.qr_code_scanner),
                        ),
                        if (medicineSearch.text.isNotEmpty)
                          IconButton(
                            icon: const Icon(Icons.clear),
                            onPressed: () { medicineSearch.clear(); setState(() {}); },
                          ),
                      ],
                    ),
                    border: const OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 10),
                DropdownButtonFormField<int>(
                  value: filtered.any((p) => p['id'] == productId) ? productId : null,
                  isExpanded: true,
                  decoration: const InputDecoration(labelText: 'ဆေးရွေးရန်', border: OutlineInputBorder()),
                  items: filtered.map((p) => DropdownMenuItem<int>(
                    value: p['id'] as int,
                    child: Text('${p['name']} (လက်ကျန် ${p['qty']})', overflow: TextOverflow.ellipsis),
                  )).toList(),
                  onChanged: (v) {
                    final selected = medicineRows.where((p) => p['id'] == v).toList();
                    if (selected.isNotEmpty) _selectMedicine(selected.first);
                    else setState(() => productId = null);
                  },
                ),
                if (filtered.isEmpty)
                  const Padding(padding: EdgeInsets.only(top: 8), child: Text('ရှာတွေ့သော ဆေးမရှိပါ')),
                if (filtered.isNotEmpty)
                  Padding(padding: const EdgeInsets.only(top: 6), child: Text('တွေ့ရှိသောဆေး ${filtered.length} မျိုး')),
              ]);
            },
          ),
          if (widget.mode == 'Purchases' && productId != null)
            Builder(builder: (context) {
              final selected = medicineRows.where((p) => p['id'] == productId).toList();
              if (selected.isEmpty) return const SizedBox.shrink();
              return _purchaseHistoryCard(selected.first);
            }),
          const SizedBox(height: 12),
          field(qty, 'အရေအတွက်', type: const TextInputType.numberWithOptions(decimal: true), onChanged: widget.mode == 'Sales' ? (_) => setState(() {}) : null),
          if (widget.mode == 'Purchases') ...[
            field(cost, 'တစ်ခုဝယ်ဈေး (MMK)', type: TextInputType.number),
            field(price, 'တစ်ခုရောင်းဈေး (MMK)', type: TextInputType.number),
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: TextField(
                controller: expiry,
                readOnly: true,
                onTap: chooseExpiryDate,
                decoration: const InputDecoration(
                  labelText: 'သက်တမ်းကုန်ရက်',
                  hintText: 'ရက်စွဲရွေးရန် နှိပ်ပါ',
                  border: OutlineInputBorder(),
                  suffixIcon: Icon(Icons.calendar_month_outlined),
                ),
              ),
            ),
            field(supplier, 'Supplier'),
          ] else ...[
            if (productId != null)
              Builder(builder: (context) {
                final selected = medicineRows.where((p) => p['id'] == productId).toList();
                final sellingPrice = selected.isEmpty ? 0.0 : (selected.first['price'] as num?)?.toDouble() ?? 0.0;
                return Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Card(color: Theme.of(context).colorScheme.secondaryContainer, child: ListTile(
                    leading: const Icon(Icons.sell_outlined),
                    title: const Text('သတ်မှတ်ရောင်းဈေး'),
                    subtitle: Text(sellingPrice > 0 ? '${sellingPrice.toStringAsFixed(0)} MMK' : 'ရောင်းဈေး မသတ်မှတ်ရသေးပါ'),
                  )),
                );
              }),
            field(price, 'တစ်ခုရောင်းဈေး (MMK)', type: TextInputType.number, onChanged: (_) => setState(() {})),
            Card(
              color: Theme.of(context).colorScheme.primaryContainer,
              child: ListTile(
                leading: const Icon(Icons.calculate_outlined),
                title: const Text('ရောင်းရငွေ စုစုပေါင်း'),
                subtitle: Text('${qty.text.isEmpty ? '0' : qty.text} ခု × ${price.text.isEmpty ? '0' : price.text} MMK'),
                trailing: Text('${saleTotal.toStringAsFixed(0)} MMK', style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold)),
              ),
            ),
          ],
        ] else ...[],
        const SizedBox(height: 8),
        FilledButton.icon(onPressed: busy ? null : save, icon: const Icon(Icons.save), label: Text(busy ? 'သိမ်းဆည်းနေသည်...' : 'သိမ်းမည်')),
      ]),
    );
  }

  Widget expenseHistory() => FutureBuilder<List<Map<String, Object?>>>(
    future: DatabaseHelper.instance.expenseHistory(),
    builder: (context, snapshot) {
      if (snapshot.connectionState != ConnectionState.done) {
        return const Padding(
          padding: EdgeInsets.all(20),
          child: Center(child: CircularProgressIndicator()),
        );
      }
      if (snapshot.hasError) {
        return Text('အသုံးစရိတ်မှတ်တမ်း ဖတ်မရပါ: ${snapshot.error}');
      }
      final rows = snapshot.data ?? [];
      if (rows.isEmpty) {
        return const Card(
          child: Padding(
            padding: EdgeInsets.all(16),
            child: Text('အသုံးစရိတ်မှတ်တမ်း မရှိသေးပါ'),
          ),
        );
      }
      double total = 0;
      for (final row in rows) {
        total += (row['amount'] as num?)?.toDouble() ?? 0;
      }
      String two(int n) => n.toString().padLeft(2, '0');
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Card(
          child: ListTile(
            leading: const Icon(Icons.account_balance_wallet_outlined),
            title: const Text('အသုံးစရိတ် စုစုပေါင်း'),
            subtitle: Text('${rows.length} ကြိမ်'),
            trailing: Text('${total.toStringAsFixed(0)} MMK',
                style: const TextStyle(fontWeight: FontWeight.bold)),
          ),
        ),
        for (final row in rows)
          Builder(builder: (context) {
            final timestamp = DateTime.tryParse((row['local_created_at'] ?? '').toString());
            final dateLabel = timestamp == null
                ? 'ရက်စွဲမသိ'
                : '${timestamp.year}-${two(timestamp.month)}-${two(timestamp.day)}';
            final timeLabel = timestamp == null
                ? '--:--'
                : '${two(timestamp.hour)}:${two(timestamp.minute)}';
            final amountValue = (row['amount'] as num?)?.toDouble() ?? 0;
            final note = (row['description'] ?? '').toString().trim();
            return Card(
              child: ListTile(
                leading: const Icon(Icons.receipt_long_outlined),
                title: Text((row['category'] ?? 'အမျိုးအစားမသတ်မှတ်').toString()),
                subtitle: Text('$dateLabel  •  $timeLabel'
                    '${note.isEmpty ? '' : '\nမှတ်ချက်: $note'}'),
                isThreeLine: note.isNotEmpty,
                trailing: Text('${amountValue.toStringAsFixed(0)} MMK',
                    style: const TextStyle(fontWeight: FontWeight.w600)),
              ),
            );
          }),
      ]);
    },
  );

  Widget reportPage() => Scaffold(
    appBar: AppBar(title: const Text('အစီရင်ခံစာ')),
    body: FutureBuilder<Map<String, double>>(
      future: DatabaseHelper.instance.report(),
      builder: (context, s) {
        if (s.connectionState != ConnectionState.done) {
          return const Center(child: CircularProgressIndicator());
        }
        if (s.hasError || !s.hasData) {
          return Center(child: Text('အစီရင်ခံစာ ဖတ်မရပါ: ${s.error ?? ''}'));
        }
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
          reportTile('လစဉ်ဝယ်ယူမှု', r['monthPurchases']!),
          reportTile('လစဉ်အသုံးစရိတ်', r['monthExpenses']!),
          reportTile('လစဉ် အသုံးစရိတ်နုတ်ပြီး အမြတ်', r['monthProfit']! - r['monthExpenses']!),
          const Divider(height: 28),
          Text('ယခုလ အရောင်းမှတ်တမ်းအသေးစိတ်',
              style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 8),
          FutureBuilder<List<Map<String, Object?>>>(
            future: DatabaseHelper.instance.monthlySalesDetails(),
            builder: (context, detailSnapshot) {
              if (detailSnapshot.connectionState != ConnectionState.done) {
                return const Padding(
                  padding: EdgeInsets.all(20),
                  child: Center(child: CircularProgressIndicator()),
                );
              }
              if (detailSnapshot.hasError) {
                return Text('အရောင်းမှတ်တမ်း ဖတ်မရပါ: ${detailSnapshot.error}');
              }
              final rows = detailSnapshot.data ?? [];
              if (rows.isEmpty) {
                return const Card(
                  child: Padding(
                    padding: EdgeInsets.all(16),
                    child: Text('ယခုလအတွင်း အရောင်းမှတ်တမ်း မရှိသေးပါ'),
                  ),
                );
              }
              final grouped = <int, List<Map<String, Object?>>>{};
              for (final row in rows) {
                final id = (row['sale_id'] as num).toInt();
                grouped.putIfAbsent(id, () => []).add(row);
              }
              return Column(
                children: grouped.entries.map((entry) {
                  final items = entry.value;
                  final sale = items.first;
                  final timestamp = DateTime.tryParse(
                    (sale['local_created_at'] ?? '').toString(),
                  );
                  String two(int value) => value.toString().padLeft(2, '0');
                  final dateLabel = timestamp == null
                      ? 'ရက်စွဲမသိ'
                      : '${timestamp.year}-${two(timestamp.month)}-${two(timestamp.day)}';
                  final timeLabel = timestamp == null
                      ? '--:--'
                      : '${two(timestamp.hour)}:${two(timestamp.minute)}';
                  final total = (sale['sale_total'] as num?)?.toDouble() ?? 0;
                  return Card(
                    child: ExpansionTile(
                      key: PageStorageKey('monthly-sale-${entry.key}'),
                      title: Text('$dateLabel  •  $timeLabel',
                          style: const TextStyle(fontWeight: FontWeight.w600)),
                      subtitle: Text(
                        '${sale['receipt_number'] ?? ''}  |  ${total.toStringAsFixed(0)} MMK',
                      ),
                      children: [
                        for (final item in items)
                          ListTile(
                            dense: true,
                            title: Text('${item['product_name'] ?? 'ဆေးအမည်မသိ'}'),
                            subtitle: Text(
                              'အရေအတွက်: ${item['qty']} × ${((item['unit_price'] as num?)?.toDouble() ?? 0).toStringAsFixed(0)} MMK',
                            ),
                            trailing: Text(
                              '${((item['line_total'] as num?)?.toDouble() ?? 0).toStringAsFixed(0)} MMK',
                              style: const TextStyle(fontWeight: FontWeight.w600),
                            ),
                          ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                          child: Align(
                            alignment: Alignment.centerRight,
                            child: Text('ဘောင်ချာစုစုပေါင်း: ${total.toStringAsFixed(0)} MMK'),
                          ),
                        ),
                      ],
                    ),
                  );
                }).toList(),
              );
            },
          ),
          const Divider(height: 28),
          Text('လက်ရှိ Stock တန်ဖိုး', style: Theme.of(context).textTheme.titleLarge),
          reportTile('လက်ကျန်အရေအတွက်', r['stockQty']!),
          reportTile('ဝယ်ဈေးအခြေခံ Stock တန်ဖိုး', r['stockValue']!),
          const Padding(
            padding: EdgeInsets.only(top: 12),
            child: Text('မှတ်ချက် - အမြတ်ကို ရောင်းချခဲ့သော Batch တစ်ခုချင်းစီ၏ ဝယ်ဈေးအပေါ်တွက်ချက်ထားသည်။'),
          ),
        ]);
      },
    ),
  );

  Widget reportTile(String label, double value) => Card(child: ListTile(title: Text(label), trailing: Text('${value.toStringAsFixed(0)} MMK', style: const TextStyle(fontWeight: FontWeight.bold))));
}

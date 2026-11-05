import 'package:flutter/material.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';
import 'package:barcode/barcode.dart' as bc;
import '../database/database_helper.dart';

class MedicineQrCodesScreen extends StatefulWidget {
  const MedicineQrCodesScreen({super.key});

  @override
  State<MedicineQrCodesScreen> createState() => _MedicineQrCodesScreenState();
}

class _MedicineQrCodesScreenState extends State<MedicineQrCodesScreen> {
  final search = TextEditingController();
  bool _printing = false;

  Future<List<Map<String, Object?>>> _loadRows() async {
    final rows = await DatabaseHelper.instance.products(search.text.trim());
    return rows.where((row) => (row['barcode'] ?? '').toString().trim().isNotEmpty).toList();
  }

  Future<void> _printAll() async {
    if (_printing) return;
    setState(() => _printing = true);
    try {
      // Always print the complete list, not only the currently filtered search results.
      final rows = await DatabaseHelper.instance.products('');
      final medicines = rows
          .where((row) => (row['barcode'] ?? '').toString().trim().isNotEmpty)
          .toList()
        ..sort((a, b) => (a['name'] ?? '').toString().compareTo((b['name'] ?? '').toString()));

      if (medicines.isEmpty) {
        throw Exception('Barcode ရှိသော ဆေး မတွေ့ပါ။ Code အရင်ထုတ်ပေးပါ။');
      }

      final document = pw.Document();
      for (var start = 0; start < medicines.length; start += 50) {
        final pageRows = medicines.skip(start).take(50).toList();
        final cells = <pw.Widget>[];
        for (var i = 0; i < 50; i++) {
          if (i >= pageRows.length) {
            cells.add(pw.Container(height: 27.8 * PdfPageFormat.mm));
            continue;
          }
          final row = pageRows[i];
          final name = (row['name'] ?? '').toString();
          final code = row['barcode'].toString();
          cells.add(
            pw.Container(
              height: 27.8 * PdfPageFormat.mm,
              padding: const pw.EdgeInsets.symmetric(horizontal: 2, vertical: 2),
              decoration: pw.BoxDecoration(border: pw.Border.all(color: PdfColors.grey500, width: 0.35)),
              child: pw.Column(
                mainAxisAlignment: pw.MainAxisAlignment.spaceEvenly,
                children: [
                  pw.Text(name, maxLines: 2, textAlign: pw.TextAlign.center,
                    style: pw.TextStyle(fontSize: 6.5, fontWeight: pw.FontWeight.bold),
                    overflow: pw.TextOverflow.clip),
                  pw.BarcodeWidget(
                    barcode: bc.Barcode.qrCode(),
                    data: code,
                    width: 11 * PdfPageFormat.mm,
                    height: 11 * PdfPageFormat.mm,
                    drawText: false,
                  ),
                  pw.BarcodeWidget(
                    barcode: bc.Barcode.code128(),
                    data: code,
                    width: 34 * PdfPageFormat.mm,
                    height: 5 * PdfPageFormat.mm,
                    drawText: false,
                  ),
                  pw.Text(code, maxLines: 1, textAlign: pw.TextAlign.center,
                    style: const pw.TextStyle(fontSize: 5.5)),
                ],
              ),
            ),
          );
        }

        document.addPage(
          pw.Page(
            pageFormat: PdfPageFormat.a4,
            margin: const pw.EdgeInsets.fromLTRB(5 * PdfPageFormat.mm, 5 * PdfPageFormat.mm, 5 * PdfPageFormat.mm, 5 * PdfPageFormat.mm),
            build: (_) => pw.Table(
              columnWidths: {for (var i = 0; i < 5; i++) i: const pw.FlexColumnWidth()},
              children: List.generate(10, (rowIndex) {
                return pw.TableRow(
                  children: List.generate(5, (colIndex) => cells[rowIndex * 5 + colIndex]),
                );
              }),
            ),
          ),
        );
      }

      await Printing.layoutPdf(
        onLayout: (_) async => document.save(),
        name: 'Hein_Pharmacy_QR_Barcode_Labels.pdf',
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${medicines.length} မျိုးအတွက် Label ${(medicines.length / 50).ceil()} မျက်နှာစာ ပြင်ဆင်ပြီးပါပြီ')),
        );
      }
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Label ထုတ်မရပါ: $e')));
    } finally {
      if (mounted) setState(() => _printing = false);
    }
  }

  Future<void> _printOne(Map<String, Object?> row) async {
    try {
      final code = row['barcode'].toString();
      final document = pw.Document();
      document.addPage(pw.Page(
        pageFormat: PdfPageFormat(80 * PdfPageFormat.mm, 100 * PdfPageFormat.mm),
        margin: const pw.EdgeInsets.all(4 * PdfPageFormat.mm),
        build: (_) => pw.Center(child: pw.Column(
          mainAxisAlignment: pw.MainAxisAlignment.center,
          children: [
            pw.Text((row['name'] ?? '').toString(), textAlign: pw.TextAlign.center,
              style: pw.TextStyle(fontSize: 16, fontWeight: pw.FontWeight.bold)),
            pw.SizedBox(height: 8),
            pw.BarcodeWidget(barcode: bc.Barcode.qrCode(), data: code, width: 42 * PdfPageFormat.mm, height: 42 * PdfPageFormat.mm, drawText: false),
            pw.SizedBox(height: 8),
            pw.BarcodeWidget(barcode: bc.Barcode.code128(), data: code, width: 65 * PdfPageFormat.mm, height: 15 * PdfPageFormat.mm, drawText: false),
            pw.SizedBox(height: 5),
            pw.Text(code, style: const pw.TextStyle(fontSize: 11)),
          ],
        )),
      ));
      await Printing.layoutPdf(onLayout: (_) async => document.save(), name: 'HEIN-$code.pdf');
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Print မလုပ်နိုင်ပါ: $e')));
    }
  }

  @override
  void dispose() {
    search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('ဆေး QR / Barcode စာရင်း')),
      body: Column(children: [
        Padding(
          padding: const EdgeInsets.all(12),
          child: Column(children: [
            TextField(
              controller: search,
              onChanged: (_) => setState(() {}),
              decoration: const InputDecoration(
                labelText: 'ဆေးအမည် / HEIN Code ရှာရန်',
                prefixIcon: Icon(Icons.search),
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 10),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: _printing ? null : _printAll,
                icon: _printing
                    ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.print),
                label: Text(_printing ? 'PDF ပြင်ဆင်နေသည်...' : 'A4 စာရွက်ဖြင့် အားလုံး Print ထုတ်ရန် (တစ်ရွက် ၅၀ ခု)'),
              ),
            ),
            const Text('A4 တစ်မျက်နှာလျှင် ၅ ကော်လံ × ၁၀ တန်း၊ QR + Barcode + Code ပါဝင်သည်။'),
          ]),
        ),
        Expanded(
          child: FutureBuilder<List<Map<String, Object?>>>(
            future: _loadRows(),
            builder: (context, snapshot) {
              if (snapshot.connectionState == ConnectionState.waiting) return const Center(child: CircularProgressIndicator());
              if (snapshot.hasError) return Center(child: Text('ဆေးစာရင်း ဖတ်မရပါ: ${snapshot.error}'));
              final rows = snapshot.data ?? [];
              if (rows.isEmpty) return const Center(child: Text('QR / Barcode ရှိသော ဆေး မတွေ့ပါ'));
              return ListView.builder(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 16),
                itemCount: rows.length,
                itemBuilder: (context, index) {
                  final row = rows[index];
                  final code = row['barcode'].toString();
                  return Card(child: ListTile(
                    leading: SizedBox(width: 52, height: 52, child: pwPlaceholderQr(code)),
                    title: Text((row['name'] ?? '').toString()),
                    subtitle: Text(code),
                    trailing: IconButton(icon: const Icon(Icons.print), onPressed: () => _printOne(row)),
                  ));
                },
              );
            },
          ),
        ),
      ]),
    );
  }

  Widget pwPlaceholderQr(String code) => BarcodePreview(data: code);
}

class BarcodePreview extends StatelessWidget {
  final String data;
  const BarcodePreview({super.key, required this.data});

  @override
  Widget build(BuildContext context) => Container(
    alignment: Alignment.center,
    decoration: BoxDecoration(border: Border.all(color: Colors.black12), borderRadius: BorderRadius.circular(6)),
    child: const Icon(Icons.qr_code_2, size: 38),
  );
}

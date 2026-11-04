import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';
import 'package:qr_flutter/qr_flutter.dart';
import '../database/database_helper.dart';

class MedicineQrCodesScreen extends StatefulWidget {
  const MedicineQrCodesScreen({super.key});

  @override
  State<MedicineQrCodesScreen> createState() => _MedicineQrCodesScreenState();
}

class _MedicineQrCodesScreenState extends State<MedicineQrCodesScreen> {
  final search = TextEditingController();
  final Map<int, GlobalKey> _labelKeys = {};

  Future<void> _printLabel(Map<String, Object?> row) async {
    final id = row['id'] as int;
    final key = _labelKeys[id];
    final context = key?.currentContext;
    if (context == null) return;
    try {
      final boundary = context.findRenderObject() as RenderRepaintBoundary;
      final ui.Image image = await boundary.toImage(pixelRatio: 3);
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      image.dispose();
      if (data == null) throw Exception('Label ပုံဖန်တီးမရပါ');
      final bytes = data.buffer.asUint8List();
      final document = pw.Document();
      document.addPage(pw.Page(
        pageFormat: PdfPageFormat(80 * PdfPageFormat.mm, 100 * PdfPageFormat.mm),
        margin: const pw.EdgeInsets.all(4 * PdfPageFormat.mm),
        build: (_) => pw.Center(child: pw.Image(pw.MemoryImage(bytes), fit: pw.BoxFit.contain)),
      ));
      await Printing.layoutPdf(onLayout: (_) async => document.save(), name: 'HEIN-${row['name']}.pdf');
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(this.context).showSnackBar(SnackBar(content: Text('Print မလုပ်နိုင်ပါ: $e')));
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
      appBar: AppBar(title: const Text('ဆေး QR Code စာရင်း')),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(12),
            child: TextField(
              controller: search,
              onChanged: (_) => setState(() {}),
              decoration: const InputDecoration(
                labelText: 'ဆေးအမည် / HEIN Code ရှာရန်',
                prefixIcon: Icon(Icons.search),
                border: OutlineInputBorder(),
              ),
            ),
          ),
          Expanded(
            child: FutureBuilder<List<Map<String, Object?>>>(
              future: DatabaseHelper.instance.products(search.text.trim()),
              builder: (context, snapshot) {
                if (snapshot.connectionState == ConnectionState.waiting) {
                  return const Center(child: CircularProgressIndicator());
                }
                if (snapshot.hasError) {
                  return Center(child: Text('ဆေးစာရင်း ဖတ်မရပါ: ${snapshot.error}'));
                }
                final rows = (snapshot.data ?? [])
                    .where((row) => (row['barcode'] ?? '').toString().trim().isNotEmpty)
                    .toList();
                if (rows.isEmpty) {
                  return const Center(child: Text('QR Code ရှိသော ဆေး မတွေ့ပါ'));
                }
                return ListView.builder(
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 16),
                  itemCount: rows.length,
                  itemBuilder: (context, index) {
                    final row = rows[index];
                    final code = row['barcode'].toString();
                    final id = row['id'] as int;
                    final key = _labelKeys.putIfAbsent(id, () => GlobalKey());
                    return Card(
                      child: Padding(
                        padding: const EdgeInsets.all(10),
                        child: Column(children: [
                          RepaintBoundary(
                            key: key,
                            child: Container(
                              width: 260,
                              color: Colors.white,
                              padding: const EdgeInsets.all(12),
                              child: Column(mainAxisSize: MainAxisSize.min, children: [
                                Text(row['name']?.toString() ?? '', textAlign: TextAlign.center, style: const TextStyle(color: Colors.black, fontSize: 18, fontWeight: FontWeight.bold)),
                                const SizedBox(height: 8),
                                QrImageView(data: code, version: QrVersions.auto, size: 170, backgroundColor: Colors.white),
                                const SizedBox(height: 6),
                                Text(code, textAlign: TextAlign.center, style: const TextStyle(color: Colors.black, fontSize: 13)),
                              ]),
                            ),
                          ),
                          const SizedBox(height: 8),
                          Row(children: [
                            Expanded(child: Text('လက်ကျန်: ${row['qty'] ?? 0}')),
                            FilledButton.tonalIcon(onPressed: () => _printLabel(row), icon: const Icon(Icons.print), label: const Text('ဒီဆေးကို Print ထုတ်ရန်')),
                          ]),
                        ]),
                      ),
                    );
                  },
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

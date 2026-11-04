import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';
import '../database/database_helper.dart';

class MedicineQrCodesScreen extends StatefulWidget {
  const MedicineQrCodesScreen({super.key});

  @override
  State<MedicineQrCodesScreen> createState() => _MedicineQrCodesScreenState();
}

class _MedicineQrCodesScreenState extends State<MedicineQrCodesScreen> {
  final search = TextEditingController();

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
                    return Card(
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Row(
                          children: [
                            QrImageView(data: code, version: QrVersions.auto, size: 112),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(row['name']?.toString() ?? '', style: const TextStyle(fontWeight: FontWeight.bold)),
                                  const SizedBox(height: 6),
                                  SelectableText(code),
                                  const SizedBox(height: 6),
                                  Text('လက်ကျန်: ${row['qty'] ?? 0}'),
                                ],
                              ),
                            ),
                          ],
                        ),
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

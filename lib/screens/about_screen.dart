import 'package:flutter/material.dart';

class AboutScreen extends StatelessWidget {
  const AboutScreen({super.key});

  static const _green = Color(0xFF087F3E);
  static const _darkGreen = Color(0xFF075B35);

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('About / အကြောင်း')),
        body: ListView(
          padding: const EdgeInsets.all(20),
          children: [
            const SizedBox(height: 22),
            Container(
              padding: const EdgeInsets.symmetric(vertical: 30, horizontal: 20),
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  colors: [Color(0xFFE8FFF1), Color(0xFFD0F7DF)],
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                ),
                borderRadius: BorderRadius.circular(24),
              ),
              child: Column(
                children: [
                  Container(
                    width: 84,
                    height: 84,
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(24),
                      boxShadow: [
                        BoxShadow(
                          color: _green.withValues(alpha: 0.14),
                          blurRadius: 18,
                          offset: const Offset(0, 8),
                        ),
                      ],
                    ),
                    child: const Icon(Icons.local_pharmacy_rounded,
                        size: 48, color: _green),
                  ),
                  const SizedBox(height: 18),
                  const Text(
                    'ဟိန်းဆေးဆိုင်',
                    style: TextStyle(
                      fontSize: 25,
                      fontWeight: FontWeight.bold,
                      color: _darkGreen,
                    ),
                  ),
                  const SizedBox(height: 6),
                  const Text(
                    'Pharmacy Management System',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Color(0xFF47745B), fontSize: 14),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 22),
            Card(
              child: ListTile(
                leading: const CircleAvatar(
                  backgroundColor: Color(0xFFE1F7E9),
                  child: Icon(Icons.code_rounded, color: _green),
                ),
                title: const Text('Developer'),
                subtitle: const Text(
                  'Developer by MinThitSarAung',
                  style: TextStyle(
                    color: _darkGreen,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
            const SizedBox(height: 12),
            Card(
              child: ListTile(
                leading: const CircleAvatar(
                  backgroundColor: Color(0xFFE1F7E9),
                  child: Icon(Icons.phone_rounded, color: _green),
                ),
                title: const Text('ဆက်သွယ်ရန်'),
                subtitle: const Text(
                  '09777429848',
                  style: TextStyle(
                    color: _darkGreen,
                    fontWeight: FontWeight.w600,
                    fontSize: 16,
                  ),
                ),
              ),
            ),
            const Center(
              child: Text(
                'ဟိန်းဆေးဆိုင်',
                style: TextStyle(color: Colors.black45, fontSize: 12),
              ),
            ),
          ],
        ),
      );
}

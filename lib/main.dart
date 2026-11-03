import 'package:flutter/material.dart';
import 'database/database_helper.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await DatabaseHelper.instance.database;
  runApp(const HeinPharmacyApp());
}

class HeinPharmacyApp extends StatelessWidget {
  const HeinPharmacyApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Hein Pharmacy',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF087F72)), useMaterial3: true),
    home: const PharmacyHome(),
  );
}

class PharmacyHome extends StatefulWidget {
  const PharmacyHome({super.key});
  @override
  State<PharmacyHome> createState() => _PharmacyHomeState();
}

class _PharmacyHomeState extends State<PharmacyHome> {
  int tab = 0;
  bool english = false;
  String search = '';
  String t(String mm, String en) => english ? en : mm;

  @override
  Widget build(BuildContext context) {
    final pages = [_dashboard(), _medicines(), _alerts()];
    return Scaffold(
      appBar: AppBar(title: Text('💊 ${t('ဟိန်းဆေးဆိုင်','Hein Pharmacy')}'), actions: [
        TextButton(onPressed: () => setState(() => english = !english), child: Text(english ? 'မြန်မာ' : 'English'))
      ]),
      body: pages[tab],
      bottomNavigationBar: NavigationBar(selectedIndex: tab, onDestinationSelected: (v) => setState(() => tab = v), destinations: [
        NavigationDestination(icon: const Icon(Icons.dashboard_outlined), label: t('ပင်မ','Home')),
        NavigationDestination(icon: const Icon(Icons.medication_outlined), label: t('ဆေးစာရင်း','Medicines')),
        NavigationDestination(icon: const Icon(Icons.notifications_outlined), label: t('သတိပေးချက်','Alerts')),
      ]),
    );
  }

  Widget _dashboard() => FutureBuilder<Map<String,int>>(
    future: DatabaseHelper.instance.summary(),
    builder: (context, s) {
      if (!s.hasData) return const Center(child: CircularProgressIndicator());
      final v=s.data!;
      return ListView(padding: const EdgeInsets.all(16), children: [
        Card(color: Theme.of(context).colorScheme.primaryContainer, child: Padding(padding: const EdgeInsets.all(20), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(t('မင်္ဂလာပါ','Welcome'), style: Theme.of(context).textTheme.titleMedium),
          Text(t('ဆေးဆိုင် စီမံခန့်ခွဲမှု','Pharmacy Management'), style: Theme.of(context).textTheme.headlineSmall),
          Text(t('အင်တာနက်မရှိဘဲ အသုံးပြုနိုင်သည်','Works offline on this device')),
        ]))),
        const SizedBox(height: 12),
        GridView.count(shrinkWrap: true, physics: const NeverScrollableScrollPhysics(), crossAxisCount: 2, childAspectRatio: 1.55, children: [
          _tile(t('ဆေးအမျိုးအစား','Medicine types'), '${v['products']}', Icons.medication),
          _tile(t('လက်ကျန်စုစုပေါင်း','Units in stock'), '${v['units']}', Icons.inventory_2),
          _tile(t('Stock နည်း','Low stock'), '${v['low']}', Icons.warning_amber),
          _tile(t('Expiry သတိပေး','Expiry alerts'), '${v['expiry']}', Icons.event_busy),
        ]),
      ]);
    });

  Widget _tile(String title, String value, IconData icon) => Card(child: Padding(padding: const EdgeInsets.all(14), child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
    Icon(icon, color: const Color(0xFF087F72)), Text(value, style: const TextStyle(fontSize: 23, fontWeight: FontWeight.bold)), Text(title)
  ])));

  Widget _medicines() => Column(children: [
    Padding(padding: const EdgeInsets.all(12), child: TextField(onChanged: (v)=>setState(()=>search=v), decoration: InputDecoration(prefixIcon: const Icon(Icons.search), hintText: t('ဆေးအမည်ရှာရန်','Search medicine'), border: OutlineInputBorder(borderRadius: BorderRadius.circular(14))))),
    Expanded(child: FutureBuilder<List<Map<String,Object?>>>(
      key: ValueKey(search), future: DatabaseHelper.instance.products(search),
      builder: (context,s) {
        if (!s.hasData) return const Center(child:CircularProgressIndicator());
        if (s.data!.isEmpty) return Center(child:Text(t('ဆေးစာရင်းမရှိသေးပါ','No medicines imported yet')));
        return ListView.builder(itemCount:s.data!.length,itemBuilder:(context,i) {
          final p=s.data![i]; return ListTile(leading:const Icon(Icons.medication),title:Text('${p['name']}'),trailing:Text('${p['qty']}'));
        });
      }))
  ]);

  Widget _alerts() => FutureBuilder<List<Map<String,Object?>>>(
    future: DatabaseHelper.instance.alerts(),
    builder:(context,s) {
      if (!s.hasData) return const Center(child:CircularProgressIndicator());
      if (s.data!.isEmpty) return Center(child:Text(t('သတိပေးချက်မရှိပါ','No alerts')));
      return ListView(children:s.data!.map((a)=>ListTile(leading:const Icon(Icons.warning,color:Colors.orange),title:Text('${a['name']}'),subtitle:Text('${a['type']}'))).toList());
    });
}

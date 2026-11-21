import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:window_manager/window_manager.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:excel_plus/excel_plus.dart';
import 'package:file_picker/file_picker.dart';
import 'database/database_helper.dart';
import 'screens/operations_screen.dart';
import 'screens/suppliers_screen.dart';
import 'screens/backup_screen.dart';
import 'screens/stock_adjustment_screen.dart';
import 'screens/cloud_setup_screen.dart';
import 'screens/cloud_sync_status_screen.dart';
import 'screens/cloud_mismatch_repair_screen.dart';
import 'screens/about_screen.dart';
import 'screens/settings_screen.dart';
import 'screens/patient_management_screen.dart';

const supabaseUrl = String.fromEnvironment('SUPABASE_URL');
const supabasePublishableKey = String.fromEnvironment('SUPABASE_ANON_KEY');

bool get isSupabaseConfigured =>
    supabaseUrl.isNotEmpty && supabasePublishableKey.isNotEmpty;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (Platform.isWindows) {
    await windowManager.ensureInitialized();
    const windowOptions = WindowOptions(
      size: Size(1440, 900),
      minimumSize: Size(1024, 700),
      center: true,
      title: 'Hein ဆေးဆိုင်',
    );
    await windowManager.waitUntilReadyToShow(windowOptions, () async {
      await windowManager.maximize();
      await windowManager.show();
      await windowManager.focus();
    });
  }
  // Keep the app fully usable offline when cloud configuration is absent.
  if (isSupabaseConfigured) {
    await Supabase.initialize(
      url: supabaseUrl,
      anonKey: supabasePublishableKey,
    );
  }
  await DatabaseHelper.instance.database;
  runApp(const HeinPharmacyApp());
}

class HeinPharmacyApp extends StatelessWidget {
  const HeinPharmacyApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Hein ဆေးဆိုင်',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(
      useMaterial3: true,
      scaffoldBackgroundColor: const Color(0xFFF5FFFC),
      colorScheme: ColorScheme.fromSeed(
        seedColor: const Color(0xFF16A6A6),
        brightness: Brightness.light,
      ).copyWith(
        primary: const Color(0xFF087F83),
        secondary: const Color(0xFF8DE6A5),
        tertiary: const Color(0xFF31BCE4),
        surface: const Color(0xFFF5FFFC),
      ),
      appBarTheme: const AppBarTheme(
        backgroundColor: Color(0xFFE5FFF3),
        foregroundColor: Color(0xFF075B68),
        surfaceTintColor: Colors.transparent,
      ),
      navigationBarTheme: const NavigationBarThemeData(
        backgroundColor: Color(0xFFE8FFF7),
        indicatorColor: Color(0xFFC8F5E5),
      ),
      cardTheme: CardThemeData(
        color: const Color(0xFFFFFFFF),
        surfaceTintColor: Colors.transparent,
        elevation: 1,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
        margin: const EdgeInsets.symmetric(vertical: 6),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: const Color(0xFFF5FFFC),
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
      ),
      snackBarTheme: const SnackBarThemeData(
        backgroundColor: Color(0xFF075B68),
        contentTextStyle: TextStyle(color: Colors.white),
        behavior: SnackBarBehavior.floating,
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          backgroundColor: const Color(0xFF087F83),
          foregroundColor: Colors.white,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 13),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: const Color(0xFF087F83),
          side: const BorderSide(color: Color(0xFF4DD6C7)),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        ),
      ),
      listTileTheme: const ListTileThemeData(
        iconColor: Color(0xFF087F83),
        textColor: Color(0xFF164C50),
      ),
      dividerTheme: const DividerThemeData(color: Color(0xFFD8F2EA)),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: const Color(0xFFF0FFFA),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: const BorderSide(color: Color(0xFFD2EEE6)),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: const BorderSide(color: Color(0xFFD2EEE6)),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: const BorderSide(color: Color(0xFF16A6A6), width: 1.6),
        ),
      ),
    ),
    home: isSupabaseConfigured ? const CloudSetupGate() : const PharmacyHome(),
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
  String? alertFilter;
  String t(String mm, String en) => english ? en : mm;

  void openStat(String stat) {
    if (stat == 'sales') {
      openMenu('Reports');
    } else if (stat == 'products') {
      setState(() => tab = 1);
    } else {
      setState(() {
        alertFilter = stat == 'low' ? 'Low stock' : 'Expiry:';
        tab = 2;
      });
    }
  }

  Future<void> openMenu(String route) async {
    if (route == 'Patient Management' && !isSupabaseConfigured) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('လူနာမှတ်တမ်းအသုံးပြုရန် Cloud Login လိုအပ်ပါသည်')));
      return;
    }
    if (route == 'Expiry') {
      setState(() => tab = 2);
      return;
    }
    final changed = await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (_) => route == 'About'
            ? const AboutScreen()
            : route == 'Suppliers'
                ? const SuppliersScreen()
                : route == 'Backup'
                    ? const BackupScreen()
                    : route == 'Stock Adjustment'
                        ? const StockAdjustmentScreen()
                        : route == 'Data Mismatch Repair'
                            ? const CloudMismatchRepairScreen()
                            : route == 'Cloud Sync'
                                ? const CloudSyncStatusScreen()
                                : route == 'Settings'
                                    ? const SettingsScreen()
                                    : route == 'Patient Management'
                                        ? const PatientManagementScreen()
                                        : OperationsScreen(mode: route),
      ),
    );
    if (mounted && changed == true) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final pages = [_dashboard(), _medicines(), _alerts()];
    return Scaffold(
      body: SafeArea(child: pages[tab]),
      bottomNavigationBar: NavigationBar(
        backgroundColor: const Color(0xFFE8FFF7),
        indicatorColor: const Color(0xFFC8F5E5),
        selectedIndex: tab,
        onDestinationSelected: (v) => setState(() { tab = v; if (v == 2) alertFilter = null; }),
        destinations: [
          NavigationDestination(icon: const Icon(Icons.grid_view_rounded), label: t('ပင်မ', 'Home')),
          NavigationDestination(icon: const Icon(Icons.medical_services_outlined), label: t('ဆေးစာရင်း', 'Medicines')),
          NavigationDestination(icon: const Icon(Icons.notifications_none), label: t('သတိပေးချက်', 'Alerts')),
        ],
      ),
    );
  }

  Widget _dashboard() => FutureBuilder<Map<String, int>>(
    future: DatabaseHelper.instance.summary(),
    builder: (context, s) {
      final v = s.data ?? {'products': 0, 'units': 0, 'low': 0, 'expiry': 0};
      final screenWidth = MediaQuery.sizeOf(context).width;
      final desktopLayout = screenWidth >= 1100;
      final statColumns = desktopLayout ? 4 : 2;
      final menuColumns = desktopLayout ? 6 : screenWidth >= 700 ? 4 : 3;
      return ListView(
        padding: EdgeInsets.zero,
        children: [
          Container(
            width: double.infinity,
            padding: const EdgeInsets.fromLTRB(22, 22, 22, 24),
            decoration: const BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [Color(0xFF9AF0A5), Color(0xFF4DD6C7), Color(0xFF32B9E8)],
              ),
              borderRadius: BorderRadius.vertical(bottom: Radius.circular(28)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(children: [
                  const Expanded(child: Text('Hein ဆေးဆိုင်', style: TextStyle(color: Colors.white, fontSize: 29, fontWeight: FontWeight.w700))),
                  TextButton(
                    onPressed: () => setState(() => english = !english),
                    child: Text(english ? 'မြန်မာ' : 'English', style: const TextStyle(color: Colors.white, fontSize: 15)),
                  ),
                ]),
                const SizedBox(height: 8),
                Text(t('ဆေးဆိုင် စီမံခန့်ခွဲမှုစနစ်', 'Pharmacy Management System'), style: const TextStyle(color: Color(0xFF075B68), fontSize: 16)),
                const SizedBox(height: 12),
                Text('${t('မင်္ဂလာပါ', 'Welcome')} Owner 👋', style: const TextStyle(color: Colors.white, fontSize: 21, fontWeight: FontWeight.w600)),
                const SizedBox(height: 22),
                GridView.count(
                  crossAxisCount: statColumns, shrinkWrap: true, physics: const NeverScrollableScrollPhysics(),
                  crossAxisSpacing: 12, mainAxisSpacing: 12,
                  childAspectRatio: desktopLayout ? 2.15 : 1.20,
                  children: [
                    _statCard(t('ယနေ့အရောင်း', "Today's Sales"), '${v['sales']} MMK', Icons.point_of_sale_outlined, () => openStat('sales')),
                    _statCard(t('ဆေးအမျိုးအစား', 'Total Medicines'), '${v['products']}', Icons.medication_outlined, () => openStat('products')),
                    _statCard(t('လက်ကျန်နည်း', 'Low Stock'), '${v['low']}', Icons.warning_amber_rounded, () => openStat('low')),
                    _statCard(t('သက်တမ်းကုန် သတိပေးချက်', 'Expiry Alerts'), '${v['expiry']}', Icons.event_busy_outlined, () => openStat('expiry')),
                  ],
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 22, 20, 28),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(t('Main Menu', 'Main Menu'), style: const TextStyle(fontSize: 23, fontWeight: FontWeight.bold, color: Color(0xFF171C1A))),
              const SizedBox(height: 16),
              GridView.count(
                crossAxisCount: menuColumns, shrinkWrap: true, physics: const NeverScrollableScrollPhysics(),
                crossAxisSpacing: 12, mainAxisSpacing: 12,
                childAspectRatio: desktopLayout ? 1.35 : 0.82,
                children: [
                  _menuTile(t('ဆေးစာရင်း', 'Medicines'), Icons.medication_outlined, 'Medicines'),
                  _menuTile(t('အရောင်း', 'Sales'), Icons.shopping_cart_outlined, 'Sales'),
                  _menuTile(t('အဝယ်', 'Purchases'), Icons.inventory_2_outlined, 'Purchases'),
                  _menuTile(t('သက်တမ်းကုန်', 'Expiry'), Icons.event_available_outlined, 'Expiry'),
                  _menuTile(t('အစီရင်ခံစာ', 'Reports'), Icons.query_stats_rounded, 'Reports'),
                  _menuTile(t('အသုံးစရိတ်', 'Expenses'), Icons.account_balance_wallet_outlined, 'Expenses'),
                  _menuTile(t('ကုန်ပေးသွင်းသူ', 'Suppliers'), Icons.local_shipping_outlined, 'Suppliers'),
                  _menuTile(t('လူနာမှတ်တမ်း', 'Patient Records'), Icons.personal_injury_outlined, 'Patient Management'),
                  _menuTile(t('Stock ချိန်ညှိရန်', 'Stock Adjustment'), Icons.tune, 'Stock Adjustment'),
                  _menuTile(t('Data မကိုက်ညီမှု ပြင်ရန်', 'Repair Data Mismatch'), Icons.rule_folder_outlined, 'Data Mismatch Repair'),
                  _menuTile(t('Backup / Restore', 'Backup / Restore'), Icons.backup_outlined, 'Backup'),
                  _menuTile(t('Cloud Sync', 'Cloud Sync'), Icons.cloud_sync_outlined, 'Cloud Sync'),
                  _menuTile(t('ဆက်တင်များ', 'Settings'), Icons.settings_outlined, 'Settings'),
                  _menuTile(t('အကြောင်း', 'About'), Icons.info_outline_rounded, 'About'),
                ],
              ),
              const SizedBox(height: 12),
              Center(child: Text(t('အင်တာနက်မရှိဘဲ အသုံးပြုနိုင်သည်', 'Works offline on this device'), style: const TextStyle(color: Colors.black54, fontSize: 13))),
            ]),
          ),
        ],
      );
    },
  );

  Widget _statCard(String label, String value, IconData icon, VoidCallback onTap) => Material(
    color: const Color(0xFFBDF5E8),
    borderRadius: BorderRadius.circular(22),
    child: InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(22),
      child: Padding(
        padding: const EdgeInsets.all(15),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Row(children: [
              Expanded(child: Text(label, maxLines: 2, overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Color(0xFF075B68), fontSize: 13, height: 1.2))),
              const SizedBox(width: 6),
              Icon(icon, color: const Color(0xFF087F83), size: 23),
            ]),
            FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Text(value, maxLines: 1, style: const TextStyle(
                color: const Color(0xFF075B68), fontSize: 27, fontWeight: FontWeight.bold)),
            ),
          ],
        ),
      ),
    ),
  );

  Widget _menuTile(String label, IconData icon, String route) => Material(
    color: const Color(0xFFE2FBF3), borderRadius: BorderRadius.circular(20),
    child: InkWell(
      borderRadius: BorderRadius.circular(20), onTap: () => openMenu(route),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 9),
        child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
          Icon(icon, size: 29, color: const Color(0xFF087F83)),
          const SizedBox(height: 7),
          Text(label, maxLines: 2, textAlign: TextAlign.center, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500)),
        ]),
      ),
    ),
  );

  int? _daysUntilExpiry(Object? value) {
    final raw = (value ?? '').toString().trim();
    final date = DateTime.tryParse(raw);
    if (date == null || date.year < 1900 || date.year > 2200) return null;
    // Reject impossible or normalized dates instead of calculating misleading days.
    if (date.toIso8601String().substring(0, 10) != raw.substring(0, raw.length >= 10 ? 10 : raw.length)) {
      return null;
    }
    final now = DateTime.now();
    return DateTime(date.year, date.month, date.day)
        .difference(DateTime(now.year, now.month, now.day)).inDays;
  }

  Future<void> _exportAlerts(List<Map<String, Object?>> rows) async {
    try {
      final workbook = Excel.createExcel();
      // Remove the package's automatically-created empty worksheet.
      workbook.delete('Sheet1');
      final sheet = workbook['Alerts'];
      sheet.appendRow([
        TextCellValue('ဆေးအမည်'),
        TextCellValue('သက်တမ်းကုန်ရက်'),
        TextCellValue('ကျန်ရက်'),
        TextCellValue('လက်ကျန်အရေအတွက်'),
        TextCellValue('အခြေအနေ'),
        TextCellValue('သတ်မှတ်အနည်းဆုံးလက်ကျန်'),
      ]);
      for (final row in rows) {
        final isLow = row['type'] == 'Low stock';
        final days = isLow ? null : _daysUntilExpiry(row['expiry_date']);
        final expiry = (row['expiry_date'] ?? '').toString();
        sheet.appendRow([
          TextCellValue('${row['name']}'),
          TextCellValue(isLow ? '' : expiry),
          isLow || days == null ? TextCellValue('-') : IntCellValue(days),
          DoubleCellValue((row['qty'] as num?)?.toDouble() ?? 0),
          TextCellValue(isLow
              ? 'လက်ကျန်နည်း'
              : days == null
                  ? 'ရက်စွဲမမှန် — ပြန်စစ်ရန်'
                  : days < 0
                      ? 'သက်တမ်းကုန်ပြီး'
                      : days == 0
                          ? 'ယနေ့ကုန်မည်'
                          : 'သက်တမ်းမကုန်သေး'),
          isLow
              ? DoubleCellValue((row['min_stock'] as num?)?.toDouble() ?? 0)
              : TextCellValue(''),
        ]);
      }
      final bytes = workbook.encode();
      if (bytes == null) throw Exception('Excel ဖိုင်ဖန်တီးမရပါ');
      final fileName = alertFilter == 'Low stock'
          ? 'Hein_Low_Stock.xlsx'
          : alertFilter == 'Expiry:'
              ? 'Hein_Expiry_Alerts.xlsx'
              : 'Hein_All_Alerts.xlsx';
      final path = await FilePicker.platform.saveFile(
        fileName: fileName,
        bytes: Uint8List.fromList(bytes),
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(path == null ? 'ဖိုင်သိမ်းခြင်း ပယ်ဖျက်လိုက်သည်' : 'Excel ဖိုင် သိမ်းပြီးပါပြီ'),
      ));
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Excel ထုတ်မရပါ: $e')));
      }
    }
  }

  Future<void> _editSellingPrice(Map<String, Object?> product) async {
    final id = (product['id'] as num).toInt();
    final current = (product['price'] as num?)?.toDouble() ?? 0;
    final rawValue = await showDialog<String>(
      context: context,
      builder: (_) => _SellingPriceDialog(
        productName: '${product['name']}',
        currentPrice: current,
      ),
    );
    if (rawValue == null || !mounted) return;

    var raw = rawValue.trim().replaceAll(',', '').replaceAll(' ', '');
    const burmeseDigits = '၀၁၂၃၄၅၆၇၈၉';
    for (var i = 0; i < burmeseDigits.length; i++) {
      raw = raw.replaceAll(burmeseDigits[i], '$i');
    }
    final newPrice = double.tryParse(raw);
    if (newPrice == null || newPrice < 0 || !newPrice.isFinite) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('ရောင်းဈေးကို မှန်ကန်စွာ ဖြည့်ပါ')),
      );
      return;
    }
    try {
      final changed = await DatabaseHelper.instance.updateProductSellingPrice(
        productId: id,
        sellingPrice: newPrice,
      );
      if (!mounted) return;
      setState(() {});
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('ရောင်းဈေး ပြင်ပြီးပါပြီ။ Batch $changed ခုကို Update လုပ်ပြီး Cloud Sync အတွက် စာရင်းသွင်းထားသည်။')),
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('ရောင်းဈေး ပြင်မရပါ: $e')),
        );
      }
    }
  }

  Widget _medicines() => Column(children: [
    Padding(padding: const EdgeInsets.all(12), child: TextField(
      onChanged: (v) => setState(() => search = v),
      decoration: InputDecoration(prefixIcon: const Icon(Icons.search), hintText: t('ဆေးအမည်ရှာရန်', 'Search medicine'), border: OutlineInputBorder(borderRadius: BorderRadius.circular(14))),
    )),
    Expanded(child: FutureBuilder<List<Map<String, Object?>>>(
      key: ValueKey(search), future: DatabaseHelper.instance.products(search),
      builder: (context, s) {
        if (!s.hasData) return const Center(child: CircularProgressIndicator());
        if (s.data!.isEmpty) return Center(child: Text(t('ဆေးစာရင်း မထည့်ရသေးပါ', 'No medicines imported yet')));
        return ListView.builder(itemCount: s.data!.length, itemBuilder: (context, i) {
          final p = s.data![i];
          final price = (p['price'] as num?)?.toDouble() ?? 0;
          return ListTile(
            leading: const Icon(Icons.medication),
            title: Text('${p['name']}'),
            subtitle: Text('ရောင်းဈေး: ${price.toStringAsFixed(price % 1 == 0 ? 0 : 2)} MMK  |  လက်ကျန်: ${p['qty']}'),
            trailing: IconButton(
              tooltip: 'ရောင်းဈေး ပြင်ရန်',
              icon: const Icon(Icons.edit_outlined),
              onPressed: () => _editSellingPrice(p),
            ),
          );
        });
      },
    )),
  ]);

  Widget _alerts() => FutureBuilder<List<Map<String, Object?>>>(
    future: DatabaseHelper.instance.alerts(),
    builder: (context, s) {
      if (!s.hasData) return const Center(child: CircularProgressIndicator());
      final allAlerts = s.data!;
      final visibleAlerts = alertFilter == null
          ? allAlerts
          : allAlerts.where((a) => alertFilter == 'Low stock'
              ? a['type'] == 'Low stock'
              : a['type'] == 'Expiry:').toList();
      final lowOnly = alertFilter == 'Low stock';
      return Scaffold(
        appBar: AppBar(
          title: Text(lowOnly ? 'လက်ကျန်နည်းစာရင်း' : alertFilter == 'Expiry:' ? 'သက်တမ်းကုန်စာရင်း' : 'သတိပေးချက်စာရင်း'),
          actions: [
            IconButton(
              tooltip: 'Excel ထုတ်ရန်',
              onPressed: visibleAlerts.isEmpty ? null : () => _exportAlerts(visibleAlerts),
              icon: const Icon(Icons.file_download_outlined),
            ),
          ],
        ),
        body: visibleAlerts.isEmpty
            ? Center(child: Text(t('သတိပေးချက် မရှိပါ', 'No alerts')))
            : ListView.builder(
                itemCount: visibleAlerts.length,
                itemBuilder: (context, index) {
                  final a = visibleAlerts[index];
                  if (a['type'] == 'Low stock') {
                    final qty = (a['qty'] as num?)?.toDouble() ?? 0;
                    final min = (a['min_stock'] as num?)?.toDouble() ?? 0;
                    return ListTile(
                      leading: const Icon(Icons.warning_amber_rounded, color: Colors.orange),
                      title: Text('${a['name']}'),
                      subtitle: Text('လက်ကျန်: ${qty.toStringAsFixed(qty % 1 == 0 ? 0 : 2)} ခု  |  သတ်မှတ်အနည်းဆုံး: ${min.toStringAsFixed(min % 1 == 0 ? 0 : 2)} ခု'),
                    );
                  }
                  final days = _daysUntilExpiry(a['expiry_date']);
                  final dayText = days == null ? 'ရက်စွဲမမှန်' : days < 0 ? 'သက်တမ်းကုန်ပြီး ${-days} ရက်' : days == 0 ? 'ယနေ့ သက်တမ်းကုန်မည်' : 'ကျန်ရက်: $days ရက်';
                  return ListTile(
                    leading: Icon(Icons.event_busy_outlined, color: days != null && days < 0 ? Colors.red : Colors.orange),
                    title: Text('${a['name']}'),
                    subtitle: Text('သက်တမ်းကုန်ရက်: ${a['expiry_date']}\n$dayText  |  လက်ကျန်: ${a['qty']} ခု'),
                    isThreeLine: true,
                  );
                },
              ),
      );
    },
  );
}

/// Owns the text controller for the entire lifetime of the dialog widget.
/// This prevents disposing a controller while the dialog route is animating out.
class _SellingPriceDialog extends StatefulWidget {
  const _SellingPriceDialog({
    required this.productName,
    required this.currentPrice,
  });

  final String productName;
  final double currentPrice;

  @override
  State<_SellingPriceDialog> createState() => _SellingPriceDialogState();
}

class _SellingPriceDialogState extends State<_SellingPriceDialog> {
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    final price = widget.currentPrice;
    _controller = TextEditingController(
      text: price.toStringAsFixed(price % 1 == 0 ? 0 : 2),
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _close(bool save) {
    FocusManager.instance.primaryFocus?.unfocus();
    Navigator.of(context).pop(save ? _controller.text : null);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('ရောင်းဈေး ပြင်ရန်'),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(widget.productName),
        const SizedBox(height: 12),
        TextField(
          controller: _controller,
          autofocus: false,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          decoration: const InputDecoration(
            labelText: 'ရောင်းဈေးအသစ် (MMK)',
            suffixText: 'MMK',
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 8),
        const Text(
          'ဒီဆေး၏ လက်ရှိ Stock Batch အားလုံးအတွက် ရောင်းဈေးအသစ် သတ်မှတ်မည်။ ယခင်အရောင်းမှတ်တမ်းများ မပြောင်းပါ။',
          style: TextStyle(fontSize: 12, color: Colors.black54),
        ),
      ],
    ),
    actions: [
      TextButton(
        onPressed: () => _close(false),
        child: const Text('မလုပ်တော့ပါ'),
      ),
      FilledButton(
        onPressed: () => _close(true),
        child: const Text('ဈေးနှုန်းသိမ်းမည်'),
      ),
    ],
  );
}

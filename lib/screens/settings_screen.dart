import 'package:flutter/material.dart';
import '../database/database_helper.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  bool _working = false;

  Future<void> _confirmReset() async {
    final first = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        icon: const Icon(Icons.warning_amber_rounded, color: Colors.red, size: 38),
        title: const Text('လုပ်ငန်းသုံး Data အားလုံး ရှင်းမည်'),
        content: const Text(
          'ဒီစက်ထဲရှိ ဆေးစာရင်း၊ Stock၊ Supplier၊ အရောင်း၊ အဝယ်၊ '
          'အသုံးစရိတ်နှင့် လုပ်ငန်းမှတ်တမ်းများကို အပြီးဖျက်ပါမည်။ '
          'Login အကောင့်နှင့် Device/Cloud ချိတ်ဆက်မှုကို မဖျက်ပါ။ '
          'ဤလုပ်ဆောင်ချက်ကို ပြန်ပြင်၍မရပါ။',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('မလုပ်တော့ပါ'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('ဆက်လုပ်မည်'),
          ),
        ],
      ),
    );
    if (first != true || !mounted) return;

    final second = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('နောက်ဆုံး အတည်ပြုပါ'),
        content: const Text(
          'ဒီစက်၏ လုပ်ငန်းသုံးစာရင်းအားလုံးကို ရှင်းလင်းမှာ သေချာပါသလား။ '
          'Reset ပြီးပါက Excel အသစ်ကို ပြန် Import လုပ်ရပါမည်။',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('ပယ်ဖျက်မည်'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('အပြီးရှင်းမည်'),
          ),
        ],
      ),
    );
    if (second != true || !mounted) return;

    setState(() => _working = true);
    try {
      await DatabaseHelper.instance.resetBusinessData();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('ဒီစက်၏ လုပ်ငန်းသုံး Data အားလုံး ရှင်းပြီးပါပြီ')),
      );
      Navigator.pop(context, true);
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Reset မအောင်မြင်ပါ: $error')),
      );
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('ဆက်တင်များ')),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Row(
                    children: [
                      Icon(Icons.phonelink_erase_outlined, color: Colors.red, size: 28),
                      SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          'လုပ်ငန်းသုံး Data Reset',
                          style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  const Text(
                    'ဒီစက်ထဲရှိ ဆေးစာရင်း၊ Stock၊ Supplier၊ အရောင်း၊ အဝယ်၊ '
                    'အသုံးစရိတ်နှင့် Sync Queue အဟောင်းများကို ရှင်းလင်းပါမည်။',
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    'Login အကောင့်၊ Device Registration၊ Cloud ချိတ်ဆက်မှုနှင့် '
                    'Database Structure များကို ထိန်းသိမ်းထားပါမည်။',
                    style: TextStyle(color: Colors.green, fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 20),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      onPressed: _working ? null : _confirmReset,
                      style: FilledButton.styleFrom(
                        backgroundColor: Colors.red,
                        foregroundColor: Colors.white,
                      ),
                      icon: _working
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                            )
                          : const Icon(Icons.delete_sweep_outlined),
                      label: Text(_working ? 'ရှင်းလင်းနေသည်...' : 'လုပ်ငန်းသုံး Data အားလုံး ရှင်းမည်'),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          const ListTile(
            leading: Icon(Icons.info_outline),
            title: Text('သတိပြုရန်'),
            subtitle: Text(
              'Reset သည် ဒီစက်တစ်လုံး၏ Local Data ကိုသာ ရှင်းလင်းပါသည်။ '
              'အခြားဖုန်း သို့မဟုတ် Windows စက်တွင် သီးခြား Reset လုပ်ရန် လိုအပ်ပါသည်။',
            ),
          ),
        ],
      ),
    );
  }
}

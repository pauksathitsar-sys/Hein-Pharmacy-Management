import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class PatientManagementScreen extends StatefulWidget {
  const PatientManagementScreen({super.key});

  @override
  State<PatientManagementScreen> createState() => _PatientManagementScreenState();
}

class _PatientManagementScreenState extends State<PatientManagementScreen> {
  final _client = Supabase.instance.client;
  final _search = TextEditingController();
  String? _pharmacyId;
  bool _loading = true;
  bool _saving = false;
  String? _error;
  List<Map<String, dynamic>> _patients = [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() { _loading = true; _error = null; });
    try {
      final user = _client.auth.currentUser;
      if (user == null) throw Exception('အရင်ဆုံး Login ဝင်ပါ');
      final membership = await _client.from('pharmacy_members')
          .select('pharmacy_id, role')
          .eq('user_id', user.id)
          .eq('active', true)
          .limit(1)
          .maybeSingle();
      if (membership == null) throw Exception('ဆေးဆိုင်အဖွဲ့ဝင်အချက်အလက် မတွေ့ပါ');
      if (membership['role'] != 'owner') {
        throw Exception('လူနာမှတ်တမ်းကို Owner သာ လက်ရှိကြည့်ရှုနိုင်ပါသည်။');
      }
      _pharmacyId = membership['pharmacy_id'] as String;
      await _loadPatients();
    } catch (e) {
      _error = e.toString().replaceFirst('Exception: ', '');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _loadPatients() async {
    final pharmacyId = _pharmacyId;
    if (pharmacyId == null) return;
    final rows = await _client.from('patients')
        .select('id, patient_code, full_name, age, gender, phone, address, general_note, consent_recorded, created_at')
        .eq('pharmacy_id', pharmacyId)
        .isFilter('archived_at', null)
        .order('created_at', ascending: false);
    if (mounted) setState(() => _patients = List<Map<String, dynamic>>.from(rows));
  }

  List<Map<String, dynamic>> get _filtered {
    final q = _search.text.trim().toLowerCase();
    if (q.isEmpty) return _patients;
    return _patients.where((p) =>
      (p['full_name'] ?? '').toString().toLowerCase().contains(q) ||
      (p['patient_code'] ?? '').toString().toLowerCase().contains(q) ||
      (p['phone'] ?? '').toString().toLowerCase().contains(q)
    ).toList();
  }

  Future<void> _patientForm({Map<String, dynamic>? patient}) async {
    final name = TextEditingController(text: patient?['full_name']?.toString() ?? '');
    final age = TextEditingController(text: patient?['age']?.toString() ?? '');
    final phone = TextEditingController(text: patient?['phone']?.toString() ?? '');
    final address = TextEditingController(text: patient?['address']?.toString() ?? '');
    final note = TextEditingController(text: patient?['general_note']?.toString() ?? '');
    String gender = (patient?['gender'] ?? 'prefer_not_to_say').toString();
    bool consent = patient?['consent_recorded'] == true;
    final formKey = GlobalKey<FormState>();
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(builder: (context, setDialog) =>
        AlertDialog(
          title: Text(patient == null ? 'လူနာအသစ် မှတ်ပုံတင်ရန်' : 'လူနာအချက်အလက် ပြင်ဆင်ရန်'),
          content: SizedBox(
            width: 460,
            child: SingleChildScrollView(
              child: Form(
                key: formKey,
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  TextFormField(controller: name, decoration: const InputDecoration(labelText: 'လူနာအမည် *'), validator: (v) => (v == null || v.trim().isEmpty) ? 'အမည်ထည့်ပါ' : null),
                  const SizedBox(height: 10),
                  TextFormField(controller: age, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'အသက်'), validator: (v) { if (v == null || v.trim().isEmpty) return null; final n = int.tryParse(v); return n == null || n < 0 || n > 125 ? 'အသက် ၀ မှ ၁၂၅ အတွင်း ထည့်ပါ' : null; }),
                  const SizedBox(height: 10),
                  DropdownButtonFormField<String>(
                    value: gender,
                    decoration: const InputDecoration(labelText: 'ကျား / မ'),
                    items: const [
                      DropdownMenuItem(value: 'male', child: Text('ကျား')),
                      DropdownMenuItem(value: 'female', child: Text('မ')),
                      DropdownMenuItem(value: 'other', child: Text('အခြား')),
                      DropdownMenuItem(value: 'prefer_not_to_say', child: Text('မဖော်ပြလို')),
                    ],
                    onChanged: (v) => setDialog(() => gender = v ?? 'prefer_not_to_say'),
                  ),
                  const SizedBox(height: 10),
                  TextFormField(controller: phone, keyboardType: TextInputType.phone, decoration: const InputDecoration(labelText: 'ဖုန်းနံပါတ်')),
                  const SizedBox(height: 10),
                  TextFormField(controller: address, maxLines: 2, decoration: const InputDecoration(labelText: 'နေရပ်လိပ်စာ')),
                  const SizedBox(height: 10),
                  TextFormField(controller: note, maxLines: 2, decoration: const InputDecoration(labelText: 'အထွေထွေမှတ်ချက် (မဖြစ်မနေ မဟုတ်ပါ)')),
                  const SizedBox(height: 8),
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    value: consent,
                    onChanged: (v) => setDialog(() => consent = v ?? false),
                    title: const Text('လူနာအား မှတ်တမ်းသိမ်းဆည်းမှု အသိပေးပြီးဖြစ်သည်', style: TextStyle(fontSize: 13)),
                    controlAffinity: ListTileControlAffinity.leading,
                  ),
                ]),
              ),
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('မလုပ်တော့ပါ')),
            FilledButton(onPressed: () { if (formKey.currentState!.validate()) Navigator.pop(dialogContext, true); }, child: const Text('သိမ်းမည်')),
          ],
        ),
      ),
    );
    if (ok == true && _pharmacyId != null) {
      setState(() => _saving = true);
      try {
        final payload = <String, dynamic>{
          'pharmacy_id': _pharmacyId,
          'full_name': name.text.trim(),
          'age': age.text.trim().isEmpty ? null : int.parse(age.text.trim()),
          'gender': gender,
          'phone': phone.text.trim().isEmpty ? null : phone.text.trim(),
          'address': address.text.trim().isEmpty ? null : address.text.trim(),
          'general_note': note.text.trim().isEmpty ? null : note.text.trim(),
          'consent_recorded': consent,
          'consent_recorded_at': consent ? DateTime.now().toUtc().toIso8601String() : null,
          'created_by': _client.auth.currentUser?.id,
          'updated_at': DateTime.now().toUtc().toIso8601String(),
        };
        if (patient == null) {
          await _client.from('patients').insert(payload);
        } else {
          payload.remove('created_by');
          await _client.from('patients').update(payload).eq('id', patient['id']);
        }
        await _loadPatients();
        if (mounted) _message('လူနာအချက်အလက် သိမ်းဆည်းပြီးပါပြီ');
      } catch (e) {
        if (mounted) _message('သိမ်းဆည်းမရပါ: $e');
      } finally {
        if (mounted) setState(() => _saving = false);
      }
    }
  }

  Future<void> _openPatient(Map<String, dynamic> patient) async {
    await Navigator.push(context, MaterialPageRoute(
      builder: (_) => PatientDetailScreen(patient: patient, pharmacyId: _pharmacyId!),
    ));
    await _loadPatients();
  }

  void _message(String value) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(value)));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('လူနာမှတ်တမ်း'),
        actions: [
          IconButton(onPressed: _loading ? null : _load, icon: const Icon(Icons.refresh), tooltip: 'ပြန်ဖွင့်ရန်'),
          const SizedBox(width: 8),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _loading || _saving || _error != null ? null : () => _patientForm(),
        icon: const Icon(Icons.person_add_alt_1),
        label: const Text('လူနာအသစ်'),
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
              ? Center(child: Padding(padding: const EdgeInsets.all(24), child: Column(mainAxisSize: MainAxisSize.min, children: [
                  const Icon(Icons.lock_outline, size: 42),
                  const SizedBox(height: 12),
                  Text(_error!, textAlign: TextAlign.center),
                  const SizedBox(height: 12),
                  OutlinedButton(onPressed: _load, child: const Text('ပြန်ကြိုးစားရန်')),
                ])))
              : Column(children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                    child: TextField(
                      controller: _search,
                      onChanged: (_) => setState(() {}),
                      decoration: InputDecoration(
                        hintText: 'အမည်၊ လူနာကုဒ်၊ ဖုန်းဖြင့် ရှာရန်',
                        prefixIcon: const Icon(Icons.search),
                        suffixIcon: IconButton(onPressed: () { _search.clear(); setState(() {}); }, icon: const Icon(Icons.clear)),
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 4),
                    child: Row(children: [
                      Text('လူနာစုစုပေါင်း: ${_patients.length}', style: const TextStyle(fontWeight: FontWeight.w600)),
                      const Spacer(),
                      if (_saving) const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)),
                    ]),
                  ),
                  Expanded(
                    child: _filtered.isEmpty
                      ? const Center(child: Text('လူနာမှတ်တမ်း မရှိသေးပါ'))
                      : ListView.builder(
                          padding: const EdgeInsets.fromLTRB(12, 4, 12, 90),
                          itemCount: _filtered.length,
                          itemBuilder: (context, index) {
                            final p = _filtered[index];
                            final meta = [
                              if (p['age'] != null) 'အသက် ${p['age']} နှစ်',
                              if (p['phone'] != null && p['phone'].toString().isNotEmpty) p['phone'].toString(),
                            ].join(' • ');
                            return Card(
                              child: ListTile(
                                leading: const CircleAvatar(child: Icon(Icons.person_outline)),
                                title: Text(p['full_name']?.toString() ?? '', style: const TextStyle(fontWeight: FontWeight.w600)),
                                subtitle: Text('${p['patient_code'] ?? ''}${meta.isEmpty ? '' : ' • $meta'}'),
                                trailing: const Icon(Icons.chevron_right),
                                onTap: () => _openPatient(p),
                                onLongPress: () => _patientForm(patient: p),
                              ),
                            );
                          },
                        ),
                  ),
                ]),
    );
  }
}

class PatientDetailScreen extends StatefulWidget {
  final Map<String, dynamic> patient;
  final String pharmacyId;
  const PatientDetailScreen({super.key, required this.patient, required this.pharmacyId});

  @override
  State<PatientDetailScreen> createState() => _PatientDetailScreenState();
}

class _PatientDetailScreenState extends State<PatientDetailScreen> {
  final _client = Supabase.instance.client;
  bool _loading = true;
  List<Map<String, dynamic>> _visits = [];
  List<Map<String, dynamic>> _medications = [];

  Future<void> _load() async {
    setState(() => _loading = true);
    try {
      final visits = await _client.from('patient_visits').select()
        .eq('patient_id', widget.patient['id'])
        .eq('pharmacy_id', widget.pharmacyId)
        .order('visit_date', ascending: false);
      final meds = await _client.from('patient_medications').select()
        .eq('patient_id', widget.patient['id'])
        .eq('pharmacy_id', widget.pharmacyId)
        .order('created_at', ascending: false);
      _visits = List<Map<String, dynamic>>.from(visits);
      _medications = List<Map<String, dynamic>>.from(meds);
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('မှတ်တမ်းဖတ်မရပါ: $e')));
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  void initState() { super.initState(); _load(); }

  Future<void> _linkSale() async {
    try {
      final rows = await _client.from('sales')
          .select('id, receipt_number, created_at, total')
          .eq('pharmacy_id', widget.pharmacyId)
          .order('created_at', ascending: false)
          .limit(100);
      final sales = List<Map<String, dynamic>>.from(rows);
      if (sales.isEmpty) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('ချိတ်ဆက်ရန် အရောင်းဘောင်ချာ မရှိပါ')));
        return;
      }
      String? selected;
      final saleId = await showDialog<String>(
        context: context,
        builder: (ctx) => StatefulBuilder(builder: (ctx, setDialog) => AlertDialog(
          title: const Text('အရောင်းဘောင်ချာ ချိတ်ဆက်ရန်'),
          content: SizedBox(
            width: 460,
            child: DropdownButtonFormField<String>(
              value: selected,
              isExpanded: true,
              decoration: const InputDecoration(labelText: 'ဘောင်ချာရွေးပါ'),
              items: sales.map((sale) => DropdownMenuItem<String>(
                value: sale['id'].toString(),
                child: Text(
                  '${sale['receipt_number'] ?? 'Receipt'} • ${sale['created_at'].toString().replaceFirst('T', ' ').split('.').first} • ${sale['total'] ?? 0} MMK',
                  overflow: TextOverflow.ellipsis,
                ),
              )).toList(),
              onChanged: (value) => setDialog(() => selected = value),
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('မလုပ်တော့ပါ')),
            FilledButton(onPressed: selected == null ? null : () => Navigator.pop(ctx, selected), child: const Text('ချိတ်ဆက်မည်')),
          ],
        )),
      );
      if (saleId == null) return;
      final duplicate = await _client.from('patient_visits')
          .select('id')
          .eq('pharmacy_id', widget.pharmacyId)
          .eq('patient_id', widget.patient['id'])
          .eq('sale_id', saleId)
          .maybeSingle();
      if (duplicate != null) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('ဒီဘောင်ချာကို ချိတ်ဆက်ပြီးသား ဖြစ်ပါတယ်')));
        return;
      }
      final sale = sales.firstWhere((row) => row['id'].toString() == saleId);
      final visit = await _client.from('patient_visits').insert({
        'pharmacy_id': widget.pharmacyId,
        'patient_id': widget.patient['id'],
        'sale_id': saleId,
        'visit_date': sale['created_at'],
        'general_note': 'Sales receipt: ${sale['receipt_number'] ?? saleId}',
        'created_by': _client.auth.currentUser?.id,
      }).select('id').single();
      final items = await _client.from('sale_items')
          .select('product_id, qty, unit_price')
          .eq('pharmacy_id', widget.pharmacyId)
          .eq('sale_id', saleId);
      final ids = items.map((item) => item['product_id'].toString()).toSet().toList();
      if (ids.isNotEmpty) {
        final products = await _client.from('products')
            .select('id, name')
            .eq('pharmacy_id', widget.pharmacyId)
            .inFilter('id', ids);
        final names = {for (final p in products) p['id'].toString(): p['name'].toString()};
        final medicationRows = items.map((item) => {
          'pharmacy_id': widget.pharmacyId,
          'patient_id': widget.patient['id'],
          'visit_id': visit['id'],
          'product_id': item['product_id'],
          'medicine_name': names[item['product_id'].toString()] ?? 'Unknown medicine',
          'quantity': item['qty'],
          'instructions': 'အရောင်းဘောင်ချာ ${sale['receipt_number'] ?? saleId}',
          'created_by': _client.auth.currentUser?.id,
        }).toList();
        await _client.from('patient_medications').insert(medicationRows);
      }
      await _load();
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('အရောင်းဘောင်ချာနှင့် ဆေးစာရင်း ချိတ်ဆက်ပြီးပါပြီ')));
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('ဘောင်ချာချိတ်ဆက်မရပါ: $e')));
    }
  }

  Future<void> _addVisit() async {
    final request = TextEditingController();
    final instructions = TextEditingController();
    final note = TextEditingController();
    final ok = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(
      title: const Text('လာရောက်မှုမှတ်တမ်း'),
      content: SizedBox(width: 440, child: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, children: [
        TextField(controller: request, maxLines: 2, decoration: const InputDecoration(labelText: 'လူနာပြောပြသော လက္ခဏာ / လာရောက်ရသည့်အကြောင်း')),
        const SizedBox(height: 10),
        TextField(controller: instructions, maxLines: 3, decoration: const InputDecoration(labelText: 'ဆရာဝန်ညွှန်ကြားချက်')),
        const SizedBox(height: 10),
        TextField(controller: note, maxLines: 2, decoration: const InputDecoration(labelText: 'အထွေထွေမှတ်ချက်')),
      ]))),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('မလုပ်တော့ပါ')),
        FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('သိမ်းမည်')),
      ],
    ));
    if (ok == true) {
      try {
        await _client.from('patient_visits').insert({
          'pharmacy_id': widget.pharmacyId,
          'patient_id': widget.patient['id'],
          'symptoms_or_request': request.text.trim().isEmpty ? null : request.text.trim(),
          'doctor_instructions': instructions.text.trim().isEmpty ? null : instructions.text.trim(),
          'general_note': note.text.trim().isEmpty ? null : note.text.trim(),
          'created_by': _client.auth.currentUser?.id,
        });
        await _load();
      } catch (e) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('သိမ်းမရပါ: $e')));
      }
    }
  }

  Future<void> _addMedication() async {
    final name = TextEditingController();
    final qty = TextEditingController();
    final dosage = TextEditingController();
    final instructions = TextEditingController();
    final ok = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(
      title: const Text('ဆေးမှတ်တမ်းထည့်ရန်'),
      content: SizedBox(width: 440, child: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, children: [
        TextField(controller: name, decoration: const InputDecoration(labelText: 'ဆေးအမည် *')),
        const SizedBox(height: 10),
        TextField(controller: qty, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'အရေအတွက်')),
        const SizedBox(height: 10),
        TextField(controller: dosage, decoration: const InputDecoration(labelText: 'သောက်သုံးပုံ / ပမာဏ')),
        const SizedBox(height: 10),
        TextField(controller: instructions, maxLines: 2, decoration: const InputDecoration(labelText: 'ညွှန်ကြားချက် / မှတ်ချက်')),
      ]))),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('မလုပ်တော့ပါ')),
        FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('သိမ်းမည်')),
      ],
    ));
    if (ok == true) {
      if (name.text.trim().isEmpty) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('ဆေးအမည် ထည့်ပါ')));
        return;
      }
      try {
        await _client.from('patient_medications').insert({
          'pharmacy_id': widget.pharmacyId,
          'patient_id': widget.patient['id'],
          'medicine_name': name.text.trim(),
          'quantity': qty.text.trim().isEmpty ? null : num.tryParse(qty.text.trim()),
          'dosage': dosage.text.trim().isEmpty ? null : dosage.text.trim(),
          'instructions': instructions.text.trim().isEmpty ? null : instructions.text.trim(),
          'created_by': _client.auth.currentUser?.id,
        });
        await _load();
      } catch (e) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('သိမ်းမရပါ: $e')));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.patient;
    return Scaffold(
      appBar: AppBar(title: Text(p['full_name']?.toString() ?? 'လူနာမှတ်တမ်း')),
      body: _loading ? const Center(child: CircularProgressIndicator()) : ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(child: Padding(padding: const EdgeInsets.all(16), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(p['patient_code']?.toString() ?? '', style: const TextStyle(color: Colors.teal, fontWeight: FontWeight.w600)),
            const SizedBox(height: 8),
            Text(p['full_name']?.toString() ?? '', style: const TextStyle(fontSize: 22, fontWeight: FontWeight.bold)),
            if (p['age'] != null) Text('အသက်: ${p['age']} နှစ်'),
            if (p['phone'] != null) Text('ဖုန်း: ${p['phone']}'),
            if (p['address'] != null) Text('လိပ်စာ: ${p['address']}'),
          ]))),
          const SizedBox(height: 12),
          Row(children: [
            const Expanded(child: Text('လာရောက်မှုမှတ်တမ်း', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold))),
            FilledButton.tonalIcon(onPressed: _addVisit, icon: const Icon(Icons.add), label: const Text('ထည့်ရန်')),
          ]),
          if (_visits.isEmpty) const ListTile(title: Text('လာရောက်မှုမှတ်တမ်း မရှိသေးပါ')),
          ..._visits.map((v) => Card(child: ListTile(
            leading: const Icon(Icons.event_note),
            title: Text((v['visit_date'] ?? '').toString().replaceFirst('T', ' ').split('.').first),
            subtitle: Text([
              if ((v['symptoms_or_request'] ?? '').toString().isNotEmpty) 'အကြောင်း: ${v['symptoms_or_request']}',
              if ((v['doctor_instructions'] ?? '').toString().isNotEmpty) 'ညွှန်ကြားချက်: ${v['doctor_instructions']}',
              if ((v['general_note'] ?? '').toString().isNotEmpty) 'မှတ်ချက်: ${v['general_note']}',
            ].join('\n')),
          ))),
          const SizedBox(height: 12),
          Row(children: [
            const Expanded(child: Text('ဆေးဝယ်ယူမှု / ဆေးမှတ်တမ်း', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold))),
            IconButton(onPressed: _linkSale, tooltip: 'အရောင်းဘောင်ချာချိတ်ရန်', icon: const Icon(Icons.receipt_long_outlined)),
            FilledButton.tonalIcon(onPressed: _addMedication, icon: const Icon(Icons.add), label: const Text('ထည့်ရန်')),
          ]),
          if (_medications.isEmpty) const ListTile(title: Text('ဆေးမှတ်တမ်း မရှိသေးပါ')),
          ..._medications.map((m) => Card(child: ListTile(
            leading: const Icon(Icons.medication_outlined),
            title: Text(m['medicine_name']?.toString() ?? ''),
            subtitle: Text([
              if (m['quantity'] != null) 'အရေအတွက်: ${m['quantity']}',
              if ((m['dosage'] ?? '').toString().isNotEmpty) 'သောက်သုံးပုံ: ${m['dosage']}',
              if ((m['instructions'] ?? '').toString().isNotEmpty) 'ညွှန်ကြားချက်: ${m['instructions']}',
            ].join('\n')),
          ))),
          const SizedBox(height: 40),
        ],
      ),
    );
  }
}

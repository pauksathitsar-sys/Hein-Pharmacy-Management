import 'package:sqflite/sqflite.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../database/database_helper.dart';

class CloudMismatchRepairService {
  CloudMismatchRepairService._();
  static final instance = CloudMismatchRepairService._();
  static const tables = <String>['suppliers','products','product_barcodes','batches','purchase_headers','purchase_items','sales','sale_items','expenses','stock_movements','stock_adjustments'];
  static const labels = <String,String>{'suppliers':'Supplier','products':'ဆေး Master','product_barcodes':'Barcode','batches':'Stock Batch','purchase_headers':'အဝယ်ဘောင်ချာ','purchase_items':'အဝယ်အသေးစိတ်','sales':'အရောင်းဘောင်ချာ','sale_items':'အရောင်းအသေးစိတ်','expenses':'အသုံးစရိတ်','stock_movements':'Stock Movement','stock_adjustments':'Stock Adjustment'};

  Future<Map<String,dynamic>> _context() async {
    final client=Supabase.instance.client, user=Supabase.instance.client.auth.currentUser;
    if(user==null) throw StateError('Cloud အကောင့် Login ဝင်ထားရန် လိုအပ်သည်');
    final db=await DatabaseHelper.instance.database;
    final rows=await db.query('sync_state',where:'key IN (?, ?)',whereArgs:['pharmacy_id','device_uuid']);
    final state=<String,String>{for(final r in rows) r['key'].toString():(r['value']??'').toString()};
    final pharmacyId=state['pharmacy_id']??'', deviceId=state['device_uuid']??'';
    if(pharmacyId.isEmpty||deviceId.isEmpty) throw StateError('Pharmacy ID / Device ID မပြည့်စုံပါ');
    final member=await client.from('pharmacy_members').select('role,active').eq('pharmacy_id',pharmacyId).eq('user_id',user.id).eq('active',true).maybeSingle();
    if(member==null||member['role']!='owner') throw StateError('Data များဖျက်ရန် ဆိုင်ပိုင်ရှင် Owner သာ ခွင့်ပြုပါသည်');
    final device=await client.from('devices').select('id').eq('id',deviceId).eq('pharmacy_id',pharmacyId).eq('user_id',user.id).maybeSingle();
    if(device==null) throw StateError('ဒီဖုန်း၏ Cloud Device မှတ်ပုံတင်မှု မတွေ့ပါ');
    return {'client':client,'db':db,'pharmacy_id':pharmacyId};
  }

  Future<List<Map<String,dynamic>>> mismatchRows(String table,String kind) async {
    if(!tables.contains(table)||!['local_only','cloud_only','missing_uuid','field_mismatch'].contains(kind)) throw ArgumentError('Invalid mismatch selection');
    final x=await _context(), db=x['db'] as Database, client=x['client'] as SupabaseClient, pharmacy=x['pharmacy_id'] as String;
    final local=await db.query(table);
    final localIds=local.where((r) => !(table == 'suppliers' &&
      (r['deleted_at'] ?? '').toString().trim().isNotEmpty))
      .map((r)=>(r['cloud_uuid']??'').toString()).where((v)=>v.isNotEmpty).toSet();
    final cloud=<Map<String,dynamic>>[]; var offset=0;
    while(true){final page=await client.from(table).select('*').eq('pharmacy_id',pharmacy).order('id').range(offset,offset+499); cloud.addAll(page.map((r)=>Map<String,dynamic>.from(r))); if(page.length<500) break; offset+=500;}
    if(kind=='field_mismatch') {
      const fields = <String, Map<String,String>>{
        'suppliers': {'name':'name','phone':'phone','address':'address','note':'note'},
        'products': {'name':'name','name_key':'name_key','barcode':'barcode','min_stock':'min_stock'},
        'product_barcodes': {'barcode':'barcode','kind':'kind'},
        'batches': {'qty':'qty','buying_cost':'buying_cost','selling_price':'selling_price','expiry_date':'expiry_date','supplier':'supplier_name_snapshot'},
        'purchase_headers': {'total':'total','supplier':'supplier_name_snapshot'},
        'purchase_items': {'qty':'qty','cost':'cost'},
        'sales': {'receipt_number':'receipt_number','total':'total','profit':'profit'},
        'sale_items': {'qty':'qty','unit_price':'unit_price','unit_cost':'unit_cost'},
        'expenses': {'category':'category','amount':'amount','description':'description'},
        'stock_movements': {'kind':'kind','qty':'qty'},
        'stock_adjustments': {'system_qty':'system_qty','counted_qty':'counted_qty','difference':'difference','reason':'reason'},
      };
      String norm(Object? v) {
        if (v == null) return '';
        if (v is num) return v.toDouble().toStringAsFixed(6);
        final text = v.toString().trim();
        final number = num.tryParse(text);
        return number == null ? text : number.toDouble().toStringAsFixed(6);
      }
      final mismatches = <Map<String,dynamic>>[];
      for (final row in local) {
        final uuid=(row['cloud_uuid']??'').toString().trim();
        if(uuid.isEmpty) continue;
        Map<String,dynamic>? remote;
        for(final candidate in cloud) {
          if((candidate['id']??'').toString()==uuid) { remote=candidate; break; }
        }
        if(remote==null) continue;
        final differences=<String,Map<String,String>>{};
        for(final field in fields[table]!.entries) {
          final lv=norm(row[field.key]), cv=norm(remote[field.value]);
          if(lv!=cv) differences[field.key]={'local':lv,'cloud':cv};
        }
        if(remote.containsKey('deleted_at') || table == 'suppliers') {
          final ld=(row['deleted_at']??'').toString().trim().isNotEmpty;
          final cd=remote.containsKey('deleted_at') &&
            (remote['deleted_at']??'').toString().trim().isNotEmpty;
          if(ld!=cd) differences['deleted_at']={'local':'$ld','cloud':'$cd'};
        }
        if(differences.isNotEmpty) {
          final item=Map<String,dynamic>.from(row);
          item['_cloud_row']=remote;
          item['_diff_fields']=differences;
          mismatches.add(item);
        }
      }
      return mismatches;
    }
    if(kind=='missing_uuid') return local.where((r)=>(r['cloud_uuid']??'').toString().trim().isEmpty).map((r)=>Map<String,dynamic>.from(r)).toList();
    if(kind=='local_only') return local.where((r){
      if(table=='suppliers' && (r['deleted_at']??'').toString().trim().isNotEmpty) return false;
      final id=(r['cloud_uuid']??'').toString().trim();
      return id.isNotEmpty&&!cloud.any((c)=>c['id']?.toString()==id);
    }).map((r)=>Map<String,dynamic>.from(r)).toList();
    return cloud.where((r)=>!localIds.contains((r['id']??'').toString())).toList();
  }

  Future<Map<String,int>> localDependencies(String table,int id) async {
    final x=await _context(), db=x['db'] as Database;
    Future<int> count(String sql,List<Object?> args) async => Sqflite.firstIntValue(await db.rawQuery(sql,args))??0;
    if(table=='purchase_headers') return {
      'အဝယ်အသေးစိတ်':await count('SELECT COUNT(*) FROM purchase_items WHERE purchase_id=?',[id]),
    };
    if(table=='products') return {
      'Stock Batch':await count('SELECT COUNT(*) FROM batches WHERE product_id=?',[id]),
      'အဝယ်မှတ်တမ်း':await count('SELECT COUNT(*) FROM purchase_items WHERE product_id=?',[id]),
      'အရောင်းမှတ်တမ်း':await count('SELECT COUNT(*) FROM sale_items WHERE product_id=?',[id]),
      'Stock Movement':await count('SELECT COUNT(*) FROM stock_movements WHERE product_id=?',[id]),
      'Stock Adjustment':await count('SELECT COUNT(*) FROM stock_adjustments WHERE product_id=?',[id]),
    };
    if(table=='batches') return {
      'အဝယ်မှတ်တမ်း':await count('SELECT COUNT(*) FROM purchase_items WHERE batch_id=?',[id]),
      'အရောင်းမှတ်တမ်း':await count('SELECT COUNT(*) FROM sale_items WHERE batch_id=?',[id]),
      'Stock Movement':await count('SELECT COUNT(*) FROM stock_movements WHERE batch_id=?',[id]),
    };
    return {};
  }

  Future<void> deleteLocal(String table,int id,{String? cloudUuid}) async {
    if(!tables.contains(table)) throw ArgumentError('Unknown table');
    final x=await _context(), db=x['db'] as Database;
    final client=x['client'] as SupabaseClient, pharmacy=x['pharmacy_id'] as String;
    // Re-check Cloud immediately before local deletion. A stale mismatch list
    // must never allow removal of a row that has since reached the server.
    final preview=await db.query(table,where:'id=?',whereArgs:[id],limit:1);
    if(preview.isEmpty) throw StateError('Local မှတ်တမ်း မတွေ့ပါ။ ပြန်စစ်ပါ။');
    final previewUuid=(preview.first['cloud_uuid']??'').toString();
    if(cloudUuid!=null&&previewUuid!=cloudUuid) throw StateError('မှတ်တမ်း ပြောင်းလဲသွားပါသည်။ စာရင်းကို ပြန်ဖွင့်ပါ။');
    if(previewUuid.isNotEmpty){
      final remote=await client.from(table).select('id').eq('id',previewUuid).eq('pharmacy_id',pharmacy).maybeSingle();
      if(remote!=null) throw StateError('ဒီမှတ်တမ်းကို Cloud မှာ တွေ့ရှိပါသည်။ Cloud/Local နှစ်ဖက်လုံး မပျက်စီးစေရန် Local-only အဖြစ် မဖျက်ပါ။ အရင် Sync အခြေအနေကို ပြန်စစ်ပါ။');
    }
    // Product deletion cascades into local child rows. Verify every child
    // Cloud UUID is absent before touching any of those rows.
    final cascadeRows=<Map<String,dynamic>>[];
    if(table=='products'){
      for(final childTable in ['batches','purchase_items','product_barcodes']){
        final children=await db.query(childTable,where:'product_id=?',whereArgs:[id]);
        for(final child in children){
          final childUuid=(child['cloud_uuid']??'').toString().trim();
          if(childUuid.isEmpty) continue;
          final remoteChild=await client.from(childTable).select('id').eq('id',childUuid).eq('pharmacy_id',pharmacy).maybeSingle();
          if(remoteChild!=null){
            throw StateError('ဆက်စပ် $childTable မှတ်တမ်းကို Cloud မှာ တွေ့ရှိသောကြောင့် ဆေး Master ကို မဖျက်နိုင်ပါ။ အရင် Sync/Cloud မှတ်တမ်းကို စစ်ဆေးပါ။');
          }
          cascadeRows.add({'table':childTable,'uuid':childUuid});
        }
      }
    }
    await db.transaction((txn) async {
      final found=await txn.query(table,where:'id=?',whereArgs:[id],limit:1);
      if(found.isEmpty) throw StateError('Local မှတ်တမ်း မတွေ့ပါ။ ပြန်စစ်ပါ။');
      final row=found.first, uuid=(row['cloud_uuid']??'').toString();
      if(cloudUuid!=null&&uuid!=cloudUuid) throw StateError('မှတ်တမ်း ပြောင်းလဲသွားပါသည်။ စာရင်းကို ပြန်ဖွင့်ပါ။');
      if(uuid.isNotEmpty){
        final inProgress=Sqflite.firstIntValue(await txn.rawQuery("SELECT COUNT(*) FROM sync_outbox WHERE entity_type=? AND entity_uuid=? AND status='in_progress'",[table,uuid]))??0;
        if(inProgress>0) throw StateError('ဒီမှတ်တမ်းကို Sync လုပ်နေဆဲဖြစ်သည်။ Sync ပြီးနောက် ပြန်ကြိုးစားပါ။');
        // Since Cloud was just confirmed absent and the user explicitly chose
        // this Local-only row for deletion, discard only its stale queued
        // upsert/delete attempts and their conflict detail. Never touch other
        // entities or any successful/synced operations.
        await txn.delete('sync_conflicts',where:'operation_uuid IN (SELECT operation_uuid FROM sync_outbox WHERE entity_type=? AND entity_uuid=? AND status IN (\'pending\',\'failed\',\'conflict\'))',whereArgs:[table,uuid]);
        await txn.delete('sync_outbox',where:'entity_type=? AND entity_uuid=? AND status IN (\'pending\',\'failed\',\'conflict\')',whereArgs:[table,uuid]);
      }
      // Clear only stale queue entries for verified Cloud-absent child rows.
      for(final child in cascadeRows){
        final childTable=child['table'] as String, childUuid=child['uuid'] as String;
        final childInProgress=Sqflite.firstIntValue(await txn.rawQuery(
          "SELECT COUNT(*) FROM sync_outbox WHERE entity_type=? AND entity_uuid=? AND status='in_progress'",
          [childTable,childUuid]))??0;
        if(childInProgress>0) throw StateError('ဆက်စပ်မှတ်တမ်းကို Sync လုပ်နေဆဲဖြစ်သည်။ Sync ပြီးနောက် ပြန်ကြိုးစားပါ။');
        await txn.delete('sync_conflicts',
          where:'operation_uuid IN (SELECT operation_uuid FROM sync_outbox WHERE entity_type=? AND entity_uuid=? AND status IN (\'pending\',\'failed\',\'conflict\'))',
          whereArgs:[childTable,childUuid]);
        await txn.delete('sync_outbox',
          where:'entity_type=? AND entity_uuid=? AND status IN (\'pending\',\'failed\',\'conflict\')',
          whereArgs:[childTable,childUuid]);
      }
      if(table=='purchase_headers'){
        final items=await txn.query('purchase_items',where:'purchase_id=?',whereArgs:[id]);
        for(final item in items){
          final batchId=item['batch_id'];
          if(batchId!=null){
            final otherPurchases = Sqflite.firstIntValue(await txn.rawQuery(
              'SELECT COUNT(*) FROM purchase_items WHERE batch_id=? AND id<>?',
              [batchId, item['id']])) ?? 0;
            if (otherPurchases == 0) {
              final refs=await txn.rawQuery('SELECT (SELECT COUNT(*) FROM sale_items WHERE batch_id=?) AS sales,(SELECT COUNT(*) FROM stock_movements WHERE batch_id=?) AS moves,(SELECT COALESCE(qty,0) FROM batches WHERE id=?) AS qty',[batchId,batchId,batchId]);
              if(refs.isNotEmpty && (((refs.first['sales'] as num).toInt()+ (refs.first['moves'] as num).toInt())>0 || ((refs.first['qty'] as num?)?.toDouble()??0)>0)){
                throw StateError('ဒီအဝယ်ဘောင်ချာမှ Batch တစ်ခုကို အရောင်း/Stock လှုပ်ရှားမှု သို့မဟုတ် လက်ကျန်ရှိနေသေးသောကြောင့် မဖျက်နိုင်ပါ။ အရင် Stock ကို စစ်ဆေးပါ။');
              }
              await txn.delete('batches',where:'id=?',whereArgs:[batchId]);
            }
          }
        }
        await txn.delete('purchase_items',where:'purchase_id=?',whereArgs:[id]);
      } else if(table=='products'){
        final deps=await txn.rawQuery('SELECT (SELECT COUNT(*) FROM sale_items WHERE product_id=?) AS sales,(SELECT COUNT(*) FROM stock_movements WHERE product_id=?) AS moves,(SELECT COUNT(*) FROM stock_adjustments WHERE product_id=?) AS adjustments,(SELECT COALESCE(SUM(qty),0) FROM batches WHERE product_id=?) AS qty',[id,id,id,id]);
        final d=deps.first;
        if(((d['sales'] as num).toInt()+(d['moves'] as num).toInt()+(d['adjustments'] as num).toInt())>0 || ((d['qty'] as num).toDouble()>0)) throw StateError('ဒီဆေးမှာ အရောင်း/Stock Movement/Adjustment မှတ်တမ်း သို့မဟုတ် လက်ကျန်ရှိနေသေးသည်။ မှတ်တမ်းများကို မပျက်စီးစေရန် မဖျက်ပေးနိုင်ပါ။ အရင်ဆုံး သက်ဆိုင်ရာ Batch နှင့် အဝယ်မှတ်တမ်းများကို စစ်ဆေးပါ။');
        final batches=await txn.query('batches',columns:['id'],where:'product_id=?',whereArgs:[id]);
        for(final b in batches){final bid=b['id']; final used=Sqflite.firstIntValue(await txn.rawQuery('SELECT (SELECT COUNT(*) FROM sale_items WHERE batch_id=?) + (SELECT COUNT(*) FROM stock_movements WHERE batch_id=?)',[bid,bid]))??0; if(used>0) throw StateError('ဆေး၏ Batch ကို အရောင်း/Stock Movement မှတ်တမ်းက အသုံးပြုထားသေးသည်။');}
        final affectedPurchases = await txn.query('purchase_items', columns: ['purchase_id'],
          where: 'product_id=?', whereArgs: [id]);
        await txn.delete('purchase_items',where:'product_id=?',whereArgs:[id]);
        for (final purchase in affectedPurchases) {
          final purchaseId = purchase['purchase_id'];
          await txn.rawUpdate('UPDATE purchase_headers SET total = COALESCE((SELECT SUM(qty * cost) FROM purchase_items WHERE purchase_id=?),0) WHERE id=?',
            [purchaseId, purchaseId]);
        }
        await txn.delete('batches',where:'product_id=?',whereArgs:[id]);
        await txn.delete('product_barcodes',where:'product_id=?',whereArgs:[id]);
      }
      final changed=await txn.delete(table,where:'id=?',whereArgs:[id]);
      if(changed!=1) throw StateError('ဖျက်ခြင်း မအောင်မြင်ပါ။');
    });
  }

  Future<void> deleteCloud(String table,String cloudId) async {
    if(!tables.contains(table)||cloudId.trim().isEmpty) throw ArgumentError('Invalid Cloud record');
    final x=await _context(), client=x['client'] as SupabaseClient, pharmacy=x['pharmacy_id'] as String;
    final result=await client.from(table).delete().eq('id',cloudId).eq('pharmacy_id',pharmacy).select('id');
    if(result.isEmpty) throw StateError('Cloud မှတ်တမ်းကို မတွေ့ပါ သို့မဟုတ် ဆက်စပ်မှတ်တမ်းရှိခြင်းကြောင့် ဖျက်မရပါ။');
  }
}

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';

class DatabaseHelper {
  DatabaseHelper._();
  static final instance = DatabaseHelper._();
  Database? _db;
  Future<Database> get database async {
    if (_db != null) return _db!;
    final dir = await getApplicationDocumentsDirectory();
    final path = p.join(dir.path, 'hein_pharmacy.sqlite');
    _db = await openDatabase(path, version: 1, onConfigure: (db) async {
      await db.execute('PRAGMA foreign_keys=ON');
    }, onCreate: (db, version) async {
      await db.execute('CREATE TABLE products(id INTEGER PRIMARY KEY AUTOINCREMENT,name TEXT NOT NULL,name_key TEXT NOT NULL UNIQUE,min_stock REAL NOT NULL DEFAULT 0)');
      await db.execute('CREATE TABLE batches(id INTEGER PRIMARY KEY AUTOINCREMENT,product_id INTEGER NOT NULL REFERENCES products(id),buying_cost REAL,selling_price REAL,qty REAL NOT NULL DEFAULT 0,expiry_date TEXT,supplier TEXT)');
      await db.execute('CREATE TABLE sales(id INTEGER PRIMARY KEY AUTOINCREMENT,created_at TEXT NOT NULL,total REAL NOT NULL DEFAULT 0)');
      await db.execute('CREATE TABLE sale_items(id INTEGER PRIMARY KEY AUTOINCREMENT,sale_id INTEGER NOT NULL REFERENCES sales(id),product_id INTEGER NOT NULL REFERENCES products(id),batch_id INTEGER,qty REAL NOT NULL,unit_price REAL NOT NULL,unit_cost REAL NOT NULL)');
      await db.execute('CREATE TABLE users(id INTEGER PRIMARY KEY AUTOINCREMENT,username TEXT UNIQUE NOT NULL,password_hash TEXT NOT NULL,role TEXT NOT NULL CHECK(role IN (\'owner\',\'staff\')))');
      await db.execute('CREATE INDEX idx_batches_product ON batches(product_id)');
      await db.execute('CREATE INDEX idx_batches_expiry ON batches(expiry_date)');
    });
    return _db!;
  }

  Future<Map<String,int>> summary() async {
    final db=await database;
    final products=Sqflite.firstIntValue(await db.rawQuery('SELECT COUNT(*) FROM products')) ?? 0;
    final units=(Sqflite.firstIntValue(await db.rawQuery('SELECT CAST(COALESCE(SUM(qty),0) AS INTEGER) FROM batches')) ?? 0);
    final low=Sqflite.firstIntValue(await db.rawQuery('SELECT COUNT(*) FROM (SELECT p.id FROM products p LEFT JOIN batches b ON b.product_id=p.id GROUP BY p.id HAVING COALESCE(SUM(b.qty),0)<=p.min_stock)')) ?? 0;
    final expiry=Sqflite.firstIntValue(await db.rawQuery("SELECT COUNT(*) FROM batches WHERE qty>0 AND expiry_date IS NOT NULL AND date(expiry_date)<=date('now','+90 days')")) ?? 0;
    return {'products':products,'units':units,'low':low,'expiry':expiry};
  }

  Future<List<Map<String,Object?>>> products(String q) async {
    final db=await database;
    return db.rawQuery('SELECT p.id,p.name,COALESCE(SUM(b.qty),0) AS qty FROM products p LEFT JOIN batches b ON b.product_id=p.id WHERE p.name LIKE ? GROUP BY p.id ORDER BY p.name',['%$q%']);
  }

  Future<List<Map<String,Object?>>> alerts() async {
    final db=await database;
    return db.rawQuery("SELECT p.name, 'Expiry: '||b.expiry_date AS type FROM batches b JOIN products p ON p.id=b.product_id WHERE b.qty>0 AND b.expiry_date IS NOT NULL AND date(b.expiry_date)<=date('now','+90 days') UNION ALL SELECT p.name, 'Low stock' FROM products p LEFT JOIN batches b ON b.product_id=p.id GROUP BY p.id HAVING COALESCE(SUM(b.qty),0)<=p.min_stock");
  }
}

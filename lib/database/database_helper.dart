import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' as ffi;
import 'package:uuid/uuid.dart';

class DatabaseHelper {
  DatabaseHelper._();
  static final instance = DatabaseHelper._();
  Database? _db;

  /// Keeps Windows SQLite files in the app-owned support directory.
  /// Documents can be redirected, synchronized, or protected by Windows
  /// folder controls; SQLite also needs to create journal/WAL files beside
  /// the database during writes. Migrate the existing database once without
  /// overwriting an already-created destination database.
  Future<String> _databasePath() async {
    if (!Platform.isWindows) {
      final dir = await getApplicationDocumentsDirectory();
      return p.join(dir.path, 'hein_pharmacy.sqlite');
    }

    final supportDir = await getApplicationSupportDirectory();
    await supportDir.create(recursive: true);
    final targetPath = p.join(supportDir.path, 'hein_pharmacy.sqlite');
    final target = File(targetPath);
    if (await target.exists()) return targetPath;

    final documentsDir = await getApplicationDocumentsDirectory();
    final legacyPath = p.join(documentsDir.path, 'hein_pharmacy.sqlite');
    final legacy = File(legacyPath);
    if (await legacy.exists()) {
      await legacy.copy(targetPath);
      // Preserve any uncheckpointed SQLite state during a first-run move.
      for (final suffix in const ['-wal', '-shm', '-journal']) {
        final sidecar = File('$legacyPath$suffix');
        if (await sidecar.exists()) {
          await sidecar.copy('$targetPath$suffix');
        }
      }
    }
    return targetPath;
  }

  Future<Database> get database async {
    if (_db != null) return _db!;
    if (Platform.isWindows) {
      // Windows desktop has no native sqflite plugin; use the bundled SQLite
      // FFI implementation while Android continues using its native driver.
      ffi.sqfliteFfiInit();
      databaseFactory = ffi.databaseFactoryFfi;
    }
    final path = await _databasePath();
    _db = await openDatabase(path, version: 11,
      onConfigure: (db) async => db.execute('PRAGMA foreign_keys=ON'),
      onCreate: (db, version) async {
        await db.execute('CREATE TABLE products(id INTEGER PRIMARY KEY AUTOINCREMENT,name TEXT NOT NULL,name_key TEXT NOT NULL UNIQUE,barcode TEXT,min_stock REAL NOT NULL DEFAULT 0)');
        await db.execute('CREATE TABLE batches(id INTEGER PRIMARY KEY AUTOINCREMENT,product_id INTEGER NOT NULL REFERENCES products(id),buying_cost REAL,selling_price REAL,qty REAL NOT NULL DEFAULT 0,expiry_date TEXT,supplier TEXT,source_key TEXT UNIQUE,created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP)');
        await _createOperationsTables(db);
        await db.execute('CREATE TABLE sales(id INTEGER PRIMARY KEY AUTOINCREMENT,created_at TEXT NOT NULL,total REAL NOT NULL DEFAULT 0,receipt_number TEXT UNIQUE,profit REAL NOT NULL DEFAULT 0)');
        await db.execute('CREATE TABLE sale_items(id INTEGER PRIMARY KEY AUTOINCREMENT,sale_id INTEGER NOT NULL REFERENCES sales(id),product_id INTEGER NOT NULL REFERENCES products(id),batch_id INTEGER,qty REAL NOT NULL,unit_price REAL NOT NULL,unit_cost REAL NOT NULL)');
        await db.execute('CREATE TABLE users(id INTEGER PRIMARY KEY AUTOINCREMENT,username TEXT UNIQUE NOT NULL,password_hash TEXT NOT NULL,role TEXT NOT NULL CHECK(role IN (\'owner\',\'staff\')))');
        await db.execute('CREATE TABLE suppliers(id INTEGER PRIMARY KEY AUTOINCREMENT,name TEXT NOT NULL UNIQUE,phone TEXT,address TEXT,note TEXT,created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP)');
        await db.execute('CREATE TABLE product_barcodes(id INTEGER PRIMARY KEY AUTOINCREMENT,product_id INTEGER NOT NULL REFERENCES products(id) ON DELETE CASCADE,barcode TEXT NOT NULL UNIQUE,kind TEXT NOT NULL DEFAULT \'manufacturer\',created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP)');
        await db.execute('CREATE INDEX idx_product_barcodes_product ON product_barcodes(product_id)');
        await db.execute('CREATE INDEX idx_batches_product ON batches(product_id)');
        await db.execute('CREATE INDEX idx_batches_expiry ON batches(expiry_date)');
        await db.execute('CREATE TABLE stock_adjustments(id INTEGER PRIMARY KEY AUTOINCREMENT,product_id INTEGER NOT NULL REFERENCES products(id),system_qty REAL NOT NULL,counted_qty REAL NOT NULL,difference REAL NOT NULL,reason TEXT NOT NULL,created_at TEXT NOT NULL)');
        // Fresh installs also need the sync metadata tables and stable IDs.
        await _ensureCloudSyncSchema(db);
      },
      onUpgrade: (db, oldVersion, newVersion) async {
        if (oldVersion < 2) {
          await db.execute('ALTER TABLE products ADD COLUMN barcode TEXT');
          await db.execute('ALTER TABLE sales ADD COLUMN receipt_number TEXT');
          await db.execute('ALTER TABLE sales ADD COLUMN profit REAL NOT NULL DEFAULT 0');
          await db.execute('CREATE TABLE IF NOT EXISTS purchase_headers(id INTEGER PRIMARY KEY AUTOINCREMENT,supplier TEXT,created_at TEXT NOT NULL,total REAL NOT NULL DEFAULT 0)');
          await db.execute('CREATE TABLE IF NOT EXISTS purchase_items(id INTEGER PRIMARY KEY AUTOINCREMENT,purchase_id INTEGER NOT NULL REFERENCES purchase_headers(id),product_id INTEGER NOT NULL REFERENCES products(id),batch_id INTEGER,qty REAL NOT NULL,cost REAL NOT NULL)');
          await db.execute('CREATE TABLE IF NOT EXISTS expenses(id INTEGER PRIMARY KEY AUTOINCREMENT,category TEXT NOT NULL,amount REAL NOT NULL,description TEXT,created_at TEXT NOT NULL)');
          await db.execute('CREATE TABLE IF NOT EXISTS stock_movements(id INTEGER PRIMARY KEY AUTOINCREMENT,product_id INTEGER NOT NULL,batch_id INTEGER,kind TEXT NOT NULL,qty REAL NOT NULL,created_at TEXT NOT NULL)');
        }
        if (oldVersion < 3) {
          await db.execute('ALTER TABLE batches ADD COLUMN source_key TEXT');
          await db.execute('CREATE UNIQUE INDEX IF NOT EXISTS idx_batches_source_key ON batches(source_key)');
        }
        if (oldVersion < 4) {
          await db.execute('CREATE TABLE IF NOT EXISTS suppliers(id INTEGER PRIMARY KEY AUTOINCREMENT,name TEXT NOT NULL UNIQUE,phone TEXT,address TEXT,note TEXT,created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP)');
        }
        if (oldVersion < 5) {
          await db.execute("INSERT OR IGNORE INTO suppliers(name) SELECT DISTINCT TRIM(supplier) FROM batches WHERE supplier IS NOT NULL AND TRIM(supplier)<>''");
          await db.execute("INSERT OR IGNORE INTO suppliers(name) SELECT DISTINCT TRIM(supplier) FROM purchase_headers WHERE supplier IS NOT NULL AND TRIM(supplier)<>''");
        }
        if (oldVersion < 6) {
          await _ensureCloudSyncSchema(db);
        }
        if (oldVersion < 7) {
          await db.execute('CREATE TABLE IF NOT EXISTS product_barcodes(id INTEGER PRIMARY KEY AUTOINCREMENT,product_id INTEGER NOT NULL REFERENCES products(id) ON DELETE CASCADE,barcode TEXT NOT NULL UNIQUE,kind TEXT NOT NULL DEFAULT \'manufacturer\',created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP)');
          await db.execute('CREATE INDEX IF NOT EXISTS idx_product_barcodes_product ON product_barcodes(product_id)');
        }
        if (oldVersion < 8) {
          await db.execute('CREATE TABLE IF NOT EXISTS stock_adjustments(id INTEGER PRIMARY KEY AUTOINCREMENT,product_id INTEGER NOT NULL REFERENCES products(id),system_qty REAL NOT NULL,counted_qty REAL NOT NULL,difference REAL NOT NULL,reason TEXT NOT NULL,created_at TEXT NOT NULL)');
        }
        if (oldVersion < 9) {
          // Add stable cloud IDs to barcode mappings and stock adjustment history.
          // Existing local integer IDs and all pharmacy data remain unchanged.
          await _ensureCloudSyncSchema(db);
        }
        if (oldVersion < 10) {
          // Link each adjustment movement to its exact parent adjustment.
          // Existing rows remain unlinked and are deliberately not guessed by timestamp.
          await _ensureCloudSyncSchema(db);
        }
        if (oldVersion < 11) {
          // Never require a destructive local reset during an app upgrade.
          // Existing stock, transactions, outbox and conflict history stay intact.
          await db.insert('sync_state', {
            'key': 'fresh_start_required',
            'value': 'false',
            'updated_at': DateTime.now().toUtc().toIso8601String(),
          }, conflictAlgorithm: ConflictAlgorithm.replace);
        }
      });
    return _db!;
  }

  static Future<void> _createOperationsTables(Database db) async {
    await db.execute('CREATE TABLE purchase_headers(id INTEGER PRIMARY KEY AUTOINCREMENT,supplier TEXT,created_at TEXT NOT NULL,total REAL NOT NULL DEFAULT 0)');
    await db.execute('CREATE TABLE purchase_items(id INTEGER PRIMARY KEY AUTOINCREMENT,purchase_id INTEGER NOT NULL REFERENCES purchase_headers(id),product_id INTEGER NOT NULL REFERENCES products(id),batch_id INTEGER,qty REAL NOT NULL,cost REAL NOT NULL)');
    await db.execute('CREATE TABLE expenses(id INTEGER PRIMARY KEY AUTOINCREMENT,category TEXT NOT NULL,amount REAL NOT NULL,description TEXT,created_at TEXT NOT NULL)');
    await db.execute('CREATE TABLE stock_movements(id INTEGER PRIMARY KEY AUTOINCREMENT,product_id INTEGER NOT NULL,batch_id INTEGER,kind TEXT NOT NULL,qty REAL NOT NULL,created_at TEXT NOT NULL)');
  }


  /// Adds stable cross-device identity and local sync bookkeeping without
  /// changing any pharmacy transaction or stock calculation.
  Future<void> _ensureCloudSyncSchema(Database db) async {
    const uuid = Uuid();
    const tables = [
      'products', 'batches', 'purchase_headers', 'purchase_items',
      'sales', 'sale_items', 'stock_movements', 'suppliers', 'expenses',
      'product_barcodes', 'stock_adjustments',
    ];
    for (final table in tables) {
      final info = await db.rawQuery('PRAGMA table_info($table)');
      final columns = info.map((row) => row['name'] as String).toSet();
      if (info.isEmpty) continue;
      if (table == 'stock_movements' && !columns.contains('adjustment_id')) {
        await db.execute('ALTER TABLE stock_movements ADD COLUMN adjustment_id INTEGER');
      }
      if (!columns.contains('cloud_uuid')) {
        await db.execute('ALTER TABLE $table ADD COLUMN cloud_uuid TEXT');
      }
      if (!columns.contains('sync_version')) {
        await db.execute('ALTER TABLE $table ADD COLUMN sync_version INTEGER NOT NULL DEFAULT 1');
      }
      if (!columns.contains('sync_status')) {
        await db.execute("ALTER TABLE $table ADD COLUMN sync_status TEXT NOT NULL DEFAULT 'local'");
      }
      if (!columns.contains('sync_updated_at')) {
        await db.execute('ALTER TABLE $table ADD COLUMN sync_updated_at TEXT');
      }
      if (!columns.contains('deleted_at')) {
        await db.execute('ALTER TABLE $table ADD COLUMN deleted_at TEXT');
      }
      final rows = await db.query(table, columns: ['id', 'cloud_uuid']);
      for (final row in rows) {
        final current = (row['cloud_uuid'] ?? '').toString();
        if (current.isEmpty) {
          await db.update(table, {
            'cloud_uuid': uuid.v4(),
            'sync_updated_at': DateTime.now().toUtc().toIso8601String(),
          }, where: 'id=?', whereArgs: [row['id']]);
        }
      }
      await db.execute('CREATE UNIQUE INDEX IF NOT EXISTS idx_${table}_cloud_uuid ON $table(cloud_uuid)');
    }
    await db.execute('''
      CREATE TABLE IF NOT EXISTS sync_outbox (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        operation_uuid TEXT NOT NULL UNIQUE,
        entity_type TEXT NOT NULL,
        entity_uuid TEXT NOT NULL,
        operation TEXT NOT NULL CHECK(operation IN ('upsert','delete')),
        payload TEXT NOT NULL,
        created_at TEXT NOT NULL,
        attempts INTEGER NOT NULL DEFAULT 0,
        last_error TEXT,
        status TEXT NOT NULL DEFAULT 'pending'
          CHECK(status IN ('pending','in_progress','synced','conflict','failed'))
      )
    ''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_sync_outbox_status_created ON sync_outbox(status, created_at)');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS sync_state (
        key TEXT PRIMARY KEY,
        value TEXT,
        updated_at TEXT NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS sync_conflicts (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        operation_uuid TEXT NOT NULL UNIQUE,
        entity_type TEXT NOT NULL,
        entity_uuid TEXT NOT NULL,
        local_payload TEXT NOT NULL,
        server_payload TEXT,
        reason TEXT NOT NULL,
        created_at TEXT NOT NULL,
        resolved_at TEXT
      )
    ''');
  }

  /// Adds a row snapshot to the durable local outbox inside the caller's transaction.
  /// The cloud worker can later replay this operation idempotently by operation_uuid.
  Future<void> _queueSyncRow(
    DatabaseExecutor txn,
    String table,
    int id,
  ) async {
    final rows = await txn.query(table, where: 'id=?', whereArgs: [id], limit: 1);
    if (rows.isEmpty) return;
    final row = Map<String, Object?>.from(rows.first);
    var entityUuid = (row['cloud_uuid'] ?? '').toString().trim();
    // Older local rows (especially suppliers created before cloud sync was enabled)
    // may have a null/blank UUID. Repair the identity in-place before enqueueing
    // instead of aborting the entire Excel import transaction.
    if (entityUuid.isEmpty) {
      entityUuid = const Uuid().v4();
      await txn.update(
        table,
        {
          'cloud_uuid': entityUuid,
          'sync_updated_at': DateTime.now().toUtc().toIso8601String(),
        },
        where: 'id=?',
        whereArgs: [id],
      );
    }
    final now = DateTime.now().toUtc().toIso8601String();
    await txn.update(table, {
      'sync_status': 'pending',
      'sync_version': ((row['sync_version'] as num?)?.toInt() ?? 1) + 1,
      'sync_updated_at': now,
    }, where: 'id=?', whereArgs: [id]);
    final refreshed = await txn.query(table, where: 'id=?', whereArgs: [id], limit: 1);
    await txn.insert('sync_outbox', {
      'operation_uuid': const Uuid().v4(),
      'entity_type': table,
      'entity_uuid': entityUuid,
      'operation': 'upsert',
      'payload': jsonEncode(refreshed.first),
      'created_at': now,
      'status': 'pending',
    });
  }

  /// Read-only pre-sync integrity report. Never changes local or cloud data.
  Future<Map<String, int>> cloudSyncPreflight() async {
    final db = await database;
    final report = <String, int>{};
    const tables = [
      'products', 'batches', 'suppliers', 'purchase_headers',
      'purchase_items', 'sales', 'sale_items', 'stock_movements',
      'expenses', 'product_barcodes', 'stock_adjustments',
    ];
    for (final table in tables) {
      final value = Sqflite.firstIntValue(await db.rawQuery(
        "SELECT COUNT(*) FROM $table WHERE cloud_uuid IS NULL OR TRIM(cloud_uuid) = ''",
      )) ?? 0;
      report['missing_uuid_$table'] = value;
    }
    report['orphan_batches'] = Sqflite.firstIntValue(await db.rawQuery(
      'SELECT COUNT(*) FROM batches b LEFT JOIN products p ON p.id=b.product_id WHERE p.id IS NULL',
    )) ?? 0;
    report['orphan_purchase_items'] = Sqflite.firstIntValue(await db.rawQuery(
      'SELECT COUNT(*) FROM purchase_items i LEFT JOIN purchase_headers h ON h.id=i.purchase_id LEFT JOIN products p ON p.id=i.product_id WHERE h.id IS NULL OR p.id IS NULL',
    )) ?? 0;
    report['orphan_sale_items'] = Sqflite.firstIntValue(await db.rawQuery(
      'SELECT COUNT(*) FROM sale_items i LEFT JOIN sales s ON s.id=i.sale_id LEFT JOIN products p ON p.id=i.product_id WHERE s.id IS NULL OR p.id IS NULL',
    )) ?? 0;
    report['outbox_pending'] = Sqflite.firstIntValue(await db.rawQuery(
      "SELECT COUNT(*) FROM sync_outbox WHERE status IN ('pending','failed','in_progress')",
    )) ?? 0;
    report['outbox_conflicts'] = Sqflite.firstIntValue(await db.rawQuery(
      "SELECT COUNT(*) FROM sync_outbox WHERE status='conflict'",
    )) ?? 0;
    return report;
  }

  /// Writes a consistent, portable JSON backup without modifying live data.
  /// The file contains all pharmacy tables, including sync metadata and history.
  Future<File> createBackup() async {
    final db = await database;
    const tables = [
      'products', 'batches', 'purchase_headers', 'purchase_items',
      'sales', 'sale_items', 'stock_movements', 'suppliers', 'expenses', 'users',
      'sync_outbox', 'sync_state', 'sync_conflicts', 'product_barcodes', 'stock_adjustments',
    ];
    final snapshot = <String, Object?>{
      'format': 'hein-pharmacy-backup',
      'format_version': 1,
      'database_version': 11,
      'created_at': DateTime.now().toUtc().toIso8601String(),
      'tables': <String, Object?>{},
    };
    final data = <String, Object?>{};
    await db.transaction((txn) async {
      for (final table in tables) {
        final exists = await txn.rawQuery(
          "SELECT name FROM sqlite_master WHERE type='table' AND name=?",
          [table],
        );
        if (exists.isEmpty) continue;
        data[table] = await txn.query(table);
      }
    }, exclusive: true);
    snapshot['tables'] = data;
    final directory = await getApplicationDocumentsDirectory();
    final backupDir = Directory(p.join(directory.path, 'backups'));
    if (!await backupDir.exists()) await backupDir.create(recursive: true);
    final stamp = DateTime.now().toUtc().toIso8601String().replaceAll(':', '-');
    final file = File(p.join(backupDir.path, 'hein-pharmacy-$stamp.json'));
    await file.writeAsString(const JsonEncoder.withIndent('  ').convert(snapshot), flush: true);
    return file;
  }

  /// Restores a version-1 backup after validating its complete table set.
  /// A fresh safety backup is written before any live rows are replaced.
  Future<File> restoreBackup(File backupFile) async {
    final decoded = jsonDecode(await backupFile.readAsString());
    if (decoded is! Map<String, dynamic> ||
        decoded['format'] != 'hein-pharmacy-backup' ||
        decoded['format_version'] != 1 ||
        !(decoded['database_version'] == 6 || decoded['database_version'] == 7 || decoded['database_version'] == 8 || decoded['database_version'] == 9 || decoded['database_version'] == 10 || decoded['database_version'] == 11) ||
        decoded['tables'] is! Map<String, dynamic>) {
      throw FormatException('Backup ဖိုင်အမျိုးအစား သို့မဟုတ် Version မကိုက်ညီပါ');
    }

    final requiredTables = <String>[
      'products', 'batches', 'purchase_headers', 'purchase_items',
      'sales', 'sale_items', 'stock_movements', 'suppliers', 'expenses',
      'users', 'sync_outbox', 'sync_state', 'sync_conflicts',
    ];
    if (decoded['database_version'] >= 7) requiredTables.add('product_barcodes');
    if (decoded['database_version'] >= 8) requiredTables.add('stock_adjustments');
    final tables = Map<String, dynamic>.from(decoded['tables'] as Map);
    for (final table in requiredTables) {
      final rows = tables[table];
      if (rows is! List) {
        throw FormatException('Backup ထဲတွင် $table စာရင်း မပြည့်စုံပါ');
      }
      for (final row in rows) {
        if (row is! Map) {
          throw FormatException('$table ထဲရှိ မှတ်တမ်းပုံစံ မမှန်ပါ');
        }
      }
    }

    final db = await database;
    // Validate every incoming column against the installed schema before
    // making a safety copy or touching the current pharmacy data.
    for (final table in requiredTables) {
      final info = await db.rawQuery('PRAGMA table_info($table)');
      if (info.isEmpty) {
        throw StateError('လက်ရှိ Database တွင် $table table မရှိပါ');
      }
      final columns = info.map((row) => row['name'] as String).toSet();
      for (final rawRow in tables[table] as List) {
        final row = Map<String, Object?>.from(rawRow as Map);
        final unknown = row.keys.where((key) => !columns.contains(key));
        if (unknown.isNotEmpty) {
          throw FormatException('$table တွင် မသိသော Column ပါဝင်နေသည်: ${unknown.join(', ')}');
        }
      }
    }

    // Never overwrite the only copy: retain a timestamped backup first.
    final safetyBackup = await createBackup();
    const deleteOrder = <String>[
      'sale_items', 'purchase_items', 'stock_movements', 'stock_adjustments', 'batches',
      'sales', 'purchase_headers', 'expenses', 'suppliers', 'products',
      'users', 'sync_outbox', 'sync_state', 'sync_conflicts', 'product_barcodes',
    ];
    const insertOrder = <String>[
      'products', 'suppliers', 'batches', 'purchase_headers',
      'purchase_items', 'sales', 'sale_items', 'expenses',
      'stock_movements', 'users', 'sync_outbox', 'sync_state',
      'sync_conflicts', 'product_barcodes', 'stock_adjustments',
    ];

    await db.transaction((txn) async {
      for (final table in deleteOrder) {
        await txn.delete(table);
      }
      for (final table in insertOrder) {
        if (!tables.containsKey(table)) continue;
        for (final rawRow in tables[table] as List) {
          final row = Map<String, Object?>.from(rawRow as Map);
          await txn.insert(table, row);
        }
      }
    }, exclusive: true);
    return safetyBackup;
  }

  Future<Map<String, int>> summary() async {
    final db = await database;
    final products = Sqflite.firstIntValue(await db.rawQuery('SELECT COUNT(*) FROM products')) ?? 0;
    final low = Sqflite.firstIntValue(await db.rawQuery('SELECT COUNT(*) FROM (SELECT p.id FROM products p LEFT JOIN batches b ON b.product_id=p.id AND b.deleted_at IS NULL WHERE p.deleted_at IS NULL GROUP BY p.id HAVING COALESCE(SUM(b.qty),0)<=p.min_stock)')) ?? 0;
    final expiryCutoff = DateTime.now().add(const Duration(days: 90));
    final expiryCutoffDate = '${expiryCutoff.year.toString().padLeft(4, '0')}-${expiryCutoff.month.toString().padLeft(2, '0')}-${expiryCutoff.day.toString().padLeft(2, '0')}';
    final expiry = Sqflite.firstIntValue(await db.rawQuery(
      'SELECT COUNT(*) FROM batches WHERE deleted_at IS NULL AND qty>0 AND expiry_date IS NOT NULL AND date(expiry_date)<=date(?)',
      [expiryCutoffDate],
    )) ?? 0;
    final now = DateTime.now();
    final dayStart = '${now.year.toString().padLeft(4, '0')}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}';
    final tomorrow = now.add(const Duration(days: 1));
    final dayEnd = '${tomorrow.year.toString().padLeft(4, '0')}-${tomorrow.month.toString().padLeft(2, '0')}-${tomorrow.day.toString().padLeft(2, '0')}';
    final sales = Sqflite.firstIntValue(await db.rawQuery(
      """SELECT CAST(COALESCE(SUM(total),0) AS INTEGER) FROM sales
      WHERE date(CASE
        WHEN created_at LIKE '%Z' OR created_at LIKE '%+__:__'
          OR created_at LIKE '%-__:__'
        THEN datetime(created_at, 'localtime')
        ELSE created_at
      END) >= date(?) AND date(CASE
        WHEN created_at LIKE '%Z' OR created_at LIKE '%+__:__'
          OR created_at LIKE '%-__:__'
        THEN datetime(created_at, 'localtime')
        ELSE created_at
      END) < date(?)""",
      [dayStart, dayEnd],
    )) ?? 0;
    return {'products': products, 'low': low, 'expiry': expiry, 'sales': sales};
  }

  Future<List<Map<String, Object?>>> products(String q) async {
    final db = await database;
    return db.rawQuery("""
      SELECT p.id,p.name,p.barcode,
        (SELECT GROUP_CONCAT(pb.barcode, ', ') FROM product_barcodes pb WHERE pb.product_id=p.id) AS manufacturer_barcodes,
        COALESCE(SUM(b.qty),0) AS qty,COALESCE((
          SELECT b_price.selling_price FROM batches b_price
          WHERE b_price.product_id=p.id AND b_price.deleted_at IS NULL
          ORDER BY b_price.created_at DESC,b_price.id DESC LIMIT 1
        ),0) AS price,
        (SELECT b2.buying_cost FROM batches b2
          WHERE b2.product_id=p.id AND b2.deleted_at IS NULL
          ORDER BY b2.created_at DESC,b2.id DESC LIMIT 1) AS latest_buying_cost,
        (SELECT b2.selling_price FROM batches b2
          WHERE b2.product_id=p.id AND b2.deleted_at IS NULL
          ORDER BY b2.created_at DESC,b2.id DESC LIMIT 1) AS latest_selling_price,
        (SELECT b2.supplier FROM batches b2
          WHERE b2.product_id=p.id AND b2.deleted_at IS NULL
          ORDER BY b2.created_at DESC,b2.id DESC LIMIT 1) AS latest_supplier,
        (SELECT b2.created_at FROM batches b2
          WHERE b2.product_id=p.id AND b2.deleted_at IS NULL
          ORDER BY b2.created_at DESC,b2.id DESC LIMIT 1) AS latest_purchase_date
      FROM products p LEFT JOIN batches b ON b.product_id=p.id AND b.deleted_at IS NULL
      WHERE p.deleted_at IS NULL AND (p.name LIKE ? OR COALESCE(p.barcode,'') LIKE ?
        OR EXISTS(SELECT 1 FROM product_barcodes pb WHERE pb.product_id=p.id AND pb.barcode LIKE ?))
      GROUP BY p.id ORDER BY p.name
    """, ['%$q%', '%$q%', '%$q%']);
  }

  /// Updates the current selling price for every active batch of a medicine.
  /// Sale-item unit_price snapshots are deliberately left unchanged.
  Future<int> updateProductSellingPrice({
    required int productId,
    required double sellingPrice,
  }) async {
    if (sellingPrice < 0 || !sellingPrice.isFinite) {
      throw Exception('ရောင်းဈေး မှန်ကန်စွာ ဖြည့်ပါ');
    }
    final db = await database;
    return db.transaction((txn) async {
      final product = await txn.query(
        'products',
        columns: ['id'],
        where: 'id=? AND deleted_at IS NULL',
        whereArgs: [productId],
        limit: 1,
      );
      if (product.isEmpty) throw Exception('ဆေးစာရင်း မတွေ့ပါ');
      final batches = await txn.query(
        'batches',
        columns: ['id'],
        where: 'product_id=? AND deleted_at IS NULL',
        whereArgs: [productId],
      );
      if (batches.isEmpty) {
        throw Exception('ဒီဆေးအတွက် Stock Batch မရှိသေးပါ။ အဝယ်စာရင်းမှ Stock အရင်ထည့်ပါ။');
      }
      for (final batch in batches) {
        final id = (batch['id'] as num).toInt();
        await txn.update(
          'batches',
          {'selling_price': sellingPrice},
          where: 'id=?',
          whereArgs: [id],
        );
        await _queueSyncRow(txn, 'batches', id);
      }
      return batches.length;
    });
  }

  /// Returns active stock batches with supplier metadata for cleanup/audit.
  /// Empty supplier values are kept separate so mistaken imports are easy to find.
  Future<List<Map<String, Object?>>> stockBatchesForCleanup(
    String query, {bool missingSupplierOnly = false}
  ) async {
    final db = await database;
    final supplierClause = missingSupplierOnly
        ? "AND (b.supplier IS NULL OR TRIM(b.supplier) = '')"
        : '';
    return db.rawQuery("""
      SELECT b.id AS batch_id, b.product_id, p.name AS product_name,
        p.barcode, b.supplier, b.qty, b.buying_cost, b.selling_price,
        b.expiry_date, b.created_at,
        (SELECT COUNT(*) FROM purchase_items pi WHERE pi.batch_id=b.id) AS purchase_refs,
        (SELECT COUNT(*) FROM sale_items si WHERE si.batch_id=b.id) AS sale_refs,
        (SELECT COUNT(*) FROM stock_movements sm WHERE sm.batch_id=b.id) AS movement_refs
      FROM batches b JOIN products p ON p.id=b.product_id
      WHERE b.deleted_at IS NULL AND p.deleted_at IS NULL
        $supplierClause
        AND (p.name LIKE ? OR COALESCE(b.supplier,'') LIKE ?
          OR COALESCE(p.barcode,'') LIKE ? OR CAST(b.id AS TEXT) LIKE ?)
      ORDER BY CASE WHEN b.supplier IS NULL OR TRIM(b.supplier)='' THEN 0 ELSE 1 END,
        p.name COLLATE NOCASE, b.created_at DESC, b.id DESC
    """, ['%$query%', '%$query%', '%$query%', '%$query%']);
  }

  /// Soft-deletes only an unreferenced batch. Historical purchase/sale/movement
  /// records are never detached or erased. The tombstone is synced as an upsert.
  Future<void> softDeleteUnreferencedBatch(int batchId) async {
    final db = await database;
    await db.transaction((txn) async {
      final rows = await txn.query('batches',
        where: 'id=? AND deleted_at IS NULL', whereArgs: [batchId], limit: 1);
      if (rows.isEmpty) throw Exception('ရွေးထားသော Batch မတွေ့ပါ သို့မဟုတ် ဖျက်ပြီးသားဖြစ်သည်');
      final refs = await txn.rawQuery("""
        SELECT
          (SELECT COUNT(*) FROM purchase_items WHERE batch_id=?) AS purchases,
          (SELECT COUNT(*) FROM sale_items WHERE batch_id=?) AS sales,
          (SELECT COUNT(*) FROM stock_movements WHERE batch_id=?) AS movements
      """, [batchId, batchId, batchId]);
      final row = refs.first;
      final purchases = (row['purchases'] as num).toInt();
      final sales = (row['sales'] as num).toInt();
      final movements = (row['movements'] as num).toInt();
      if (purchases + sales + movements > 0) {
        throw Exception('ဒီ Batch ကို အဝယ်/အရောင်း/Stock လှုပ်ရှားမှုမှတ်တမ်းများက အသုံးပြုထားသောကြောင့် တိုက်ရိုက်ဖျက်မရပါ။ Transaction Correction မှတစ်ဆင့် ပြင်ဆင်ပါ။');
      }
      final now = DateTime.now().toUtc().toIso8601String();
      await txn.update('batches', {'deleted_at': now},
        where: 'id=?', whereArgs: [batchId]);
      await _queueSyncRow(txn, 'batches', batchId);
    });
  }

  /// Soft-deletes an empty catalogue item only when no active batches or
  /// historical sale/purchase rows depend on it.
  Future<void> softDeleteUnusedProduct(int productId) async {
    final db = await database;
    await db.transaction((txn) async {
      final rows = await txn.query('products',
        where: 'id=? AND deleted_at IS NULL', whereArgs: [productId], limit: 1);
      if (rows.isEmpty) throw Exception('ဆေးစာရင်း မတွေ့ပါ သို့မဟုတ် ဖျက်ပြီးသားဖြစ်သည်');
      final counts = await txn.rawQuery("""
        SELECT
          (SELECT COUNT(*) FROM batches WHERE product_id=? AND deleted_at IS NULL) AS batches,
          (SELECT COUNT(*) FROM sale_items WHERE product_id=?) AS sales,
          (SELECT COUNT(*) FROM purchase_items WHERE product_id=?) AS purchases
      """, [productId, productId, productId]);
      final c = counts.first;
      if (((c['batches'] as num).toInt() + (c['sales'] as num).toInt() +
          (c['purchases'] as num).toInt()) > 0) {
        throw Exception('ဒီဆေးမှာ Batch သို့မဟုတ် အဝယ်/အရောင်းမှတ်တမ်းရှိနေသေးသောကြောင့် ဖျက်မရပါ။ အရင်ဆုံး Batch နှင့် Transaction ကို စစ်ဆေးပါ။');
      }
      final now = DateTime.now().toUtc().toIso8601String();
      await txn.update('products', {'deleted_at': now},
        where: 'id=?', whereArgs: [productId]);
      await _queueSyncRow(txn, 'products', productId);
    });
  }

  Future<int> linkManufacturerBarcode({required int productId, required String barcode}) async {
    final db = await database;
    final code = barcode.trim();
    if (code.isEmpty) throw Exception('Barcode မရှိပါ');
    final owner = await db.query('products', columns: ['id','name'], where: 'id=?', whereArgs: [productId], limit: 1);
    if (owner.isEmpty) throw Exception('ရွေးထားသော ဆေး မတွေ့ပါ');
    final duplicate = await db.rawQuery("""
      SELECT p.name FROM products p WHERE p.barcode=?
      UNION ALL
      SELECT p.name FROM product_barcodes pb JOIN products p ON p.id=pb.product_id WHERE pb.barcode=?
      LIMIT 1
    """, [code, code]);
    if (duplicate.isNotEmpty) {
      if ((duplicate.first['name'] ?? '').toString() == owner.first['name'].toString()) {
        throw Exception('ဒီ Barcode ကို ဒီဆေးနဲ့ ချိတ်ထားပြီးသားပါ');
      }
      throw Exception('ဒီ Barcode ကို ${duplicate.first['name']} ဆေးမှာ အသုံးပြုပြီးသားပါ');
    }
    return db.transaction((txn) async {
      final id = await txn.insert('product_barcodes', {
        'product_id': productId, 'barcode': code, 'kind': 'manufacturer',
      });
      await _queueSyncRow(txn, 'product_barcodes', id);
      return id;
    });
  }

  Future<Map<String, Object?>?> productByAnyBarcode(String barcode) async {
    final db = await database;
    final code = barcode.trim();
    final rows = await db.rawQuery("""
      SELECT p.id,p.name,p.barcode,
        (SELECT GROUP_CONCAT(pb.barcode, ', ') FROM product_barcodes pb WHERE pb.product_id=p.id) AS manufacturer_barcodes,
        COALESCE((SELECT SUM(b.qty) FROM batches b WHERE b.product_id=p.id AND b.deleted_at IS NULL),0) AS qty,
        COALESCE((
          SELECT b_price.selling_price FROM batches b_price
          WHERE b_price.product_id=p.id AND b_price.deleted_at IS NULL
          ORDER BY b_price.created_at DESC,b_price.id DESC LIMIT 1
        ),0) AS price,
        (SELECT b.buying_cost FROM batches b WHERE b.product_id=p.id AND b.deleted_at IS NULL ORDER BY b.created_at DESC,b.id DESC LIMIT 1) AS latest_buying_cost,
        (SELECT b.selling_price FROM batches b WHERE b.product_id=p.id AND b.deleted_at IS NULL ORDER BY b.created_at DESC,b.id DESC LIMIT 1) AS latest_selling_price,
        (SELECT b.supplier FROM batches b WHERE b.product_id=p.id AND b.deleted_at IS NULL ORDER BY b.created_at DESC,b.id DESC LIMIT 1) AS latest_supplier,
        (SELECT b.created_at FROM batches b WHERE b.product_id=p.id AND b.deleted_at IS NULL ORDER BY b.created_at DESC,b.id DESC LIMIT 1) AS latest_purchase_date
      FROM products p
      WHERE p.deleted_at IS NULL AND (p.barcode=? OR EXISTS(SELECT 1 FROM product_barcodes pb WHERE pb.product_id=p.id AND pb.barcode=?))
      LIMIT 2
    """, [code, code]);
    return rows.length == 1 ? rows.first : null;
  }

  /// Assigns stable internal IDs to existing medicines that have no barcode.
  /// Runs in one local transaction and leaves medicine/stock/price records untouched.
  Future<int> generateMissingMedicineCodes() async {
    final db = await database;
    return db.transaction((txn) async {
      final rows = await txn.query(
        'products',
        columns: ['id'],
        where: "barcode IS NULL OR TRIM(barcode) = ''",
        orderBy: 'id ASC',
      );
      var updated = 0;
      for (final row in rows) {
        var code = '';
        var exists = true;
        while (exists) {
          code = 'HEIN-${Uuid().v4().replaceAll('-', '').substring(0, 12).toUpperCase()}';
          final matches = await txn.query(
            'products',
            columns: ['id'],
            where: 'barcode = ?',
            whereArgs: [code],
            limit: 1,
          );
          exists = matches.isNotEmpty;
        }
        final productId = (row['id'] as num).toInt();
        await txn.update(
          'products',
          {'barcode': code},
          where: "id = ? AND (barcode IS NULL OR TRIM(barcode) = '')",
          whereArgs: [productId],
        );
        await _queueSyncRow(txn, 'products', productId);
        updated++;
      }
      return updated;
    });
  }

  Future<List<Map<String, Object?>>> alerts() async {
    final db = await database;
    final expiryCutoff = DateTime.now().add(const Duration(days: 90));
    final expiryCutoffDate = '${expiryCutoff.year.toString().padLeft(4, '0')}-${expiryCutoff.month.toString().padLeft(2, '0')}-${expiryCutoff.day.toString().padLeft(2, '0')}';
    return db.rawQuery("""
      SELECT p.name, 'Low stock' AS type,
        COALESCE(SUM(b.qty),0) AS qty, p.min_stock AS min_stock,
        NULL AS expiry_date
      FROM products p LEFT JOIN batches b ON b.product_id=p.id AND b.deleted_at IS NULL
      WHERE p.deleted_at IS NULL
      GROUP BY p.id
      HAVING COALESCE(SUM(b.qty),0)<=p.min_stock
      UNION ALL
      SELECT p.name, 'Expiry:' AS type, b.qty AS qty,
        NULL AS min_stock, b.expiry_date AS expiry_date
      FROM batches b JOIN products p ON p.id=b.product_id
      WHERE b.deleted_at IS NULL AND p.deleted_at IS NULL AND b.qty>0 AND b.expiry_date IS NOT NULL
        AND date(b.expiry_date)<=date(?)
      ORDER BY type, name
    """, [expiryCutoffDate]);
  }

  /// Corrects batch expiry dates and queues every changed batch atomically.
  /// This keeps local edits and the durable Cloud outbox in the same transaction.
  Future<void> updateBatchExpiryDates(Map<int, String> corrections) async {
    if (corrections.isEmpty) return;
    final db = await database;
    await db.transaction((txn) async {
      for (final entry in corrections.entries) {
        final batchId = entry.key;
        final existing = await txn.query(
          'batches',
          columns: ['id'],
          where: 'id = ? AND deleted_at IS NULL',
          whereArgs: [batchId],
          limit: 1,
        );
        if (existing.isEmpty) continue;
        await txn.update(
          'batches',
          {'expiry_date': entry.value},
          where: 'id = ?',
          whereArgs: [batchId],
        );
        await _queueSyncRow(txn, 'batches', batchId);
      }
    });
  }

  Future<int> importCatalogue(List<Map<String, Object?>> rows) async {
    final db = await database;
    var importedBatches = 0;
    await db.transaction((txn) async {
      final legacyUsed = <int>{};
      final queuedSuppliers = <int>{};
      for (final row in rows) {
        final name = (row['name'] ?? '').toString().trim();
        if (name.isEmpty) continue;
        for (final field in ['qty', 'cost', 'price', 'min']) {
          final value = row[field];
          if (value is num && !value.toDouble().isFinite) {
            throw FormatException('Excel Import တွင် $field တန်ဖိုး မမှန်ပါ');
          }
          if ((field == 'cost' || field == 'price' || field == 'min') &&
              value is num && value < 0) {
            throw FormatException('Excel Import တွင် $field သည် အနုတ်မဖြစ်ရပါ');
          }
        }
        final key = name.replaceAll(RegExp(r'\\s+'), ' ').toLowerCase();
        final existing = await txn.query(
          'products', where: 'name_key=?', whereArgs: [key], limit: 1,
        );
        final productId = existing.isEmpty
            ? await txn.insert('products', {
                'name': name,
                'name_key': key,
                'barcode': row['barcode'],
                'min_stock': (row['min'] as num?)?.toDouble() ?? 0,
              })
            : (existing.first['id'] as num).toInt();
        if (existing.isEmpty) {
          await _queueSyncRow(txn, 'products', productId);
        } else {
          final nextMin = (row['min'] as num?)?.toDouble() ?? 0;
          final oldMin = (existing.first['min_stock'] as num?)?.toDouble() ?? 0;
          if (oldMin != nextMin) {
            await txn.update('products', {'min_stock': nextMin},
                where: 'id=?', whereArgs: [productId]);
            await _queueSyncRow(txn, 'products', productId);
          }
        }

        final supplierName = (row['supplier'] ?? '').toString().trim();
        final supplierPhone = (row['supplier_phone'] ?? '').toString().trim();
        if (supplierName.isNotEmpty) {
          final existingSupplier = await txn.query(
            'suppliers',
            columns: ['id'],
            where: 'LOWER(TRIM(name))=LOWER(?) AND deleted_at IS NULL',
            whereArgs: [supplierName],
            limit: 1,
          );
          await txn.insert('suppliers', {
            'name': supplierName,
            'phone': supplierPhone.isEmpty ? null : supplierPhone,
          }, conflictAlgorithm: ConflictAlgorithm.ignore);
          final supplierRows = await txn.query(
            'suppliers',
            columns: ['id', 'phone'],
            where: 'LOWER(TRIM(name))=LOWER(?) AND deleted_at IS NULL',
            whereArgs: [supplierName],
            limit: 1,
          );
          if (supplierRows.isNotEmpty) {
            final supplierId = (supplierRows.first['id'] as num).toInt();
            final oldPhone = (supplierRows.first['phone'] ?? '').toString().trim();
            final supplierCreated = existingSupplier.isEmpty;
            var phoneChanged = false;
            if (supplierPhone.isNotEmpty && supplierPhone != oldPhone) {
              await txn.update('suppliers', {'phone': supplierPhone},
                  where: 'id=?', whereArgs: [supplierId]);
              phoneChanged = true;
            }
            // Re-importing the same Master_Sheet must not create a new
            // outbox mutation for an unchanged supplier.
            if ((queuedSuppliers.add(supplierId) && supplierCreated) ||
                phoneChanged) {
              await _queueSyncRow(txn, 'suppliers', supplierId);
            }
          }
        }

        final sourceKey = (row['source_key'] ?? '').toString();
        if (sourceKey.isEmpty) continue;
        final alreadyImported = await txn.query(
          'batches', where: 'source_key=?', whereArgs: [sourceKey], limit: 1,
        );
        if (alreadyImported.isNotEmpty) continue;
        final batchValues = {
          'product_id': productId,
          'buying_cost': (row['cost'] as num?)?.toDouble(),
          'selling_price': (row['price'] as num?)?.toDouble(),
          'qty': ((row['qty'] as num?)?.toDouble() ?? 0)
              .clamp(0, double.infinity),
          'expiry_date': row['expiry'],
          'supplier': row['supplier'],
          'source_key': sourceKey,
        };
        final legacy = await txn.query(
          'batches',
          where: 'product_id=? AND source_key IS NULL',
          whereArgs: [productId],
          limit: 1,
        );
        int batchId;
        if (legacy.isNotEmpty &&
            !legacyUsed.contains((legacy.first['id'] as num).toInt())) {
          batchId = (legacy.first['id'] as num).toInt();
          final previousQty =
              (legacy.first['qty'] as num?)?.toDouble() ?? 0;
          final importedQty = (batchValues['qty'] as num?)?.toDouble() ?? 0;
          final quantityDifference = importedQty - previousQty;

          // Re-importing a legacy batch can change its quantity. Record that
          // change as an audited stock adjustment so later offline replay can
          // reconstruct the exact event-time quantity from movement history.
          if (quantityDifference != 0) {
            final totalRows = await txn.rawQuery(
              "SELECT COALESCE(SUM(qty), 0) AS total FROM batches WHERE product_id = ? AND deleted_at IS NULL",
              [productId],
            );
            final systemQtyBefore =
                (totalRows.first['total'] as num?)?.toDouble() ?? 0;
            final adjustmentNow = DateTime.now().toUtc().toIso8601String();
            final adjustmentId = await txn.insert('stock_adjustments', {
              'product_id': productId,
              'system_qty': systemQtyBefore,
              'counted_qty': systemQtyBefore + quantityDifference,
              'difference': quantityDifference,
              'reason': 'Excel Import မှ Batch လက်ကျန် ပြင်ဆင်မှု ($sourceKey)',
              'created_at': adjustmentNow,
            });
            final movementId = await txn.insert('stock_movements', {
              'product_id': productId,
              'batch_id': batchId,
              'kind': quantityDifference > 0
                  ? 'stock_adjustment_in'
                  : 'stock_adjustment_out',
              'qty': quantityDifference.abs(),
              'created_at': adjustmentNow,
              'adjustment_id': adjustmentId,
            });
            await txn.update('batches', batchValues,
                where: 'id=?', whereArgs: [batchId]);
            await _queueSyncRow(txn, 'stock_movements', movementId);
            await _queueSyncRow(txn, 'stock_adjustments', adjustmentId);
          } else {
            await txn.update('batches', batchValues,
                where: 'id=?', whereArgs: [batchId]);
          }
          legacyUsed.add(batchId);
        } else {
          batchId = await txn.insert('batches', batchValues);
        }
        await _queueSyncRow(txn, 'batches', batchId);
        importedBatches++;
      }
    });
    return importedBatches;
  }

  Future<int> addProduct({
    required String name,
    String? barcode,
    double minStock = 0,
    bool generateBarcodeIfMissing = false,
  }) async {
    final cleanName = name.trim();
    if (cleanName.isEmpty) throw Exception('ဆေးအမည် ဖြည့်ပါ');
    if (!minStock.isFinite || minStock < 0) {
      throw Exception('အနည်းဆုံးလက်ကျန် မှန်ကန်စွာ ဖြည့်ပါ');
    }
    final db = await database;
    final key = cleanName.toLowerCase();
    final cleanBarcode = barcode?.trim();
    var savedBarcode = cleanBarcode == null || cleanBarcode.isEmpty ? null : cleanBarcode;
    if (savedBarcode == null && generateBarcodeIfMissing) {
      // A UUID-backed local code is unique and works offline; QR displays this exact value.
      savedBarcode = 'HEIN-${Uuid().v4().replaceAll('-', '').substring(0, 12).toUpperCase()}';
    }
    if (savedBarcode != null) {
      final duplicate = await db.query(
        'products',
        columns: ['id', 'name'],
        where: 'barcode = ?',
        whereArgs: [savedBarcode],
        limit: 1,
      );
      if (duplicate.isNotEmpty) {
        throw Exception('ဒီ Barcode ကို ${duplicate.first['name']} ဆေးမှာ အသုံးပြုပြီးသားပါ');
      }
    }
    return db.transaction((txn) async {
      final id = await txn.insert('products', {
        'name': name.trim(),
        'name_key': key,
        'barcode': savedBarcode,
        'min_stock': minStock,
      });
      await _queueSyncRow(txn, 'products', id);
      return id;
    });
  }

  Future<void> receiveStock({required int productId, required double qty, required double cost, required double price, String? expiry, String? supplier}) async {
    if (!qty.isFinite || !cost.isFinite || !price.isFinite ||
        qty <= 0 || cost < 0 || price < 0) {
      throw Exception('ဝယ်ယူသည့် အရေအတွက်နှင့် ဈေးနှုန်း မမှန်ပါ');
    }
    final db = await database;
    await db.transaction((txn) async {
      final cleanSupplier = supplier?.trim();
      if (cleanSupplier != null && cleanSupplier.isNotEmpty) {
        await txn.insert('suppliers', {'name': cleanSupplier}, conflictAlgorithm: ConflictAlgorithm.ignore);
      }
      final supplierRows = cleanSupplier == null || cleanSupplier.isEmpty
          ? <Map<String, Object?>>[]
          : await txn.query('suppliers', columns: ['id'], where: 'name=?', whereArgs: [cleanSupplier], limit: 1);
      final batchId = await txn.insert('batches', {'product_id': productId, 'buying_cost': cost, 'selling_price': price, 'qty': qty, 'expiry_date': expiry, 'supplier': cleanSupplier});
      final total = qty * cost;
      final purchaseId = await txn.insert('purchase_headers', {'supplier': supplier, 'created_at': DateTime.now().toIso8601String(), 'total': total});
      final itemId = await txn.insert('purchase_items', {'purchase_id': purchaseId, 'product_id': productId, 'batch_id': batchId, 'qty': qty, 'cost': cost});
      final movementId = await txn.insert('stock_movements', {'product_id': productId, 'batch_id': batchId, 'kind': 'purchase_in', 'qty': qty, 'created_at': DateTime.now().toIso8601String()});
      await _queueSyncRow(txn, 'batches', batchId);
      await _queueSyncRow(txn, 'purchase_headers', purchaseId);
      await _queueSyncRow(txn, 'purchase_items', itemId);
      await _queueSyncRow(txn, 'stock_movements', movementId);
      if (supplierRows.isNotEmpty) {
        await _queueSyncRow(txn, 'suppliers', supplierRows.first['id'] as int);
      }
    });
  }

  Future<Map<String, Object?>> adjustStock({
    required int productId, required double countedQty, required String reason,
  }) async {
    if (!countedQty.isFinite || countedQty < 0 || reason.trim().isEmpty) {
      throw Exception('အမှန်တကယ်လက်ကျန်နှင့် ချိန်ညှိရသည့်အကြောင်းရင်း ဖြည့်ပါ');
    }
    final db = await database;
    return db.transaction((txn) async {
      final product = await txn.query('products', where: 'id=?', whereArgs: [productId], limit: 1);
      if (product.isEmpty) throw Exception('ဆေးမတွေ့ပါ');
      final batches = await txn.query('batches', where: 'product_id=? AND deleted_at IS NULL', whereArgs: [productId], orderBy: 'CASE WHEN expiry_date IS NULL THEN 1 ELSE 0 END, expiry_date ASC, id ASC');
      final systemQty = batches.fold<double>(0, (sum, row) => sum + ((row['qty'] as num?)?.toDouble() ?? 0));
      final difference = countedQty - systemQty;
      final now = DateTime.now().toIso8601String();
      final changedBatchIds = <int>[];
      final movementIds = <int>[];
      if (difference > 0) {
        final latest = batches.isEmpty ? <String, Object?>{} : batches.last;
        final batchId = await txn.insert('batches', {
          'product_id': productId, 'buying_cost': latest['buying_cost'] ?? 0,
          'selling_price': latest['selling_price'] ?? 0, 'qty': difference,
          'expiry_date': null, 'supplier': null,
        });
        changedBatchIds.add(batchId);
        movementIds.add(await txn.insert('stock_movements', {
          'product_id': productId, 'batch_id': batchId, 'kind': 'stock_adjustment_in',
          'qty': difference, 'created_at': now,
        }));
      } else if (difference < 0) {
        var remove = -difference;
        for (final batch in batches.reversed) {
          if (remove <= 0) break;
          final current = (batch['qty'] as num?)?.toDouble() ?? 0;
          if (current <= 0) continue;
          final take = current < remove ? current : remove;
          await txn.update('batches', {'qty': current - take}, where: 'id=?', whereArgs: [batch['id']]);
          changedBatchIds.add((batch['id'] as num).toInt());
          movementIds.add(await txn.insert('stock_movements', {
            'product_id': productId, 'batch_id': batch['id'], 'kind': 'stock_adjustment_out',
            'qty': take, 'created_at': now,
          }));
          remove -= take;
        }
      }
      final id = await txn.insert('stock_adjustments', {
        'product_id': productId, 'system_qty': systemQty, 'counted_qty': countedQty,
        'difference': difference, 'reason': reason.trim(), 'created_at': now,
      });
      if (movementIds.isNotEmpty) {
        final placeholders = List.filled(movementIds.length, '?').join(',');
        await txn.rawUpdate(
          'UPDATE stock_movements SET adjustment_id=? WHERE id IN ($placeholders)',
          [id, ...movementIds],
        );
      }
      for (final batchId in changedBatchIds.toSet()) { await _queueSyncRow(txn, 'batches', batchId); }
      for (final movementId in movementIds) { await _queueSyncRow(txn, 'stock_movements', movementId); }
      await _queueSyncRow(txn, 'stock_adjustments', id);
      return {'id': id, 'system_qty': systemQty, 'counted_qty': countedQty, 'difference': difference};
    });
  }

  Future<List<Map<String, Object?>>> stockAdjustmentHistory({int? productId}) async {
    final db = await database;
    return db.rawQuery("""
      SELECT a.*, p.name AS product_name FROM stock_adjustments a
      JOIN products p ON p.id=a.product_id
      ${productId == null ? '' : 'WHERE a.product_id=?'}
      ORDER BY a.created_at DESC, a.id DESC LIMIT 500
    """, productId == null ? [] : [productId]);
  }

  Future<Map<String, Object?>> sell({required int productId, required double qty, required double price}) async {
    if (!qty.isFinite || !price.isFinite || qty <= 0 || price < 0) {
      throw Exception('ရောင်းချသည့် အရေအတွက်နှင့် ဈေးနှုန်း မမှန်ပါ');
    }
    final db = await database;
    return db.transaction((txn) async {
      final batches = await txn.query('batches', where: 'product_id=? AND deleted_at IS NULL AND qty>0', whereArgs: [productId], orderBy: "CASE WHEN expiry_date IS NULL THEN 1 ELSE 0 END, expiry_date ASC, id ASC");
      final available = batches.fold<double>(0, (sum, b) => sum + ((b['qty'] as num?)?.toDouble() ?? 0));
      if (available < qty) throw Exception('လက်ကျန်မလုံလောက်ပါ (Available: $available)');
      final now = DateTime.now().toIso8601String();
      final receipt = 'HEIN-${DateTime.now().millisecondsSinceEpoch}';
      final saleId = await txn.insert('sales', {'created_at': now, 'total': qty * price, 'receipt_number': receipt, 'profit': 0});
      var remaining = qty;
      final createdItemIds = <int>[];
      final changedBatchIds = <int>[];
      final movementIds = <int>[];
      var profit = 0.0;
      for (final b in batches) {
        if (remaining <= 0) break;
        final onHand = (b['qty'] as num).toDouble();
        final take = onHand < remaining ? onHand : remaining;
        final cost = (b['buying_cost'] as num?)?.toDouble() ?? 0;
        await txn.update('batches', {'qty': onHand - take}, where: 'id=?', whereArgs: [b['id']]);
        changedBatchIds.add((b['id'] as num).toInt());
        createdItemIds.add(await txn.insert('sale_items', {'sale_id': saleId, 'product_id': productId, 'batch_id': b['id'], 'qty': take, 'unit_price': price, 'unit_cost': cost}));
        movementIds.add(await txn.insert('stock_movements', {'product_id': productId, 'batch_id': b['id'], 'kind': 'sale_out', 'qty': take, 'created_at': now}));
        profit += (price - cost) * take;
        remaining -= take;
      }
      await txn.update('sales', {'profit': profit}, where: 'id=?', whereArgs: [saleId]);
      await _queueSyncRow(txn, 'sales', saleId);
      for (final id in createdItemIds) { await _queueSyncRow(txn, 'sale_items', id); }
      for (final id in changedBatchIds.toSet()) { await _queueSyncRow(txn, 'batches', id); }
      for (final id in movementIds) { await _queueSyncRow(txn, 'stock_movements', id); }
      return {'receipt': receipt, 'total': qty * price, 'profit': profit};
    });
  }


  /// Saves one multi-item receipt and deducts every item's stock atomically.
  Future<Map<String, Object?>> sellMany(List<Map<String, Object?>> items) async {
    if (items.isEmpty) throw Exception('ရောင်းမည့်ဆေး အနည်းဆုံးတစ်မျိုး ထည့်ပါ');
    final db = await database;
    return db.transaction((txn) async {
      final now = DateTime.now().toIso8601String();
      final receipt = 'HEIN-${DateTime.now().millisecondsSinceEpoch}';
      var total = 0.0;
      var totalProfit = 0.0;
      final prepared = <Map<String, Object?>>[];
      final seenProductIds = <int>{};
      for (final item in items) {
        final productId = (item['product_id'] as num).toInt();
        final qty = (item['qty'] as num).toDouble();
        final price = (item['price'] as num).toDouble();
        if (!qty.isFinite || !price.isFinite || qty <= 0 || price < 0) {
          throw Exception('အရေအတွက်/ဈေးနှုန်း မမှန်ပါ');
        }
        if (!seenProductIds.add(productId)) {
          throw Exception('ဆေးတစ်မျိုးကို အရောင်းစာရင်းတွင် တစ်ကြိမ်သာ ထည့်ပါ');
        }
        final product = await txn.query('products', columns: ['name'], where: 'id=?', whereArgs: [productId], limit: 1);
        if (product.isEmpty) throw Exception('ဆေးစာရင်းထဲတွင် မတွေ့ပါ');
        final batches = await txn.query('batches', where: 'product_id=? AND deleted_at IS NULL AND qty>0', whereArgs: [productId], orderBy: "CASE WHEN expiry_date IS NULL THEN 1 ELSE 0 END, expiry_date ASC, id ASC");
        final available = batches.fold<double>(0, (sum, b) => sum + ((b['qty'] as num?)?.toDouble() ?? 0));
        if (available < qty) throw Exception('${product.first['name']} လက်ကျန်မလုံလောက်ပါ (ကျန် $available)');
        prepared.add({'product_id': productId, 'qty': qty, 'price': price, 'name': product.first['name'], 'batches': batches});
        total += qty * price;
      }
      final saleId = await txn.insert('sales', {'created_at': now, 'total': total, 'receipt_number': receipt, 'profit': 0});
      final createdItemIds = <int>[];
      final changedBatchIds = <int>[];
      final movementIds = <int>[];
      for (final item in prepared) {
        var remaining = item['qty'] as double;
        final price = item['price'] as double;
        for (final batch in item['batches'] as List<Map<String, Object?>>) {
          if (remaining <= 0) break;
          final onHand = (batch['qty'] as num).toDouble();
          final take = onHand < remaining ? onHand : remaining;
          final cost = (batch['buying_cost'] as num?)?.toDouble() ?? 0;
          await txn.update('batches', {'qty': onHand - take}, where: 'id=?', whereArgs: [batch['id']]);
          changedBatchIds.add((batch['id'] as num).toInt());
          createdItemIds.add(await txn.insert('sale_items', {'sale_id': saleId, 'product_id': item['product_id'], 'batch_id': batch['id'], 'qty': take, 'unit_price': price, 'unit_cost': cost}));
          movementIds.add(await txn.insert('stock_movements', {'product_id': item['product_id'], 'batch_id': batch['id'], 'kind': 'sale_out', 'qty': take, 'created_at': now}));
          totalProfit += (price - cost) * take;
          remaining -= take;
        }
      }
      await txn.update('sales', {'profit': totalProfit}, where: 'id=?', whereArgs: [saleId]);
      await _queueSyncRow(txn, 'sales', saleId);
      for (final id in createdItemIds) { await _queueSyncRow(txn, 'sale_items', id); }
      for (final id in changedBatchIds.toSet()) { await _queueSyncRow(txn, 'batches', id); }
      for (final id in movementIds) { await _queueSyncRow(txn, 'stock_movements', id); }
      return {'receipt': receipt, 'total': total, 'profit': totalProfit, 'items': prepared.map((e) => {'name': e['name'], 'qty': e['qty'], 'price': e['price'], 'line_total': (e['qty'] as double) * (e['price'] as double)}).toList()};
    });
  }

  Future<List<Map<String, Object?>>> suppliers([String query = '']) async {
    final db = await database;
    // Search both supplier names and medicine names while retaining all
    // historical supplier names found in stock and purchase records.
    return db.rawQuery("""
      WITH supplier_names AS (
        SELECT TRIM(name) AS name FROM suppliers
          WHERE deleted_at IS NULL AND name IS NOT NULL AND TRIM(name) <> ''
        UNION
        SELECT TRIM(supplier) AS name FROM batches
          WHERE supplier IS NOT NULL AND TRIM(supplier) <> ''
        UNION
        SELECT TRIM(supplier) AS name FROM purchase_headers
          WHERE supplier IS NOT NULL AND TRIM(supplier) <> ''
      )
      SELECT
        COALESCE(s.id, 0) AS id,
        n.name AS name,
        COALESCE(s.phone, '') AS phone,
        COALESCE(s.address, '') AS address,
        COALESCE(s.note, '') AS note,
        COUNT(DISTINCT b.id) AS batch_count,
        COALESCE(SUM(b.qty), 0) AS stock_qty,
        COALESCE((
          SELECT SUM(ph.total) FROM purchase_headers ph
          WHERE LOWER(TRIM(COALESCE(ph.supplier, ''))) = LOWER(n.name)
        ), 0) AS purchase_total,
        COALESCE((
          SELECT GROUP_CONCAT(matched.product_name, ', ')
          FROM (
            SELECT DISTINCT p.name AS product_name
            FROM batches mb
            JOIN products p ON p.id = mb.product_id
            WHERE mb.deleted_at IS NULL
              AND LOWER(TRIM(COALESCE(mb.supplier, ''))) = LOWER(n.name)
              AND p.deleted_at IS NULL
              AND p.name LIKE ? COLLATE NOCASE
            ORDER BY p.name COLLATE NOCASE
          ) matched
        ), '') AS matched_medicines
      FROM supplier_names n
      LEFT JOIN suppliers s ON LOWER(TRIM(s.name)) = LOWER(n.name)
      LEFT JOIN batches b ON LOWER(TRIM(COALESCE(b.supplier, ''))) = LOWER(n.name) AND b.deleted_at IS NULL
      WHERE n.name LIKE ? COLLATE NOCASE
        OR EXISTS (
          SELECT 1 FROM batches mb
          JOIN products p ON p.id = mb.product_id
          WHERE mb.deleted_at IS NULL
            AND LOWER(TRIM(COALESCE(mb.supplier, ''))) = LOWER(n.name)
            AND p.deleted_at IS NULL
            AND p.name LIKE ? COLLATE NOCASE
        )
      GROUP BY n.name
      ORDER BY n.name COLLATE NOCASE
    """, ['%$query%', '%$query%', '%$query%']);
  }

  /// Medicines associated with a supplier in the imported Excel stock data.
  /// This is a stock/product list, not a historical purchase ledger.
  /// Medicines and stock totals for one supplier. Search is scoped to this supplier.
  Future<List<Map<String, Object?>>> supplierMedicines(
    String supplierName, {String search = ''}
  ) async {
    final db = await database;
    return db.rawQuery("""
      SELECT p.id AS product_id, p.name AS product_name,
        COALESCE(SUM(b.qty), 0) AS stock_qty,
        COUNT(DISTINCT b.id) AS batch_count
      FROM batches b
      INNER JOIN products p ON p.id = b.product_id
      WHERE b.deleted_at IS NULL AND p.deleted_at IS NULL
        AND LOWER(TRIM(COALESCE(b.supplier, ''))) = LOWER(TRIM(?))
        AND p.name LIKE ? COLLATE NOCASE
      GROUP BY p.id, p.name
      ORDER BY p.name COLLATE NOCASE
    """, [supplierName, '%$search%']);
  }

  /// Active batch rows for editing within a selected supplier/product pair.
  Future<List<Map<String, Object?>>> supplierMedicineBatches(
    String supplierName, int productId,
  ) async {
    final db = await database;
    return db.rawQuery("""
      SELECT b.id AS batch_id, b.product_id, p.name AS product_name,
        b.qty, b.buying_cost, b.selling_price, b.expiry_date,
        b.created_at, b.source_key
      FROM batches b
      JOIN products p ON p.id = b.product_id
      WHERE b.product_id = ? AND b.deleted_at IS NULL
        AND LOWER(TRIM(COALESCE(b.supplier, ''))) = LOWER(TRIM(?))
      ORDER BY CASE WHEN b.expiry_date IS NULL OR b.expiry_date = '' THEN 1 ELSE 0 END,
        b.expiry_date ASC, b.created_at DESC, b.id DESC
    """, [productId, supplierName]);
  }

  /// Edit only the selected supplier batch. Quantity changes create the same
  /// linked stock-adjustment movement records used by the existing Cloud RPC,
  /// so the audit trail and cross-device sync remain atomic.
  Future<void> updateSupplierBatch({
    required String supplierName,
    required int productId,
    required int batchId,
    required double qty,
    required double buyingCost,
    required double sellingPrice,
    String? expiryDate,
  }) async {
    if (!qty.isFinite || qty < 0 ||
        !buyingCost.isFinite || buyingCost < 0 ||
        !sellingPrice.isFinite || sellingPrice < 0) {
      throw Exception('အရေအတွက်နှင့် ဈေးနှုန်းများ မှန်ကန်စွာ ဖြည့်ပါ');
    }
    final cleanExpiry = expiryDate?.trim();
    if (cleanExpiry != null && cleanExpiry.isNotEmpty) {
      final parsed = DateTime.tryParse(cleanExpiry);
      if (parsed == null ||
          parsed.year < 2000 || parsed.year > 2100 ||
          cleanExpiry != '${parsed.year.toString().padLeft(4, '0')}-${parsed.month.toString().padLeft(2, '0')}-${parsed.day.toString().padLeft(2, '0')}') {
        throw Exception('သက်တမ်းကုန်ရက် ပုံစံမမှန်ပါ');
      }
    }
    final db = await database;
    await db.transaction((txn) async {
      final batchRows = await txn.query(
        'batches',
        where: "id = ? AND product_id = ? AND deleted_at IS NULL AND LOWER(TRIM(COALESCE(supplier, ''))) = LOWER(TRIM(?))",
        whereArgs: [batchId, productId, supplierName],
        limit: 1,
      );
      if (batchRows.isEmpty) throw Exception('ဒီ Supplier ရဲ့ Stock Batch ကို မတွေ့ပါ');
      final batch = batchRows.first;
      final oldQty = (batch['qty'] as num?)?.toDouble() ?? 0;
      final difference = qty - oldQty;
      final now = DateTime.now().toUtc().toIso8601String();

      await txn.update('batches', {
        'qty': qty,
        'buying_cost': buyingCost,
        'selling_price': sellingPrice,
        'expiry_date': cleanExpiry == null || cleanExpiry.isEmpty ? null : cleanExpiry,
      }, where: 'id = ?', whereArgs: [batchId]);
      await _queueSyncRow(txn, 'batches', batchId);

      if (difference != 0) {
        final totalRows = await txn.rawQuery(
          "SELECT COALESCE(SUM(qty), 0) AS total FROM batches WHERE product_id = ? AND deleted_at IS NULL",
          [productId],
        );
        final totalAfter = (totalRows.first['total'] as num?)?.toDouble() ?? 0;
        final totalBefore = totalAfter - difference;
        final adjustmentId = await txn.insert('stock_adjustments', {
          'product_id': productId,
          'system_qty': totalBefore,
          'counted_qty': totalAfter,
          'difference': difference,
          'reason': 'Supplier batch ပြင်ဆင်မှု: $supplierName / Batch #$batchId',
          'created_at': now,
        });
        final movementId = await txn.insert('stock_movements', {
          'product_id': productId,
          'batch_id': batchId,
          'kind': difference > 0 ? 'stock_adjustment_in' : 'stock_adjustment_out',
          'qty': difference.abs(),
          'created_at': now,
          'adjustment_id': adjustmentId,
        });
        await _queueSyncRow(txn, 'stock_movements', movementId);
        await _queueSyncRow(txn, 'stock_adjustments', adjustmentId);
      }
    });
  }

  Future<int> addSupplier({required String name, String? phone, String? address, String? note}) async {
    final db = await database;
    final clean = name.trim();
    if (clean.isEmpty) throw Exception('Supplier အမည် ဖြည့်ပါ');
    return db.transaction((txn) async {
      final id = await txn.insert('suppliers', {
        'name': clean, 'phone': phone?.trim(), 'address': address?.trim(), 'note': note?.trim(),
      });
      await _queueSyncRow(txn, 'suppliers', id);
      return id;
    });
  }

  Future<void> updateSupplier({required int id, required String name, String? phone, String? address, String? note}) async {
    final db = await database;
    final clean = name.trim();
    if (clean.isEmpty) throw Exception('Supplier အမည် ဖြည့်ပါ');
    await db.transaction((txn) async {
      final old = await txn.query('suppliers', columns: ['name'], where: 'id=?', whereArgs: [id], limit: 1);
      if (old.isEmpty) throw Exception('Supplier မတွေ့ပါ');
      final oldName = old.first['name'] as String;
      await txn.update('suppliers', {
        'name': clean, 'phone': phone?.trim(), 'address': address?.trim(), 'note': note?.trim(),
      }, where: 'id=?', whereArgs: [id]);
      await txn.update('batches', {'supplier': clean}, where: 'TRIM(supplier)=?', whereArgs: [oldName]);
      await txn.update('purchase_headers', {'supplier': clean}, where: 'TRIM(supplier)=?', whereArgs: [oldName]);
      await _queueSyncRow(txn, 'suppliers', id);
      final changedBatches = await txn.query('batches', columns: ['id'], where: 'TRIM(supplier)=?', whereArgs: [clean]);
      for (final row in changedBatches) { await _queueSyncRow(txn, 'batches', (row['id'] as num).toInt()); }
      final changedPurchases = await txn.query('purchase_headers', columns: ['id'], where: 'TRIM(supplier)=?', whereArgs: [clean]);
      for (final row in changedPurchases) { await _queueSyncRow(txn, 'purchase_headers', (row['id'] as num).toInt()); }
    });
  }

  Future<void> deleteSupplier(int id) async {
    final db = await database;
    final rows = await db.query('suppliers', columns: ['name'], where: 'id=?', whereArgs: [id], limit: 1);
    if (rows.isEmpty) return;
    final name = rows.first['name'] as String;
    final used = await db.rawQuery(
      "SELECT (SELECT COUNT(*) FROM batches WHERE TRIM(COALESCE(supplier,''))=?) + (SELECT COUNT(*) FROM purchase_headers WHERE TRIM(COALESCE(supplier,''))=?) AS total",
      [name, name],
    );
    if (((used.first['total'] as num?)?.toInt() ?? 0) > 0) {
      throw Exception('ဝယ်ယူမှု/Stock မှတ်တမ်းရှိသော Supplier ကို ဖျက်မရပါ။ အမည်နှင့်အချက်အလက်ကိုသာ ပြင်နိုင်ပါသည်။');
    }
    await db.transaction((txn) async {
      final rows = await txn.query('suppliers', where: 'id=?', whereArgs: [id], limit: 1);
      if (rows.isEmpty) return;
      final row = Map<String, Object?>.from(rows.first);
      final uuid = (row['cloud_uuid'] ?? '').toString();
      if (uuid.isEmpty) throw StateError('Supplier Sync ID မရှိပါ');
      final now = DateTime.now().toUtc().toIso8601String();
      await txn.update('suppliers', {'deleted_at': now, 'sync_status': 'pending', 'sync_updated_at': now}, where: 'id=?', whereArgs: [id]);
      final payload = await txn.query('suppliers', where: 'id=?', whereArgs: [id], limit: 1);
      await txn.insert('sync_outbox', {
        'operation_uuid': const Uuid().v4(), 'entity_type': 'suppliers',
        'entity_uuid': uuid, 'operation': 'delete', 'payload': jsonEncode(payload.first),
        'created_at': now, 'status': 'pending',
      });
    });
  }

  Future<void> addExpense({required String category, required double amount, String? description}) async {
    if (category.trim().isEmpty || !amount.isFinite || amount <= 0) {
      throw Exception('အသုံးစရိတ်အမျိုးအစားနှင့် ငွေပမာဏ မှန်ကန်စွာ ဖြည့်ပါ');
    }
    final db = await database;
    await db.transaction((txn) async {
      final id = await txn.insert('expenses', {'category': category, 'amount': amount, 'description': description, 'created_at': DateTime.now().toIso8601String()});
      await _queueSyncRow(txn, 'expenses', id);
    });
  }

  Future<List<Map<String, Object?>>> expenseHistory() async {
    final db = await database;
    final now = DateTime.now();
    final monthStart = '${now.year.toString().padLeft(4, '0')}-${now.month.toString().padLeft(2, '0')}-01';
    final nextMonth = DateTime(now.year, now.month + 1, 1);
    final nextMonthStart = '${nextMonth.year.toString().padLeft(4, '0')}-${nextMonth.month.toString().padLeft(2, '0')}-01';
    return db.rawQuery("""
      SELECT id, category, amount, description,
        CASE
          WHEN created_at LIKE '%Z'
            OR created_at LIKE '%+__:__'
            OR created_at LIKE '%-__:__'
          THEN datetime(created_at, 'localtime')
          ELSE created_at
        END AS local_created_at
      FROM expenses
      WHERE date(CASE
        WHEN created_at LIKE '%Z'
          OR created_at LIKE '%+__:__'
          OR created_at LIKE '%-__:__'
        THEN datetime(created_at, 'localtime')
        ELSE created_at
      END) >= date(?)
      AND date(CASE
        WHEN created_at LIKE '%Z'
          OR created_at LIKE '%+__:__'
          OR created_at LIKE '%-__:__'
        THEN datetime(created_at, 'localtime')
        ELSE created_at
      END) < date(?)
      ORDER BY local_created_at DESC, id DESC
    """, [monthStart, nextMonthStart]);
  }

  // Normalize legacy UTC/offset timestamps to this device's local wall time
  // for date-based reports. Naive timestamps are already local wall times.
  static const String _reportLocalTimestamp = """
    CASE
      WHEN s.created_at LIKE '%Z'
        OR s.created_at LIKE '%+__:__'
        OR s.created_at LIKE '%-__:__'
      THEN datetime(s.created_at, 'localtime')
      ELSE s.created_at
    END
  """;

  Future<List<Map<String, Object?>>> monthlySalesDetails() async {
    final db = await database;
    final now = DateTime.now();
    final monthStart = '${now.year.toString().padLeft(4, '0')}-${now.month.toString().padLeft(2, '0')}-01';
    final next = DateTime(now.year, now.month + 1, 1);
    final nextMonthStart = '${next.year.toString().padLeft(4, '0')}-${next.month.toString().padLeft(2, '0')}-01';
    return db.rawQuery("""
      SELECT s.id AS sale_id, s.receipt_number, s.total AS sale_total,
        s.profit AS sale_profit,
        $_reportLocalTimestamp AS local_created_at,
        p.name AS product_name, si.qty, si.unit_price, si.unit_cost,
        (si.qty * si.unit_price) AS line_total
      FROM sales s
      INNER JOIN sale_items si ON si.sale_id = s.id
      INNER JOIN products p ON p.id = si.product_id
      WHERE date(
        CASE
          WHEN s.created_at LIKE '%Z'
            OR s.created_at LIKE '%+__:__'
            OR s.created_at LIKE '%-__:__'
          THEN datetime(s.created_at, 'localtime')
          ELSE s.created_at
        END
      ) >= date(?) AND date(
        CASE
          WHEN s.created_at LIKE '%Z'
            OR s.created_at LIKE '%+__:__'
            OR s.created_at LIKE '%-__:__'
          THEN datetime(s.created_at, 'localtime')
          ELSE s.created_at
        END
      ) < date(?)
      ORDER BY local_created_at DESC, s.id DESC, si.id ASC
    """, [monthStart, nextMonthStart]);
  }

  Future<Map<String, double>> report() async {
    final db = await database;
    final now = DateTime.now();
    String date(int year, int month, int day) =>
        '${year.toString().padLeft(4, '0')}-${month.toString().padLeft(2, '0')}-${day.toString().padLeft(2, '0')}';
    final dayStart = date(now.year, now.month, now.day);
    final dayEndDate = now.add(const Duration(days: 1));
    final dayEnd = date(dayEndDate.year, dayEndDate.month, dayEndDate.day);
    final monthStart = date(now.year, now.month, 1);
    final nextMonth = DateTime(now.year, now.month + 1, 1);
    final nextMonthStart = date(nextMonth.year, nextMonth.month, 1);
    Future<Map<String, Object?>> totals(String start, String end) async {
      final rows = await db.rawQuery(
        '''SELECT
          COALESCE((SELECT SUM(s.total) FROM sales s
            WHERE date(CASE
              WHEN s.created_at LIKE '%Z' OR s.created_at LIKE '%+__:__'
                OR s.created_at LIKE '%-__:__'
              THEN datetime(s.created_at, 'localtime') ELSE s.created_at END) >= date(?)
              AND date(CASE
              WHEN s.created_at LIKE '%Z' OR s.created_at LIKE '%+__:__'
                OR s.created_at LIKE '%-__:__'
              THEN datetime(s.created_at, 'localtime') ELSE s.created_at END) < date(?)),0) AS sales,
          COALESCE((SELECT SUM((si.unit_price-si.unit_cost)*si.qty)
            FROM sale_items si INNER JOIN sales s ON s.id=si.sale_id
            WHERE date(CASE
              WHEN s.created_at LIKE '%Z' OR s.created_at LIKE '%+__:__'
                OR s.created_at LIKE '%-__:__'
              THEN datetime(s.created_at, 'localtime') ELSE s.created_at END) >= date(?)
              AND date(CASE
              WHEN s.created_at LIKE '%Z' OR s.created_at LIKE '%+__:__'
                OR s.created_at LIKE '%-__:__'
              THEN datetime(s.created_at, 'localtime') ELSE s.created_at END) < date(?)),0) AS profit''',
        [start, end, start, end]);
      return rows.first;
    }
    final day = await totals(dayStart, dayEnd);
    final month = await totals(monthStart, nextMonthStart);
    final expenses = await db.rawQuery('''SELECT COALESCE(SUM(amount),0) AS total FROM expenses WHERE date(CASE WHEN created_at LIKE '%Z' OR created_at LIKE '%+__:__' OR created_at LIKE '%-__:__' THEN datetime(created_at, 'localtime') ELSE created_at END)>=date(?) AND date(CASE WHEN created_at LIKE '%Z' OR created_at LIKE '%+__:__' OR created_at LIKE '%-__:__' THEN datetime(created_at, 'localtime') ELSE created_at END)<date(?)''', [dayStart, dayEnd]);
    final monthExpenses = await db.rawQuery('''SELECT COALESCE(SUM(amount),0) AS total FROM expenses WHERE date(CASE WHEN created_at LIKE '%Z' OR created_at LIKE '%+__:__' OR created_at LIKE '%-__:__' THEN datetime(created_at, 'localtime') ELSE created_at END)>=date(?) AND date(CASE WHEN created_at LIKE '%Z' OR created_at LIKE '%+__:__' OR created_at LIKE '%-__:__' THEN datetime(created_at, 'localtime') ELSE created_at END)<date(?)''', [monthStart, nextMonthStart]);
    final monthPurchases = await db.rawQuery('''SELECT COALESCE(SUM(total),0) AS total FROM purchase_headers WHERE date(CASE WHEN created_at LIKE '%Z' OR created_at LIKE '%+__:__' OR created_at LIKE '%-__:__' THEN datetime(created_at, 'localtime') ELSE created_at END)>=date(?) AND date(CASE WHEN created_at LIKE '%Z' OR created_at LIKE '%+__:__' OR created_at LIKE '%-__:__' THEN datetime(created_at, 'localtime') ELSE created_at END)<date(?)''', [monthStart, nextMonthStart]);
    final stock = await db.rawQuery('SELECT COALESCE(SUM(b.qty),0) AS qty, COALESCE(SUM(b.qty * COALESCE(b.buying_cost,0)),0) AS value FROM batches b WHERE b.deleted_at IS NULL');
    return {
      'sales': (day['sales'] as num).toDouble(), 'profit': (day['profit'] as num).toDouble(),
      'expenses': (expenses.first['total'] as num).toDouble(),
      'monthSales': (month['sales'] as num).toDouble(), 'monthProfit': (month['profit'] as num).toDouble(),
      'monthExpenses': (monthExpenses.first['total'] as num).toDouble(),
      'monthPurchases': (monthPurchases.first['total'] as num).toDouble(),
      'stockQty': (stock.first['qty'] as num).toDouble(),
      'stockValue': (stock.first['value'] as num).toDouble(),
    };
  }
  /// Permanently clears this device's pharmacy business data while preserving
  /// local login accounts and all device/cloud identity settings.
  Future<void> resetBusinessData() async {
    final db = await database;
    await db.transaction((txn) async {
      // Child rows first; keep users, sync_state, pharmacy/device identity intact.
      const tables = [
        'sale_items',
        'sales',
        'purchase_items',
        'purchase_headers',
        'stock_movements',
        'stock_adjustments',
        'product_barcodes',
        'batches',
        'products',
        'expenses',
        'suppliers',
      ];
      for (final table in tables) {
        await txn.delete(table);
      }
      // Drop stale queued mutations so deleted local records cannot be replayed.
      await txn.delete('sync_outbox');
      await txn.delete('sync_conflicts');
      for (final table in tables) {
        await txn.rawDelete(
          "DELETE FROM sqlite_sequence WHERE name = ?",
          [table],
        );
      }
      // Keep sync_state values (including device identity and pharmacy scope).
    });
  }

}
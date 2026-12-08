// 奇学独立数据库（G0.3-C）
//
// 权威隔离：
//   - 独立文件 qixue.db，不复用医不帮的 user_data.sqlite
//   - 只有本文件能写奇学权威状态
//   - 医不帮的复习引擎、云同步、备份恢复均不触碰此库
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

class QixueStore {
  QixueStore._(this.db);

  /// 测试用：注入已有 Database（内存库）
  factory QixueStore.forTesting(Database db) => QixueStore._(db);

  final Database db;
  static QixueStore? _instance;

  static const String dbFileName = 'qixue.db';
  static const int schemaVersion = 1;

  static Future<QixueStore> open() async {
    if (_instance != null) return _instance!;
    final dir = await getDatabasesPath();
    final path = p.join(dir, dbFileName);
    final db = await openDatabase(
      path,
      version: schemaVersion,
      onCreate: (db, _) async {
        await db.execute('''
          CREATE TABLE qx_attempt (
            event_id      TEXT PRIMARY KEY,
            learner_id    TEXT NOT NULL,
            task_id       TEXT NOT NULL,
            item_id       TEXT NOT NULL,
            item_version  TEXT NOT NULL,
            response      TEXT NOT NULL,
            confidence    TEXT NOT NULL,
            occurred_at_ms INTEGER NOT NULL,
            sandbox       INTEGER NOT NULL,
            payload_hash  TEXT NOT NULL,
            committed_at_ms INTEGER NOT NULL
          )''');
        await db.execute(
            'CREATE INDEX idx_qx_attempt_item ON qx_attempt(item_id, occurred_at_ms)');
        await db.execute('''
          CREATE TABLE qx_projection (
            item_id     TEXT PRIMARY KEY,
            due_at_ms   INTEGER,
            reason      TEXT,
            trigger_id  TEXT,
            mistakes    INTEGER NOT NULL DEFAULT 0,
            updated_at_ms INTEGER NOT NULL
          )''');
        await db.execute('''
          CREATE TABLE qx_meta (
            k TEXT PRIMARY KEY,
            v TEXT NOT NULL
          )''');
      },
    );
    _instance = QixueStore._(db);
    return _instance!;
  }

  /// 按 event_id 查已提交记录
  Future<Map<String, Object?>?> findAttempt(String eventId) async {
    final rows = await db.query('qx_attempt',
        where: 'event_id = ?', whereArgs: [eventId], limit: 1);
    return rows.isEmpty ? null : rows.first;
  }

  /// 取全部事件（按 occurred_at_ms 升序，用于重投影）
  Future<List<Map<String, Object?>>> allAttempts() =>
      db.query('qx_attempt', orderBy: 'occurred_at_ms ASC, event_id ASC');

  Future<List<Map<String, Object?>>> attemptsByItem(String itemId) => db.query(
        'qx_attempt',
        where: 'item_id = ?',
        whereArgs: [itemId],
        orderBy: 'occurred_at_ms ASC',
      );

  /// 事务内写一条作答。调用方必须在外层控制事务边界。
  Future<void> insertAttempt(Transaction txn, Map<String, Object?> row) =>
      txn.insert('qx_attempt', row, conflictAlgorithm: ConflictAlgorithm.abort);

  Future<void> upsertProjection(Transaction txn, Map<String, Object?> row) =>
      txn.insert('qx_projection', row, conflictAlgorithm: ConflictAlgorithm.replace);

  Future<void> setMeta(Transaction txn, String k, String v) => txn.insert(
        'qx_meta',
        {'k': k, 'v': v},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );

  /// 读某题的投影缓存
  Future<Map<String, Object?>?> findProjection(String itemId) async {
    final rows = await db.query('qx_projection',
        where: 'item_id = ?', whereArgs: [itemId], limit: 1);
    return rows.isEmpty ? null : rows.first;
  }

  Future<int> countAttempts() async {
    final r = await db.rawQuery('SELECT COUNT(*) AS c FROM qx_attempt');
    return (r.first['c'] as int?) ?? 0;
  }

  Future<void> close() async => db.close();
}

// 奇学独立数据库（G0.3-C）
//
// 权威隔离：
//   - 独立文件 qixue.db，不复用医不帮的 user_data.sqlite
//   - 只有本文件能写奇学权威状态
//   - 医不帮的复习引擎、云同步、备份恢复均不触碰此库
//
// 隔离范围（唯一权威分区键）：
//   learner_id + item_id + item_version + sandbox
//   qx_attempt 与 qx_projection 均按此四元组分区，索引与读写条件必须一致。
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

/// 隔离分区键
class QixueScope {
  const QixueScope({
    required this.learnerId,
    required this.itemId,
    required this.itemVersion,
    required this.sandbox,
  });

  final String learnerId;
  final String itemId;
  final String itemVersion;
  final bool sandbox;

  int get sandboxFlag => sandbox ? 1 : 0;

  /// 四元组 WHERE 子句（qx_attempt / qx_projection 通用）
  static const String whereClause =
      'learner_id = ? AND item_id = ? AND item_version = ? AND sandbox = ?';

  List<Object?> get args => [learnerId, itemId, itemVersion, sandboxFlag];
}

class QixueStore {
  QixueStore._(this.db);

  /// 测试用：注入已有 Database。
  /// 测试必须通过 [createSchema] 建表，与生产 schema 完全一致，避免漂移。
  factory QixueStore.forTesting(Database db) => QixueStore._(db);

  final Database db;
  static QixueStore? _instance;

  static const String dbFileName = 'qixue.db';

  /// v2：qx_projection 改为四元组主键，与事件隔离范围一致
  static const int schemaVersion = 2;

  /// 建表语句（生产与测试共用同一份，禁止测试侧另写一套）
  static Future<void> createSchema(Database db, int version) async {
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
    // 与隔离范围一致的索引
    await db.execute('CREATE INDEX idx_qx_attempt_scope '
        'ON qx_attempt(learner_id, item_id, item_version, sandbox, occurred_at_ms)');

    await db.execute('''
      CREATE TABLE qx_projection (
        learner_id  TEXT NOT NULL,
        item_id     TEXT NOT NULL,
        item_version TEXT NOT NULL,
        sandbox     INTEGER NOT NULL,
        due_at_ms   INTEGER,
        reason      TEXT,
        trigger_id  TEXT,
        mistakes    INTEGER NOT NULL DEFAULT 0,
        updated_at_ms INTEGER NOT NULL,
        PRIMARY KEY (learner_id, item_id, item_version, sandbox)
      )''');

    await db.execute(
        'CREATE TABLE qx_meta (k TEXT PRIMARY KEY, v TEXT NOT NULL)');
  }

  /// v1 → v2 迁移：只重建投影表（可从事件重算），不动 qx_attempt
  static Future<void> migrateV1ToV2(Database db, int oldVersion, int newVersion) async {
    if (oldVersion < 2) {
      // 旧投影表主键是 item_id，无法区分 learner/version/sandbox，直接丢弃重算
      await db.execute('DROP TABLE IF EXISTS qx_projection');
      await db.execute('''
        CREATE TABLE qx_projection (
          learner_id  TEXT NOT NULL,
          item_id     TEXT NOT NULL,
          item_version TEXT NOT NULL,
          sandbox     INTEGER NOT NULL,
          due_at_ms   INTEGER,
          reason      TEXT,
          trigger_id  TEXT,
          mistakes    INTEGER NOT NULL DEFAULT 0,
          updated_at_ms INTEGER NOT NULL,
          PRIMARY KEY (learner_id, item_id, item_version, sandbox)
        )''');
      // 注意：qx_attempt 原样保留，不删除任何真实作答
    }
  }

  static Future<QixueStore> open() async {
    if (_instance != null) return _instance!;
    final dir = await getDatabasesPath();
    final path = p.join(dir, dbFileName);
    final db = await openDatabase(
      path,
      version: schemaVersion,
      onCreate: createSchema,
      onUpgrade: migrateV1ToV2,
    );
    _instance = QixueStore._(db);
    return _instance!;
  }

  /// 归档"替换"恢复前关闭单例连接；之后再次 [open] 会重新读取磁盘上的新库。
  static Future<void> closeAndReset() async {
    final existing = _instance;
    _instance = null;
    if (existing != null && existing.db.isOpen) {
      await existing.db.close();
    }
  }

  /// 按 event_id 查已提交记录（event_id 全局唯一，无需 scope）
  Future<Map<String, Object?>?> findAttempt(String eventId) async {
    final rows = await db.query('qx_attempt',
        where: 'event_id = ?', whereArgs: [eventId], limit: 1);
    return rows.isEmpty ? null : rows.first;
  }

  /// 取全部事件（按 occurred_at_ms 升序，仅用于测试/重放）
  Future<List<Map<String, Object?>>> allAttempts() =>
      db.query('qx_attempt', orderBy: 'occurred_at_ms ASC, event_id ASC');

  /// 按隔离范围取事件（生产投影用）
  Future<List<Map<String, Object?>>> attemptsInScope(QixueScope s) => db.query(
        'qx_attempt',
        where: QixueScope.whereClause,
        whereArgs: s.args,
        orderBy: 'occurred_at_ms ASC, event_id ASC',
      );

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

  /// 按隔离范围读投影
  Future<Map<String, Object?>?> findProjection(QixueScope s) async {
    final rows = await db.query('qx_projection',
        where: QixueScope.whereClause, whereArgs: s.args, limit: 1);
    return rows.isEmpty ? null : rows.first;
  }

  Future<int> countAttempts() async {
    final r = await db.rawQuery('SELECT COUNT(*) AS c FROM qx_attempt');
    return (r.first['c'] as int?) ?? 0;
  }

  Future<void> close() async => db.close();
}

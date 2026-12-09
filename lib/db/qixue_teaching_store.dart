// 奇学个性化教学 · 教学记录存储
//
// 落点：复用现有用户数据库（user_data.sqlite），新增两张独立表，
//       与 Core 权威表（qixue.db 的 qx_attempt / qx_projection）逻辑隔离。
//
// 边界：
//   1 不写任何 Core 权威数据，不改判分与调度
//   2 不进云同步：不注册 CloudOutbox 触发器、不在 bind() 回填、不加 kind
//   3 纳入备份 / 恢复 / 删除：导出与云冷备是整库文件级自动包含；
//      导入合并在 RecordSyncService.importMerge 单独一段；
//      清空在 DataTransfer.clearAllRecords 单独删除
//   4 即时回忆只写 TeachingRecall，不产生权威事件、不重置复测时间
import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import '../services/qixue_teaching_models.dart';
import 'database_helper.dart';

class QixueTeachingStore {
  QixueTeachingStore({Future<Database> Function()? database})
      : database = database ?? (() => UserDBHelper().database);

  final Future<Database> Function() database;

  static const String eventsTable = 'TeachingEvents';
  static const String recallTable = 'TeachingRecall';

  static Future<void> install(DatabaseExecutor db) async {
    await db.execute('''CREATE TABLE IF NOT EXISTS $eventsTable(
      id TEXT PRIMARY KEY,
      learner_id TEXT NOT NULL,
      item_id TEXT NOT NULL,
      item_version TEXT NOT NULL,
      sandbox INTEGER NOT NULL,
      trigger_event_id TEXT,
      band TEXT NOT NULL,
      personalized INTEGER NOT NULL DEFAULT 1,
      high_confidence_error INTEGER NOT NULL DEFAULT 0,
      keep_unknown INTEGER NOT NULL DEFAULT 0,
      correct INTEGER,
      confidence TEXT,
      recent_wrong_streak INTEGER NOT NULL DEFAULT 0,
      mistakes INTEGER NOT NULL DEFAULT 0,
      is_review INTEGER NOT NULL DEFAULT 0,
      has_explain INTEGER NOT NULL DEFAULT 1,
      depth TEXT,
      action TEXT,
      reason TEXT,
      evidence_ids TEXT NOT NULL DEFAULT '[]',
      evidence_count INTEGER NOT NULL DEFAULT 0,
      prompt_chars INTEGER NOT NULL DEFAULT 0,
      output_text TEXT,
      citations TEXT NOT NULL DEFAULT '[]',
      model_config_id TEXT,
      model_id TEXT,
      prompt_tokens INTEGER,
      completion_tokens INTEGER,
      status TEXT NOT NULL,
      error TEXT,
      validation_status TEXT NOT NULL DEFAULT 'pending',
      validated_event_id TEXT,
      created_at INTEGER NOT NULL
    )''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_teaching_scope '
      'ON $eventsTable(learner_id, item_id, item_version, sandbox, created_at)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_teaching_created '
      'ON $eventsTable(created_at)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_teaching_validation '
      'ON $eventsTable(validation_status)',
    );

    await db.execute('''CREATE TABLE IF NOT EXISTS $recallTable(
      id TEXT PRIMARY KEY,
      teaching_id TEXT NOT NULL,
      learner_id TEXT NOT NULL,
      item_id TEXT NOT NULL,
      item_version TEXT NOT NULL,
      sandbox INTEGER NOT NULL,
      raw_text TEXT NOT NULL,
      scoring_points TEXT NOT NULL DEFAULT '[]',
      self_rating TEXT,
      created_at INTEGER NOT NULL,
      FOREIGN KEY(teaching_id) REFERENCES $eventsTable(id) ON DELETE CASCADE
    )''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_teaching_recall_teaching '
      'ON $recallTable(teaching_id)',
    );
  }

  static const String _scopeWhere =
      'learner_id = ? AND item_id = ? AND item_version = ? AND sandbox = ?';

  Future<void> insertEvent(TeachingEventRecord record) async {
    final db = await database();
    await db.insert(
      eventsTable,
      record.toRow(),
      conflictAlgorithm: ConflictAlgorithm.abort,
    );
  }

  Future<void> updateEvent(String id, Map<String, Object?> values) async {
    final db = await database();
    await db.update(eventsTable, values, where: 'id = ?', whereArgs: [id]);
  }

  Future<Map<String, Object?>?> eventById(String id) async {
    final db = await database();
    final rows = await db.query(
      eventsTable,
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first;
  }

  /// 同一隔离范围（learner + item + version + sandbox）的教学记录
  Future<List<Map<String, Object?>>> eventsOfScope({
    required String learnerId,
    required String itemId,
    required String itemVersion,
    required bool sandbox,
    int limit = 50,
  }) async {
    final db = await database();
    return db.query(
      eventsTable,
      where: _scopeWhere,
      whereArgs: [learnerId, itemId, itemVersion, sandbox ? 1 : 0],
      orderBy: 'created_at DESC',
      limit: limit,
    );
  }

  /// 指定时间之后的教学记录条数（本地预算计数，不依赖服务商额度）
  Future<int> countSince(int sinceMs) async {
    final db = await database();
    final rows = await db.rawQuery(
      'SELECT COUNT(*) AS c FROM $eventsTable WHERE created_at >= ? '
      "AND status IN ('generated', 'invalid')",
      [sinceMs],
    );
    return (rows.first['c'] as int?) ?? 0;
  }

  /// 等待验证的教学记录（教学后尚未出现有效验证事件）
  Future<List<Map<String, Object?>>> pendingValidations({int limit = 200}) async {
    final db = await database();
    return db.query(
      eventsTable,
      where: "validation_status = 'pending' AND status = 'generated'",
      orderBy: 'created_at ASC',
      limit: limit,
    );
  }

  Future<void> markValidation({
    required String id,
    required String status,
    String? validatedEventId,
  }) async {
    final db = await database();
    await db.update(
      eventsTable,
      {
        'validation_status': status,
        'validated_event_id': validatedEventId,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// 教学后有效验证失败次数（教学无效上限的判据，不是讲解次数）
  Future<int> failedValidationCount({
    required String learnerId,
    required String itemId,
    required String itemVersion,
    required bool sandbox,
  }) async {
    final db = await database();
    final rows = await db.rawQuery(
      'SELECT COUNT(*) AS c FROM $eventsTable '
      'WHERE $_scopeWhere AND validation_status = ?',
      [learnerId, itemId, itemVersion, sandbox ? 1 : 0, 'failed'],
    );
    return (rows.first['c'] as int?) ?? 0;
  }

  Future<void> insertRecall(TeachingRecallRecord record) async {
    final db = await database();
    await db.insert(
      recallTable,
      record.toRow(),
      conflictAlgorithm: ConflictAlgorithm.abort,
    );
  }

  Future<List<Map<String, Object?>>> recallsOf(String teachingId) async {
    final db = await database();
    return db.query(
      recallTable,
      where: 'teaching_id = ?',
      whereArgs: [teachingId],
      orderBy: 'created_at ASC',
    );
  }

  Future<void> deleteEvent(String id) async {
    final db = await database();
    await db.transaction((tx) async {
      await tx.delete(recallTable, where: 'teaching_id = ?', whereArgs: [id]);
      await tx.delete(eventsTable, where: 'id = ?', whereArgs: [id]);
    });
  }

  /// 清空全部教学记录（纳入数据清理；不触碰 Core 权威数据）
  Future<void> deleteAll() async {
    final db = await database();
    await db.transaction((tx) async {
      await tx.delete(recallTable);
      await tx.delete(eventsTable);
    });
  }

  // ---------- 导入合并辅助（RecordSyncService 使用） ----------

  static List<String> decodeStringList(Object? raw) {
    if (raw is! String || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return decoded.map((e) => e.toString()).toList();
      }
    } catch (_) {
      // 非 JSON 内容按空处理
    }
    return const [];
  }

  static List<Map<String, dynamic>> decodeMapList(Object? raw) {
    if (raw is! String || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return decoded
            .whereType<Map>()
            .map((e) => e.map((k, v) => MapEntry(k.toString(), v)))
            .toList();
      }
    } catch (_) {
      // 非 JSON 内容按空处理
    }
    return const [];
  }
}

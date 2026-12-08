// 测试共用 schema（与 lib/core/qixue/qixue_store.dart 的 onCreate 保持一致）
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<void> createQixueSchema(Database db, int version) async {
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
  await db.execute('CREATE TABLE qx_meta (k TEXT PRIMARY KEY, v TEXT NOT NULL)');
}

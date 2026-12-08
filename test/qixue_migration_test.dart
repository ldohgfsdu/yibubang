// 奇学数据库 schema 迁移测试（v1 → v2）
//
// 验收要求：v1 原始作答完整保留，v2 投影能够重建。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:yibubang/core/qixue/qixue_answer_flow.dart';
import 'package:yibubang/core/qixue/qixue_store.dart';

import 'qixue_fake_core.dart';
import 'qixue_test_env.dart';

const key = QuestionKeyDto(system: '合成', optionCount: 4, answerIndex: 1);

/// v1 建表语句（历史版本，用于构造迁移前状态）
Future<void> _createV1Schema(Database db, int version) async {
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

void main() {
  setUpAll(initSqflite);

  test('M1 v1→v2 迁移：原始作答完整保留，投影表重建', () async {
    final path =
        '${Directory.systemTemp.path}/qx_mig_${DateTime.now().microsecondsSinceEpoch}.db';
    addTearDown(() {
      final f = File(path);
      if (f.existsSync()) f.deleteSync();
    });

    var db = await databaseFactory.openDatabase(
      path,
      options: OpenDatabaseOptions(version: 1, onCreate: _createV1Schema),
    );
    await db.insert('qx_attempt', {
      'event_id': 'v1-e1',
      'learner_id': 'demo',
      'task_id': 'practice',
      'item_id': 'a',
      'item_version': '1',
      'response': '0',
      'confidence': 'unknown',
      'occurred_at_ms': 1000,
      'sandbox': 1,
      'payload_hash': 'h1',
      'committed_at_ms': 1001,
    });
    await db.insert('qx_attempt', {
      'event_id': 'v1-e2',
      'learner_id': 'demo',
      'task_id': 'practice',
      'item_id': 'a',
      'item_version': '1',
      'response': '1',
      'confidence': 'certain',
      'occurred_at_ms': 2000,
      'sandbox': 1,
      'payload_hash': 'h2',
      'committed_at_ms': 2001,
    });
    await db.insert('qx_projection', {
      'item_id': 'a',
      'due_at_ms': 1000 + 86400000,
      'reason': 'WRONG',
      'trigger_id': 'v1-e1',
      'mistakes': 1,
      'updated_at_ms': 1001,
    });
    expect(await db.getVersion(), 1);
    await db.close();

    db = await databaseFactory.openDatabase(
      path,
      options: OpenDatabaseOptions(
        version: QixueStore.schemaVersion,
        onCreate: QixueStore.createSchema,
        onUpgrade: QixueStore.migrateV1ToV2,
      ),
    );
    expect(await db.getVersion(), 2);

    // 1) 原始作答完整保留
    final attempts = await db.query('qx_attempt', orderBy: 'occurred_at_ms');
    expect(attempts.length, 2, reason: '迁移不得删除任何真实作答');
    expect(attempts.map((r) => r['event_id']).toSet(), {'v1-e1', 'v1-e2'});
    expect(attempts.first['payload_hash'], 'h1');

    // 2) 投影表按新主键重建，且为空（待重算）
    final projCols = await db.rawQuery('PRAGMA table_info(qx_projection)');
    final colNames = projCols.map((r) => r['name'] as String).toSet();
    expect(colNames.contains('learner_id'), isTrue);
    expect(colNames.contains('item_version'), isTrue);
    expect(colNames.contains('sandbox'), isTrue);
    expect((await db.query('qx_projection')).length, 0);

    // 3) 用保留的事件重建投影
    final store = QixueStore.forTesting(db);
    final flow = QixueAnswerFlow(store: store, bridge: FakeCore());
    final rows = await store.attemptsInScope(const QixueScope(
        learnerId: 'demo', itemId: 'a', itemVersion: '1', sandbox: true));
    expect(rows.length, 2, reason: '迁移后按隔离范围仍能取到全部事件');

    final proj = await flow.bridge!.project(
      index: [MapEntry('a', key.toJson())],
      events: rows
          .map((r) => {
                'id': r['event_id'],
                'task_id': r['task_id'],
                'item_id': r['item_id'],
                'response': r['response'],
                'confidence': r['confidence'],
                'at_ms': r['occurred_at_ms'],
              })
          .toList(),
    );
    expect(proj['ok'], isTrue);
    expect((proj['evaluated'] as List).length, 2);

    await db.close();
  });

  test('M2 迁移后同题不同 learner 不互相覆盖', () async {
    final path =
        '${Directory.systemTemp.path}/qx_mig2_${DateTime.now().microsecondsSinceEpoch}.db';
    addTearDown(() {
      final f = File(path);
      if (f.existsSync()) f.deleteSync();
    });

    var db = await databaseFactory.openDatabase(
      path,
      options: OpenDatabaseOptions(version: 1, onCreate: _createV1Schema),
    );
    await db.insert('qx_attempt', {
      'event_id': 'legacy-1',
      'learner_id': 'A',
      'task_id': 'practice',
      'item_id': 'a',
      'item_version': '1',
      'response': '1',
      'confidence': 'certain',
      'occurred_at_ms': 1000,
      'sandbox': 1,
      'payload_hash': 'h',
      'committed_at_ms': 1001,
    });
    await db.close();

    db = await databaseFactory.openDatabase(
      path,
      options: OpenDatabaseOptions(
        version: QixueStore.schemaVersion,
        onCreate: QixueStore.createSchema,
        onUpgrade: QixueStore.migrateV1ToV2,
      ),
    );
    final store = QixueStore.forTesting(db);
    final flow = QixueAnswerFlow(store: store, bridge: FakeCore());

    await flow.submit(
      learnerId: 'B',
      itemId: 'a',
      itemVersion: '1',
      response: '0',
      confidence: Confidence.unknown,
      questionKey: key,
      occurredAtMs: 3000,
      eventId: 'b-1',
    );

    final aRows = await store.attemptsInScope(const QixueScope(
        learnerId: 'A', itemId: 'a', itemVersion: '1', sandbox: true));
    final bRows = await store.attemptsInScope(const QixueScope(
        learnerId: 'B', itemId: 'a', itemVersion: '1', sandbox: true));
    expect(aRows.length, 1, reason: 'A 的旧事件保留');
    expect(bRows.length, 1, reason: 'B 的新事件独立');

    final pA = await store.findProjection(const QixueScope(
        learnerId: 'A', itemId: 'a', itemVersion: '1', sandbox: true));
    final pB = await store.findProjection(const QixueScope(
        learnerId: 'B', itemId: 'a', itemVersion: '1', sandbox: true));
    expect(pB, isNotNull);
    expect(pB!['reason'], 'WRONG');
    expect(pA, isNull, reason: 'A 的投影需后续重算，不能被 B 覆盖');

    await db.close();
  });
}

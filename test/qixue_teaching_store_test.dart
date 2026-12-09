// 教学记录存储测试：建表、预算计数、验证标记、回忆记录、删除
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:yibubang/db/qixue_teaching_store.dart';
import 'package:yibubang/services/qixue_teaching_models.dart';

int _seq = 0;

Future<QixueTeachingStore> freshTeachingStore() async {
  final path =
      '${Directory.systemTemp.path}/teaching_${DateTime.now().microsecondsSinceEpoch}_${_seq++}.db';
  final db = await databaseFactory.openDatabase(
    path,
    options: OpenDatabaseOptions(
      version: 1,
      onCreate: (db, _) async => QixueTeachingStore.install(db),
    ),
  );
  addTearDown(() async {
    try {
      await db.close();
    } catch (_) {}
    final f = File(path);
    if (f.existsSync()) {
      try {
        f.deleteSync();
      } catch (_) {}
    }
  });
  return QixueTeachingStore(database: () async => db);
}

TeachingEventRecord record({
  required String id,
  String learnerId = 'L1',
  String itemId = 'Q1',
  String itemVersion = 'v1',
  bool sandbox = true,
  String band = 'singleError',
  String status = 'generated',
  int createdAt = 1000,
  bool highConfidenceError = false,
}) =>
    TeachingEventRecord(
      id: id,
      learnerId: learnerId,
      itemId: itemId,
      itemVersion: itemVersion,
      sandbox: sandbox,
      band: band,
      personalized: true,
      highConfidenceError: highConfidenceError,
      keepUnknown: false,
      status: status,
      createdAt: createdAt,
      evidenceIds: const ['t:tb_1|v1|100'],
      outputText: '【判据】…',
    );

void main() {
  setUpAll(() {
    databaseFactory = databaseFactoryFfi;
  });

  test('S1 建表与写入读取', () async {
    final store = await freshTeachingStore();
    await store.insertEvent(record(id: 't1'));
    final row = await store.eventById('t1');
    expect(row, isNotNull);
    expect(row!['band'], 'singleError');
    expect(row['learner_id'], 'L1');
    expect(row['sandbox'], 1);
    expect(QixueTeachingStore.decodeStringList(row['evidence_ids']),
        ['t:tb_1|v1|100']);
  });

  test('S2 事件 id 唯一：重复写入被拒绝', () async {
    final store = await freshTeachingStore();
    await store.insertEvent(record(id: 't1'));
    await expectLater(
      store.insertEvent(record(id: 't1')),
      throwsA(isA<DatabaseException>()),
    );
  });

  test('S3 预算计数只统计已生成 / 无效记录', () async {
    final store = await freshTeachingStore();
    await store.insertEvent(record(id: 'a', status: 'generated', createdAt: 100));
    await store.insertEvent(record(id: 'b', status: 'invalid', createdAt: 200));
    await store.insertEvent(record(id: 'c', status: 'blocked', createdAt: 300));
    await store.insertEvent(record(id: 'd', status: 'failed', createdAt: 400));
    expect(await store.countSince(0), 2);
    expect(await store.countSince(250), 0);
  });

  test('S4 隔离范围查询：不同学习者 / 版本 / sandbox 不串', () async {
    final store = await freshTeachingStore();
    await store.insertEvent(record(id: 'a'));
    await store.insertEvent(record(id: 'b', learnerId: 'L2'));
    await store.insertEvent(record(id: 'c', itemVersion: 'v2'));
    await store.insertEvent(record(id: 'd', sandbox: false));
    final rows = await store.eventsOfScope(
      learnerId: 'L1',
      itemId: 'Q1',
      itemVersion: 'v1',
      sandbox: true,
    );
    expect(rows.length, 1);
    expect(rows.first['id'], 'a');
  });

  test('S5 验证标记与失败计数（教学无效上限的判据）', () async {
    final store = await freshTeachingStore();
    await store.insertEvent(record(id: 'a'));
    await store.insertEvent(record(id: 'b'));
    expect(
      await store.failedValidationCount(
        learnerId: 'L1',
        itemId: 'Q1',
        itemVersion: 'v1',
        sandbox: true,
      ),
      0,
    );

    await store.markValidation(id: 'a', status: 'failed', validatedEventId: 'e1');
    await store.markValidation(id: 'b', status: 'passed', validatedEventId: 'e2');
    expect(
      await store.failedValidationCount(
        learnerId: 'L1',
        itemId: 'Q1',
        itemVersion: 'v1',
        sandbox: true,
      ),
      1,
    );

    final pending = await store.pendingValidations();
    expect(pending, isEmpty, reason: '两条都已完成验证');
  });

  test('S6 即时回忆记录与教学事件关联', () async {
    final store = await freshTeachingStore();
    await store.insertEvent(record(id: 'a'));
    await store.insertRecall(
      const TeachingRecallRecord(
        id: 'r1',
        teachingId: 'a',
        learnerId: 'L1',
        itemId: 'Q1',
        itemVersion: 'v1',
        sandbox: true,
        rawText: '我的复述',
        scoringPoints: ['关键点1'],
        selfRating: 'partial',
        createdAt: 2000,
      ),
    );
    final recalls = await store.recallsOf('a');
    expect(recalls.length, 1);
    expect(recalls.first['raw_text'], '我的复述');
    expect(
      QixueTeachingStore.decodeStringList(recalls.first['scoring_points']),
      ['关键点1'],
    );
  });

  test('S7 删除：单条级联删除回忆；全量清空', () async {
    final store = await freshTeachingStore();
    await store.insertEvent(record(id: 'a'));
    await store.insertEvent(record(id: 'b'));
    await store.insertRecall(
      const TeachingRecallRecord(
        id: 'r1',
        teachingId: 'a',
        learnerId: 'L1',
        itemId: 'Q1',
        itemVersion: 'v1',
        sandbox: true,
        rawText: 'x',
        createdAt: 1,
      ),
    );
    await store.deleteEvent('a');
    expect(await store.eventById('a'), isNull);
    expect(await store.recallsOf('a'), isEmpty);
    expect((await store.eventById('b')), isNotNull);

    await store.deleteAll();
    expect(await store.eventById('b'), isNull);
    expect(await store.recallsOf('a'), isEmpty);
  });

  test('S8 高自信错误标记独立落库', () async {
    final store = await freshTeachingStore();
    await store.insertEvent(
      record(id: 'a', band: 'repeatedError', highConfidenceError: true),
    );
    final row = await store.eventById('a');
    expect(row!['high_confidence_error'], 1);
    expect(row['band'], 'repeatedError');
  });
}

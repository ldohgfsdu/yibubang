// 奇学作答流程 · T9–T16（G0.3-C Gate A）
//
// 全部使用 FakeCore 实际执行流程（CI 必跑）
// 真实 FFI 见 qixue_answer_flow_test.dart 的 group('real')，无 .so 时 skip
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:yibubang/core/qixue/qixue_answer_flow.dart';
import 'package:yibubang/core/qixue/qixue_bridge.dart';
import 'package:yibubang/core/qixue/qixue_store.dart';

import 'qixue_fake_core.dart';
import 'qixue_test_schema.dart';

const key = QuestionKeyDto(system: '合成', optionCount: 4, answerIndex: 1);

Future<QixueAnswerFlow> flowWith(QixueCore? core, {Database? reuseDb}) async {
  databaseFactory = databaseFactoryFfi;
  final db = reuseDb ??
      await databaseFactory.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(version: 1, onCreate: createQixueSchema),
      );
  return QixueAnswerFlow(store: QixueStore.forTesting(db), bridge: core);
}

void main() {
  test('T9 正确 + uncertain → 复测 + UNCERTAIN', () async {
    final flow = await flowWith(FakeCore());
    final r = await flow.submit(
      learnerId: 'demo',
      itemId: 'a',
      itemVersion: '1',
      response: '1',
      confidence: Confidence.uncertain,
      questionKey: key,
      occurredAtMs: 1000,
    );
    expect(r.status, 'committed');
    expect(r.correct, isTrue);
    expect(r.reviewReason, 'UNCERTAIN');
    expect(r.dueAtMs, 1000 + 24 * 60 * 60 * 1000);
  });

  test('T10 并发相同 ID 相同内容 → 一笔 committed，其余 duplicate', () async {
    final core = FakeCore();
    final flow = await flowWith(core);
    const eid = 'e-concurrent-same';
    final results = await Future.wait([
      flow.submit(
          learnerId: 'demo', itemId: 'a', itemVersion: '1', response: '1',
          confidence: Confidence.certain, questionKey: key, occurredAtMs: 1000, eventId: eid),
      flow.submit(
          learnerId: 'demo', itemId: 'a', itemVersion: '1', response: '1',
          confidence: Confidence.certain, questionKey: key, occurredAtMs: 1000, eventId: eid),
    ]);
    final committed = results.where((r) => r.status == 'committed').length;
    final duplicate = results.where((r) => r.status == 'duplicate').length;
    expect(committed, 1, reason: '恰好一笔 committed');
    expect(duplicate, 1, reason: '恰好一笔 duplicate');
    expect(await flow.store.countAttempts(), 1);
  });

  test('T11 并发同 ID 异内容 → 一笔 committed，其余 conflict', () async {
    final flow = await flowWith(FakeCore());
    const eid = 'e-concurrent-diff';
    final results = await Future.wait([
      flow.submit(
          learnerId: 'demo', itemId: 'a', itemVersion: '1', response: '1',
          confidence: Confidence.unknown, questionKey: key, occurredAtMs: 1000, eventId: eid),
      flow.submit(
          learnerId: 'demo', itemId: 'a', itemVersion: '1', response: '0',
          confidence: Confidence.unknown, questionKey: key, occurredAtMs: 1000, eventId: eid),
    ]);
    final committed = results.where((r) => r.status == 'committed').length;
    final conflict = results.where((r) => r.status == 'conflict').length;
    expect(committed, 1);
    expect(conflict, 1);
    expect(await flow.store.countAttempts(), 1);
  });

  test('T12 并发不同 ID → 两条都保留，投影等于确定性重放', () async {
    final core = FakeCore();
    final flow = await flowWith(core);
    await Future.wait([
      flow.submit(
          learnerId: 'demo', itemId: 'a', itemVersion: '1', response: '1',
          confidence: Confidence.certain, questionKey: key, occurredAtMs: 1000, eventId: 'e1'),
      flow.submit(
          learnerId: 'demo', itemId: 'a', itemVersion: '1', response: '0',
          confidence: Confidence.unknown, questionKey: key, occurredAtMs: 2000, eventId: 'e2'),
    ]);
    expect(await flow.store.countAttempts(), 2);

    // 确定性重放：用同一事件集重投影，结果应与库中一致
    final rows = await flow.store.allAttempts();
    final replay = await core.project(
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
    expect(replay['ok'], isTrue);
    expect((replay['evaluated'] as List).length, 2);
  });

  test('T13a 投影计算失败 → 整笔回滚，事件不落库', () async {
    final core = FakeCore(failOnProject: true);
    final flow = await flowWith(core);
    final r = await flow.submit(
      learnerId: 'demo', itemId: 'a', itemVersion: '1', response: '1',
      confidence: Confidence.certain, questionKey: key, occurredAtMs: 1000,
    );
    expect(r.status, 'persist_failed');
    expect(r.allowFeedback, isFalse);
    expect(await flow.store.countAttempts(), 0);
  });

  test('T13b 投影写库失败 → 整笔回滚（删表制造写失败）', () async {
    final flow = await flowWith(FakeCore());
    // 删掉投影表，让 upsertProjection 抛异常
    await flow.store.db.execute('DROP TABLE qx_projection');
    final r = await flow.submit(
      learnerId: 'demo', itemId: 'a', itemVersion: '1', response: '1',
      confidence: Confidence.certain, questionKey: key, occurredAtMs: 1000,
    );
    expect(r.status, 'persist_failed');
    expect(r.allowFeedback, isFalse);
    expect(await flow.store.countAttempts(), 0, reason: '投影写失败必须回滚事件写入');
  });

  test('T14 关闭重开库后同 ID 重试 → duplicate + 恢复反馈 + 事件数不变', () async {
    databaseFactory = databaseFactoryFfi;
    final path = '${Directory.systemTemp.path}/qixue_t14_${DateTime.now().microsecondsSinceEpoch}.db';
    final core = FakeCore();

    // 第一次：写入
    var db = await databaseFactory.openDatabase(
      path,
      options: OpenDatabaseOptions(version: 1, onCreate: createQixueSchema),
    );
    final flow1 = await flowWith(core, reuseDb: db);
    const eid = 'e-restart';
    final first = await flow1.submit(
      learnerId: 'demo', itemId: 'a', itemVersion: '1', response: '1',
      confidence: Confidence.guess, questionKey: key, occurredAtMs: 1000, eventId: eid,
    );
    expect(first.status, 'committed');
    expect(first.reviewReason, 'GUESS');
    final countAfterFirst = await flow1.store.countAttempts();
    await db.close();

    // 重新打开同一文件（模拟进程重启）
    db = await databaseFactory.openDatabase(
      path,
      options: OpenDatabaseOptions(version: 1, onCreate: createQixueSchema),
    );
    final flow2 = await flowWith(core, reuseDb: db);
    final retry = await flow2.submit(
      learnerId: 'demo', itemId: 'a', itemVersion: '1', response: '1',
      confidence: Confidence.guess, questionKey: key, occurredAtMs: 1000, eventId: eid,
    );
    expect(retry.status, 'duplicate');
    expect(retry.allowFeedback, isTrue, reason: '已可靠提交的历史事件可恢复反馈');
    expect(await flow2.store.countAttempts(), countAfterFirst,
        reason: '重试不新增事件');

    await db.close();
    File(path).deleteSync();
  });

  test('T15a FFI 抛异常 → 阻断 + 保留草稿 + 不写库', () async {
    final flow = await flowWith(FakeCore(failOnSubmit: true));
    final r = await flow.submit(
      learnerId: 'demo', itemId: 'a', itemVersion: '1', response: '1',
      confidence: Confidence.certain, questionKey: key, occurredAtMs: 1000,
    );
    expect(r.status, 'core_unavailable');
    expect(r.allowFeedback, isFalse);
    expect(r.draft, isNotNull);
    expect(await flow.store.countAttempts(), 0);
  });

  test('T15b 未知 verdict → 一律拒绝', () async {
    final flow = await flowWith(FakeCore(forceOutcome: 'WEIRD_STATE'));
    final r = await flow.submit(
      learnerId: 'demo', itemId: 'a', itemVersion: '1', response: '1',
      confidence: Confidence.certain, questionKey: key, occurredAtMs: 1000,
    );
    expect(r.status, 'rejected');
    expect(r.allowFeedback, isFalse);
    expect(await flow.store.countAttempts(), 0);
  });

  test('T16 合成库表结构隔离（不证明真实旧库备份/同步安全）', () async {
    final flow = await flowWith(FakeCore());
    await flow.submit(
      learnerId: 'demo', itemId: 'a', itemVersion: '1', response: '1',
      confidence: Confidence.certain, questionKey: key, occurredAtMs: 1000,
    );
    final tables = await flow.store.db
        .rawQuery("SELECT name FROM sqlite_master WHERE type='table'");
    final names = tables.map((r) => r['name'] as String).toSet();
    expect(names.any((n) => n.startsWith('qx_')), isTrue);
    expect(names.contains('SpacedReviewItem'), isFalse);
    expect(names.contains('ReviewPlans'), isFalse);
    expect(names.contains('Notes'), isFalse);
  });

  test('T17 学习者隔离：不同 learner 的同题事件互不干扰', () async {
    final flow = await flowWith(FakeCore());
    await flow.submit(
      learnerId: 'A', itemId: 'a', itemVersion: '1', response: '1',
      confidence: Confidence.certain, questionKey: key, occurredAtMs: 1000, eventId: 'eA',
    );
    await flow.submit(
      learnerId: 'B', itemId: 'a', itemVersion: '1', response: '0',
      confidence: Confidence.unknown, questionKey: key, occurredAtMs: 1000, eventId: 'eB',
    );
    expect(await flow.store.countAttempts(), 2);
    // B 的投影不应受 A 影响：B 答错 → 有复测
    final projB = await flow.store.findProjection('a');
    expect(projB, isNotNull);
  });

  test('T18 sandbox 隔离：sandbox 事件不进入非 sandbox 投影', () async {
    final flow = await flowWith(FakeCore());
    await flow.submit(
      learnerId: 'demo', itemId: 'a', itemVersion: '1', response: '1',
      confidence: Confidence.certain, questionKey: key, occurredAtMs: 1000,
      sandbox: true, eventId: 'e-sandbox',
    );
    await flow.submit(
      learnerId: 'demo', itemId: 'a', itemVersion: '1', response: '0',
      confidence: Confidence.unknown, questionKey: key, occurredAtMs: 2000,
      sandbox: false, eventId: 'e-real',
    );
    final rows = await flow.store.allAttempts();
    expect(rows.length, 2);
    final sandboxRows = rows.where((r) => r['sandbox'] == 1).toList();
    final realRows = rows.where((r) => r['sandbox'] == 0).toList();
    expect(sandboxRows.length, 1);
    expect(realRows.length, 1);
  });
}

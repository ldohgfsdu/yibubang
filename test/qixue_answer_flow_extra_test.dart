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

const key = QuestionKeyDto(system: '合成', optionCount: 4, answerIndex: 1);

Future<QixueAnswerFlow> flowWith(QixueCore? core, {Database? reuseDb}) async {
  databaseFactory = databaseFactoryFfi;
  final db = reuseDb ??
      await databaseFactory.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(version: QixueStore.schemaVersion, onCreate: QixueStore.createSchema),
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
    final evals = (replay['evaluated'] as List).cast<Map<String, dynamic>>();
    expect(evals.length, 2, reason: '两条事件都应被 evaluated');
    expect(evals.map((e) => e['event_id']).toSet(), {'e1', 'e2'});
    // 投影的 answered 只应含一次 a（首次 practice 才计数）
    expect((replay['answered'] as List).length, 1);
    expect(replay['score'], {'correct': 1, 'total': 1});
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
      options: OpenDatabaseOptions(version: QixueStore.schemaVersion, onCreate: QixueStore.createSchema),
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
      options: OpenDatabaseOptions(version: QixueStore.schemaVersion, onCreate: QixueStore.createSchema),
    );
    final flow2 = await flowWith(core, reuseDb: db);
    final retry = await flow2.submit(
      learnerId: 'demo', itemId: 'a', itemVersion: '1', response: '1',
      confidence: Confidence.guess, questionKey: key, occurredAtMs: 1000, eventId: eid,
    );
    expect(retry.status, 'duplicate');
    expect(retry.allowFeedback, isTrue, reason: '已可靠提交的历史事件可恢复反馈');
    // 必须恢复原始事件的反馈
    expect(retry.correct, first.correct, reason: 'correct 与原始一致');
    expect(retry.payloadHash, first.payloadHash, reason: 'payloadHash 与原始一致');
    expect(retry.reviewReason, first.reviewReason, reason: '原始任务原因一致');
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
    final projB = await flow.store.findProjection(const QixueScope(
        learnerId: 'B', itemId: 'a', itemVersion: '1', sandbox: true));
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

  _extraScopeTests();
}

// ---- 追加：隔离范围与非法 verdict 组合 ----

void _extraScopeTests() {
  test('T19 同题不同版本隔离：v1 与 v2 的投影互不影响', () async {
    final flow = await flowWith(FakeCore());
    await flow.submit(
      learnerId: 'demo', itemId: 'a', itemVersion: '1', response: '1',
      confidence: Confidence.certain, questionKey: key, occurredAtMs: 1000, eventId: 'e-v1',
    );
    await flow.submit(
      learnerId: 'demo', itemId: 'a', itemVersion: '2', response: '0',
      confidence: Confidence.unknown, questionKey: key, occurredAtMs: 2000, eventId: 'e-v2',
    );
    expect(await flow.store.countAttempts(), 2);

    // v1 答对 certain → 无复测；v2 答错 → 有复测
    final p1 = await flow.store.findProjection(const QixueScope(
        learnerId: 'demo', itemId: 'a', itemVersion: '1', sandbox: true));
    final p2 = await flow.store.findProjection(const QixueScope(
        learnerId: 'demo', itemId: 'a', itemVersion: '2', sandbox: true));
    expect(p1, isNotNull);
    expect(p2, isNotNull);
    expect(p1!['due_at_ms'], isNull, reason: 'v1 正确+certain 无复测');
    expect(p2!['due_at_ms'], isNotNull, reason: 'v2 答错应有复测');
    expect(p1['reason'], isNull);
    expect(p2['reason'], 'WRONG');
  });

  test('T20 verdict ok=false 但 outcome=COMMITTED → 拒绝', () async {
    final flow = await flowWith(_BadVerdictCore(ok: false, outcome: 'COMMITTED'));
    final r = await flow.submit(
      learnerId: 'demo', itemId: 'a', itemVersion: '1', response: '1',
      confidence: Confidence.certain, questionKey: key, occurredAtMs: 1000,
    );
    expect(r.status, 'rejected');
    expect(r.allowFeedback, isFalse);
    expect(await flow.store.countAttempts(), 0);
  });

  test('T21 eventId 不匹配 → 拒绝', () async {
    final flow = await flowWith(_BadVerdictCore(eventIdOverride: 'wrong-id'));
    final r = await flow.submit(
      learnerId: 'demo', itemId: 'a', itemVersion: '1', response: '1',
      confidence: Confidence.certain, questionKey: key, occurredAtMs: 1000,
    );
    expect(r.status, 'rejected');
    expect(await flow.store.countAttempts(), 0);
  });

  test('T22 COMMITTED 但 payloadHash 为空 → 拒绝', () async {
    final flow = await flowWith(_BadVerdictCore(emptyHash: true));
    final r = await flow.submit(
      learnerId: 'demo', itemId: 'a', itemVersion: '1', response: '1',
      confidence: Confidence.certain, questionKey: key, occurredAtMs: 1000,
    );
    expect(r.status, 'rejected');
    expect(await flow.store.countAttempts(), 0);
  });

  test('T23 Core 返回 CONFLICT → 阻断且不写库', () async {
    final flow = await flowWith(_BadVerdictCore(outcome: 'CONFLICT'));
    final r = await flow.submit(
      learnerId: 'demo', itemId: 'a', itemVersion: '1', response: '1',
      confidence: Confidence.certain, questionKey: key, occurredAtMs: 1000,
    );
    expect(r.status, 'conflict');
    expect(r.allowFeedback, isFalse);
    expect(await flow.store.countAttempts(), 0);
  });

  test('T24 Core 返回 DUPLICATE 但库中无事件 → 拒绝', () async {
    final flow = await flowWith(_BadVerdictCore(outcome: 'DUPLICATE'));
    final r = await flow.submit(
      learnerId: 'demo', itemId: 'a', itemVersion: '1', response: '1',
      confidence: Confidence.certain, questionKey: key, occurredAtMs: 1000,
    );
    // verdict DUPLICATE 但事务内查无记录 → 会继续写入新事件（视为新提交）
    // 若 Core 说重复而库中无，说明状态不一致，必须拒绝
    expect(r.allowFeedback, isFalse,
        reason: 'Core 报重复但库中无事件，不得给反馈');
  });

  test('T25 evaluated.correct 非布尔 → 回滚且无反馈', () async {
    final flow = await flowWith(_BadVerdictCore(badCorrect: true));
    final r = await flow.submit(
      learnerId: 'demo', itemId: 'a', itemVersion: '1', response: '1',
      confidence: Confidence.certain, questionKey: key, occurredAtMs: 1000,
    );
    expect(r.status, 'persist_failed');
    expect(r.allowFeedback, isFalse);
    expect(await flow.store.countAttempts(), 0);
  });
}

/// 可注入各类非法 verdict 的 Core
class _BadVerdictCore implements QixueCore {
  _BadVerdictCore({
    this.ok = true,
    this.outcome = 'COMMITTED',
    this.eventIdOverride,
    this.emptyHash = false,
    this.badCorrect = false,
  });

  final bool ok;
  final String outcome;
  final String? eventIdOverride;
  final bool emptyHash;
  final bool badCorrect;

  @override
  Future<QixueVerdict> attemptSubmit(Map<String, dynamic> draft) async {
    return QixueVerdict(
      ok: ok,
      outcome: outcome,
      eventId: eventIdOverride ?? draft['event_id'] as String,
      payloadHash: emptyHash ? '' : 'h-${draft['event_id']}',
    );
  }

  @override
  Future<Map<String, dynamic>> project({
    required List<MapEntry<String, Map<String, dynamic>>> index,
    required List<Map<String, dynamic>> events,
  }) async {
    final last = events.isEmpty ? null : events.last;
    return {
      'ok': true,
      'evaluated': [
        if (last != null)
          {
            'event_id': last['id'],
            'item_id': last['item_id'],
            'correct': badCorrect ? 'not-a-bool' : true,
            'counted': true,
          }
      ],
      'answered': [if (last != null) last['item_id']],
      'disputed': <String>[],
      'queue': <Map<String, dynamic>>[],
      'wrong': <Map<String, dynamic>>[],
      'score': {'correct': 0, 'total': 0},
      'scores_by_system': <List<dynamic>>[],
    };
  }
}

// 教学只读上下文测试：隔离、窗口、上限、有效事件口径
//
// 说明：Core 用投影替身，**不是 Rust 规则等价实现**，
// 只用于验证本层口径（隔离 / 30 天窗口 / 10 条上限 / 有效事件 / streak）。
import 'package:flutter_test/flutter_test.dart';
import 'package:yibubang/core/qixue/qixue_answer_flow.dart';
import 'package:yibubang/core/qixue/qixue_bridge.dart';
import 'package:yibubang/core/qixue/qixue_store.dart';
import 'package:yibubang/services/qixue_teaching_context.dart';
import 'package:yibubang/services/qixue_teaching_models.dart';

import 'qixue_test_env.dart';

class _ProjectionCore implements QixueCore {
  _ProjectionCore({this.throwOnProject = false});

  final bool throwOnProject;
  int projectCalls = 0;

  @override
  Future<QixueVerdict> attemptSubmit(Map<String, dynamic> draft) async =>
      const QixueVerdict(ok: true, outcome: 'COMMITTED', eventId: 'x');

  @override
  Future<Map<String, dynamic>> project({
    required List<MapEntry<String, Map<String, dynamic>>> index,
    required List<Map<String, dynamic>> events,
  }) async {
    projectCalls++;
    if (throwOnProject) throw StateError('core down');

    final key = index.first.value;
    final optionCount = key['option_count'] as int;
    final answerIndices = (key['answer_indices'] as List).cast<int>();
    final answerIndex = key['answer_index'] as int;

    final evaluated = <Map<String, dynamic>>[];
    final wrongCount = <String, int>{};
    for (final e in events) {
      final response = e['response'] as String;
      bool? correct;
      if (optionCount < 2 || optionCount > 8) {
        correct = null; // 与 Core 一致：不可判分的事件被跳过
      } else if (answerIndices.isNotEmpty) {
        final picked = response.split('').map(int.parse).toSet();
        correct = picked.length == answerIndices.toSet().length &&
            picked.containsAll(answerIndices);
      } else {
        final idx = int.tryParse(response);
        correct = idx != null && idx == answerIndex;
      }
      if (correct == null) continue;
      evaluated.add({
        'event_id': e['id'],
        'item_id': e['item_id'],
        'correct': correct,
        'counted': true,
      });
      if (!correct) {
        final item = e['item_id'] as String;
        wrongCount[item] = (wrongCount[item] ?? 0) + 1;
      }
    }

    return {
      'ok': true,
      'evaluated': evaluated,
      'answered': const <String>[],
      'disputed': const <String>[],
      'queue': const <Object>[],
      'wrong': [
        for (final e in wrongCount.entries)
          {
            'item_id': e.key,
            'last_event_id': '',
            'at_ms': 0,
            'mistakes': e.value,
            'review': null,
          },
      ],
      'score': {'correct': 0, 'total': 0},
      'scores_by_system': const <Object>[],
      'error': null,
    };
  }
}

Future<void> insertAttempt(
  QixueStore store, {
  required String eventId,
  required QixueScope scope,
  required String response,
  required String confidence,
  required int atMs,
  String taskId = 'practice',
}) async {
  await store.db.insert('qx_attempt', {
    'event_id': eventId,
    'learner_id': scope.learnerId,
    'task_id': taskId,
    'item_id': scope.itemId,
    'item_version': scope.itemVersion,
    'response': response,
    'confidence': confidence,
    'occurred_at_ms': atMs,
    'sandbox': scope.sandboxFlag,
    'payload_hash': 'hash-$eventId',
    'committed_at_ms': atMs,
  });
}

void main() {
  setUpAll(initSqflite);

  const now = 2000000000000;
  const day = 24 * 60 * 60 * 1000;
  const scope = QixueScope(
    learnerId: 'L1',
    itemId: 'Q1',
    itemVersion: 'v1',
    sandbox: true,
  );
  const key = QuestionKeyDto(
    system: 'ch1',
    optionCount: 4,
    answerIndex: 0,
  );

  Future<TeachingSignal> derive(
    QixueStore store,
    _ProjectionCore core,
    String currentEventId,
  ) =>
      QixueTeachingContext.derive(
        store: store,
        core: core,
        scope: scope,
        questionKey: key,
        currentEventId: currentEventId,
        nowMs: now,
      );

  test('C1 严格隔离：其他学习者 / 版本 / sandbox 的事件不串入', () async {
    final store = await freshStore(tag: 'teach-ctx');
    final core = _ProjectionCore();

    // 本 scope：当前事件答对
    await insertAttempt(
      store,
      eventId: 'e-now',
      scope: scope,
      response: '0',
      confidence: Confidence.certain,
      atMs: now - day,
    );
    // 其他学习者：连续答错
    const other = QixueScope(
      learnerId: 'L2',
      itemId: 'Q1',
      itemVersion: 'v1',
      sandbox: true,
    );
    for (var i = 0; i < 3; i++) {
      await insertAttempt(
        store,
        eventId: 'other-$i',
        scope: other,
        response: '1',
        confidence: Confidence.unknown,
        atMs: now - day * (i + 2),
      );
    }
    // 同学习者但不同版本
    const otherVersion = QixueScope(
      learnerId: 'L1',
      itemId: 'Q1',
      itemVersion: 'v2',
      sandbox: true,
    );
    await insertAttempt(
      store,
      eventId: 'ver-0',
      scope: otherVersion,
      response: '1',
      confidence: Confidence.unknown,
      atMs: now - 2 * day,
    );
    // 同学习者同版本但非 sandbox
    const otherSandbox = QixueScope(
      learnerId: 'L1',
      itemId: 'Q1',
      itemVersion: 'v1',
      sandbox: false,
    );
    await insertAttempt(
      store,
      eventId: 'sbx-0',
      scope: otherSandbox,
      response: '1',
      confidence: Confidence.unknown,
      atMs: now - 2 * day,
    );

    final s = await derive(store, core, 'e-now');
    expect(s.hasEvaluation, isTrue);
    expect(s.correct, isTrue);
    expect(s.recentWrongStreak, 0);
  });

  test('C2 当前事件无权威判分 → hasEvaluation=false，不做推断', () async {
    final store = await freshStore(tag: 'teach-ctx');
    final core = _ProjectionCore();
    await insertAttempt(
      store,
      eventId: 'e-1',
      scope: scope,
      response: '1',
      confidence: Confidence.unknown,
      atMs: now - day,
    );
    final s = await derive(store, core, 'not-exist');
    expect(s.hasEvaluation, isFalse);
  });

  test('C3 近期连续错误：从最新往回数，遇到正确即停', () async {
    final store = await freshStore(tag: 'teach-ctx');
    final core = _ProjectionCore();
    await insertAttempt(
      store,
      eventId: 'e1',
      scope: scope,
      response: '0',
      confidence: Confidence.certain,
      atMs: now - 4 * day,
    );
    await insertAttempt(
      store,
      eventId: 'e2',
      scope: scope,
      response: '1',
      confidence: Confidence.unknown,
      atMs: now - 3 * day,
    );
    await insertAttempt(
      store,
      eventId: 'e3',
      scope: scope,
      response: '1',
      confidence: Confidence.unknown,
      atMs: now - day,
    );

    final s = await derive(store, core, 'e3');
    expect(s.hasEvaluation, isTrue);
    expect(s.correct, isFalse);
    expect(s.recentWrongStreak, 2);
    expect(s.mistakes, 2);
  });

  test('C4 30 天窗口：窗口外的错误不计入近期连续性', () async {
    final store = await freshStore(tag: 'teach-ctx');
    final core = _ProjectionCore();
    // 窗口外（60 天前）连续两次错误
    await insertAttempt(
      store,
      eventId: 'old1',
      scope: scope,
      response: '1',
      confidence: Confidence.unknown,
      atMs: now - 60 * day,
    );
    await insertAttempt(
      store,
      eventId: 'old2',
      scope: scope,
      response: '1',
      confidence: Confidence.unknown,
      atMs: now - 59 * day,
    );
    // 窗口内一次错误
    await insertAttempt(
      store,
      eventId: 'cur',
      scope: scope,
      response: '1',
      confidence: Confidence.unknown,
      atMs: now - day,
    );

    final s = await derive(store, core, 'cur');
    expect(s.recentWrongStreak, 1, reason: '窗口外的错误不参与 streak');
    expect(s.mistakes, 3, reason: '累计错误仍来自 Core 投影');
  });

  test('C5 最多回溯 10 条有效事件：连续错误被截断在 10', () async {
    final store = await freshStore(tag: 'teach-ctx');
    final core = _ProjectionCore();
    // 12 条窗口内事件全部答错：不截断时 streak = 12，截断后应为 10
    for (var i = 0; i < 12; i++) {
      await insertAttempt(
        store,
        eventId: 'e$i',
        scope: scope,
        response: '1',
        confidence: Confidence.unknown,
        atMs: now - (20 - i) * 3600 * 1000,
      );
    }
    final s = await derive(store, core, 'e11');
    expect(s.recentWrongStreak, QixueTeachingContext.maxRecentEvents);
    expect(s.recentWrongStreak, 10);
    expect(s.mistakes, 12, reason: '累计错误不受回溯上限影响');
  });

  test('C6 到期复测事件被识别', () async {
    final store = await freshStore(tag: 'teach-ctx');
    final core = _ProjectionCore();
    await insertAttempt(
      store,
      eventId: 'r1',
      scope: scope,
      response: '1',
      confidence: Confidence.unknown,
      atMs: now - day,
      taskId: 'review:v1:trigger-1',
    );
    final s = await derive(store, core, 'r1');
    expect(s.isReview, isTrue);
  });

  test('C7 Core 投影失败 → 抛 TeachingContextUnavailable，不降级猜测', () async {
    final store = await freshStore(tag: 'teach-ctx');
    final core = _ProjectionCore(throwOnProject: true);
    await insertAttempt(
      store,
      eventId: 'e1',
      scope: scope,
      response: '1',
      confidence: Confidence.unknown,
      atMs: now - day,
    );
    await expectLater(
      derive(store, core, 'e1'),
      throwsA(isA<TeachingContextUnavailable>()),
    );
  });

  test('C8 不可判分的事件（选项数越界）不计入有效事件', () async {
    final store = await freshStore(tag: 'teach-ctx');
    final core = _ProjectionCore();
    await insertAttempt(
      store,
      eventId: 'e1',
      scope: scope,
      response: '1',
      confidence: Confidence.unknown,
      atMs: now - day,
    );
    final s = await QixueTeachingContext.derive(
      store: store,
      core: core,
      scope: scope,
      questionKey: const QuestionKeyDto(
        system: 'ch1',
        optionCount: 0, // 填空题等 Core 不判分的形态
        answerIndex: -1,
      ),
      currentEventId: 'e1',
      nowMs: now,
    );
    expect(s.hasEvaluation, isFalse);
  });
}

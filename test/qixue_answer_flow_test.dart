// 奇学作答流程测试（G0.3-C Gate A）
//
// 两组：
//   group('fake')   —— 用 FakeCore 实际执行流程断言（CI 必跑，必须 PASS）
//   group('real')   —— 真实 FFI；无 .so 时显式 skip，标记为 UNRUN
//
// 报告中 fake / real 分开统计，不混报。
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:yibubang/core/qixue/qixue_answer_flow.dart';
import 'package:yibubang/core/qixue/qixue_bridge.dart';
import 'package:yibubang/core/qixue/qixue_store.dart';

import 'qixue_fake_core.dart';
import 'qixue_test_schema.dart';

const key = QuestionKeyDto(system: '合成-生物化学', optionCount: 4, answerIndex: 1);

Future<QixueAnswerFlow> flowWith(QixueCore? core) async {
  databaseFactory = databaseFactoryFfi;
  final db = await databaseFactory.openDatabase(
    inMemoryDatabasePath,
    options: OpenDatabaseOptions(version: 1, onCreate: createQixueSchema),
  );
  return QixueAnswerFlow(store: QixueStore.forTesting(db), bridge: core);
}

void main() {
  // ============================================================
  // fake：CI 必跑
  // ============================================================
  group('fake', () {
    test('T1 正确作答 → committed / 允许反馈 / 无复测任务', () async {
      final flow = await flowWith(FakeCore());
      final r = await flow.submit(
        learnerId: 'demo',
        itemId: 'a',
        itemVersion: '1',
        response: '1',
        confidence: Confidence.certain,
        questionKey: key,
        occurredAtMs: 10000,
      );
      expect(r.status, 'committed');
      expect(r.allowFeedback, isTrue);
      expect(r.correct, isTrue);
      expect(r.dueAtMs, isNull);
      expect(await flow.store.countAttempts(), 1);
    });

    test('T2 错误作答 → committed / 24h 复测 / WRONG', () async {
      final flow = await flowWith(FakeCore());
      final r = await flow.submit(
        learnerId: 'demo',
        itemId: 'a',
        itemVersion: '1',
        response: '0',
        confidence: Confidence.unknown,
        questionKey: key,
        occurredAtMs: 10000,
      );
      expect(r.status, 'committed');
      expect(r.correct, isFalse);
      expect(r.dueAtMs, 10000 + 24 * 60 * 60 * 1000);
      expect(r.reviewReason, 'WRONG');
    });

    test('T3 蒙对 → committed / 复测 / GUESS', () async {
      final flow = await flowWith(FakeCore());
      final r = await flow.submit(
        learnerId: 'demo',
        itemId: 'a',
        itemVersion: '1',
        response: '1',
        confidence: Confidence.guess,
        questionKey: key,
        occurredAtMs: 10000,
      );
      expect(r.status, 'committed');
      expect(r.correct, isTrue);
      expect(r.dueAtMs, isNotNull);
      expect(r.reviewReason, 'GUESS');
    });

    test('T4 重复提交 → duplicate / 不新增记录', () async {
      final flow = await flowWith(FakeCore());
      const eid = 'e-dup';
      await flow.submit(
        learnerId: 'demo',
        itemId: 'a',
        itemVersion: '1',
        response: '0',
        confidence: Confidence.unknown,
        questionKey: key,
        occurredAtMs: 10000,
        eventId: eid,
      );
      final before = await flow.store.countAttempts();
      final r2 = await flow.submit(
        learnerId: 'demo',
        itemId: 'a',
        itemVersion: '1',
        response: '0',
        confidence: Confidence.unknown,
        questionKey: key,
        occurredAtMs: 10000,
        eventId: eid,
      );
      expect(r2.status, 'duplicate');
      expect(await flow.store.countAttempts(), before);
    });

    test('T5 同 ID 异内容 → conflict / 原记录不变 / 无反馈', () async {
      final flow = await flowWith(FakeCore());
      const eid = 'e-conflict';
      await flow.submit(
        learnerId: 'demo',
        itemId: 'a',
        itemVersion: '1',
        response: '0',
        confidence: Confidence.unknown,
        questionKey: key,
        occurredAtMs: 10000,
        eventId: eid,
      );
      final r2 = await flow.submit(
        learnerId: 'demo',
        itemId: 'a',
        itemVersion: '1',
        response: '1',
        confidence: Confidence.unknown,
        questionKey: key,
        occurredAtMs: 10000,
        eventId: eid,
      );
      expect(r2.status, 'conflict');
      expect(r2.allowFeedback, isFalse);
      // 原记录未被覆盖
      final row = await flow.store.findAttempt(eid);
      expect(row!['response'], '0');
      expect(await flow.store.countAttempts(), 1);
    });

    test('T5b 同 ID 但 confidence 不同也算 conflict（完整内容比较）', () async {
      final flow = await flowWith(FakeCore());
      const eid = 'e-conf-conf';
      await flow.submit(
        learnerId: 'demo',
        itemId: 'a',
        itemVersion: '1',
        response: '0',
        confidence: Confidence.unknown,
        questionKey: key,
        occurredAtMs: 10000,
        eventId: eid,
      );
      final r2 = await flow.submit(
        learnerId: 'demo',
        itemId: 'a',
        itemVersion: '1',
        response: '0',
        confidence: Confidence.certain, // 仅 confidence 不同
        questionKey: key,
        occurredAtMs: 10000,
        eventId: eid,
      );
      expect(r2.status, 'conflict');
    });

    test('T6 Core 不可用 → core_unavailable / 阻断 / 不写库 / 保留草稿', () async {
      final flow = await flowWith(null);
      final r = await flow.submit(
        learnerId: 'demo',
        itemId: 'a',
        itemVersion: '1',
        response: '1',
        confidence: Confidence.certain,
        questionKey: key,
        occurredAtMs: 10000,
      );
      expect(r.status, 'core_unavailable');
      expect(r.allowFeedback, isFalse);
      expect(r.draft, isNotNull);
      expect(r.draft!['response'], '1');
      expect(await flow.store.countAttempts(), 0);
    });

    test('T7 非法空响应 → rejected / 不写库', () async {
      final flow = await flowWith(FakeCore());
      final r = await flow.submit(
        learnerId: 'demo',
        itemId: 'a',
        itemVersion: '1',
        response: ' ',
        confidence: Confidence.unknown,
        questionKey: key,
        occurredAtMs: 10000,
      );
      expect(r.status, 'rejected');
      expect(r.allowFeedback, isFalse);
      expect(await flow.store.countAttempts(), 0);
    });

    test('T8 自信度缺省 → unknown', () async {
      final flow = await flowWith(FakeCore());
      final r = await flow.submit(
        learnerId: 'demo',
        itemId: 'c',
        itemVersion: '1',
        response: '1',
        confidence: null,
        questionKey: const QuestionKeyDto(system: 'x', optionCount: 4, answerIndex: 1),
        occurredAtMs: 30000,
      );
      expect(r.status, 'committed');
      final rows = await flow.store.allAttempts();
      expect(rows.last['confidence'], 'unknown');
    });
  });

  // ============================================================
  // real：无 .so 时显式 skip（UNRUN）
  // ============================================================
  group('real', () {
    late QixueBridge bridge;
    var available = false;

    setUpAll(() {
      try {
        bridge = QixueBridge.open();
        available = true;
      } catch (_) {
        available = false;
      }
    });

    test('R1 ABI 主版本 == 2', () {
      if (!available) {
        markTestSkipped('真实 Core 不可用：UNRUN');
        return;
      }
      expect(bridge.abiVersion >> 16, 2);
    });

    test('R2 正确作答（真实 FFI）', () async {
      if (!available) {
        markTestSkipped('真实 Core 不可用：UNRUN');
        return;
      }
      final flow = await flowWith(bridge);
      final r = await flow.submit(
        learnerId: 'demo',
        itemId: 'a',
        itemVersion: '1',
        response: '1',
        confidence: Confidence.certain,
        questionKey: key,
        occurredAtMs: 10000,
      );
      expect(r.status, 'committed');
      expect(r.allowFeedback, isTrue);
      expect(r.correct, isTrue);
    });

    test('R3 错误作答（真实 FFI）→ 24h 复测', () async {
      if (!available) {
        markTestSkipped('真实 Core 不可用：UNRUN');
        return;
      }
      final flow = await flowWith(bridge);
      final r = await flow.submit(
        learnerId: 'demo',
        itemId: 'a',
        itemVersion: '1',
        response: '0',
        confidence: Confidence.unknown,
        questionKey: key,
        occurredAtMs: 10000,
      );
      expect(r.status, 'committed');
      expect(r.correct, isFalse);
      expect(r.reviewReason, 'WRONG');
    });
  });
}

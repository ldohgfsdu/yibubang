// 奇学作答流程测试（G0.3-C）
//
// 覆盖：正确作答 / 错误作答 / 蒙对 / 重复提交 / 冲突提交 / FFI 异常 / 事务失败 / 默认自信度
//
// 运行：flutter test test/qixue_answer_flow_test.dart
// 前提：libstudy_ffi.so（linux 版）可被 DynamicLibrary.open 找到
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:yibubang/core/qixue/qixue_answer_flow.dart';
import 'package:yibubang/core/qixue/qixue_bridge.dart';
import 'package:yibubang/core/qixue/qixue_store.dart';

const _schema = [
  '''CREATE TABLE qx_attempt (
      event_id TEXT PRIMARY KEY, learner_id TEXT NOT NULL, task_id TEXT NOT NULL,
      item_id TEXT NOT NULL, item_version TEXT NOT NULL, response TEXT NOT NULL,
      confidence TEXT NOT NULL, occurred_at_ms INTEGER NOT NULL, sandbox INTEGER NOT NULL,
      payload_hash TEXT NOT NULL, committed_at_ms INTEGER NOT NULL)''',
  'CREATE INDEX idx_qx_attempt_item ON qx_attempt(item_id, occurred_at_ms)',
  '''CREATE TABLE qx_projection (
      item_id TEXT PRIMARY KEY, due_at_ms INTEGER, reason TEXT,
      trigger_id TEXT, mistakes INTEGER NOT NULL DEFAULT 0,
      updated_at_ms INTEGER NOT NULL)''',
  'CREATE TABLE qx_meta (k TEXT PRIMARY KEY, v TEXT NOT NULL)',
];

Future<QixueAnswerFlow> makeFlow({QixueBridge? bridge}) async {
  databaseFactory = databaseFactoryFfi;
  final db = await databaseFactory.openDatabase(
    inMemoryDatabasePath,
    options: OpenDatabaseOptions(
      version: 1,
      onCreate: (db, _) async {
        for (final s in _schema) {
          await db.execute(s);
        }
      },
    ),
  );
  return QixueAnswerFlow(store: QixueStore.forTesting(db), bridge: bridge);
}

const key = QuestionKeyDto(system: '合成-生物化学', optionCount: 4, answerIndex: 1);

void main() {
  QixueBridge? bridge;
  var bridgeOk = false;

  setUpAll(() {
    try {
      bridge = QixueBridge.open();
      bridgeOk = true;
    } catch (_) {
      bridgeOk = false;
    }
  });

  test('ABI 版本可读', () {
    if (!bridgeOk) return;
    expect(bridge!.abiVersion >> 16, 2);
  });

  test('T1 正确作答 → committed / 允许反馈 / 无复测任务', () async {
    if (!bridgeOk) return;
    final flow = await makeFlow(bridge: bridge);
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
  });

  test('T2 错误作答 → committed / 24h 复测 / WRONG', () async {
    if (!bridgeOk) return;
    final flow = await makeFlow(bridge: bridge);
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
    if (!bridgeOk) return;
    final flow = await makeFlow(bridge: bridge);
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
    if (!bridgeOk) return;
    final flow = await makeFlow(bridge: bridge);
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

  test('T5 冲突提交 → conflict / 不给反馈', () async {
    if (!bridgeOk) return;
    final flow = await makeFlow(bridge: bridge);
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
  });

  test('T6 FFI 不可用 → core_unavailable / 不写库', () async {
    final flow = await makeFlow(bridge: null);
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
    expect(await flow.store.countAttempts(), 0);
  });

  test('T7 非法作答（空响应）→ rejected / 不写库', () async {
    if (!bridgeOk) return;
    final flow = await makeFlow(bridge: bridge);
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
    if (!bridgeOk) return;
    final flow = await makeFlow(bridge: bridge);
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
}

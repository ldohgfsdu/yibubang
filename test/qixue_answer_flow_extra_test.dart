// 奇学作答流程 · 补充测试 T9–T16（G0.3-C Gate A）
//
// 说明：
//   - 本文件用 FakeCore（mock）验证流程与事务逻辑，**不代表真实 FFI 通过**
//   - 真实 ARM64 FFI 由真机 Gate B 验证，两者在报告中分开
//   - 并发/故障注入在 Dart 单测里只能部分覆盖，无法覆盖的标 UNRUN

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

/// 模拟 Core：只实现流程需要的最小语义，不复制 Rust 规则细节。
class FakeCore implements QixueCore {
  FakeCore({this.answerIndex = 1, this.failOnSubmit = false, this.failOnProject = false});

  final int answerIndex;
  bool failOnSubmit;
  bool failOnProject;
  int submitCalls = 0;
  int projectCalls = 0;

  @override
  Future<QixueVerdict> attemptSubmit(Map<String, dynamic> draft) async {
    submitCalls++;
    if (failOnSubmit) throw StateError('fake submit failure');
    final resp = (draft['response'] as String?)?.trim() ?? '';
    if (resp.isEmpty) {
      return const QixueVerdict(ok: false, outcome: 'REJECTED', eventId: '', error: 'empty');
    }
    return QixueVerdict(
      ok: true,
      outcome: 'COMMITTED',
      eventId: draft['event_id'] as String,
      payloadHash: 'fake-hash-${draft['event_id']}',
    );
  }

  @override
  Future<Map<String, dynamic>> project({
    required List<MapEntry<String, Map<String, dynamic>>> index,
    required List<Map<String, dynamic>> events,
  }) async {
    projectCalls++;
    if (failOnProject) throw StateError('fake project failure');

    final key = index.isEmpty ? null : index.first.value;
    final ai = (key?['answer_index'] as int?) ?? answerIndex;

    final answered = <String>[];
    final queue = <Map<String, dynamic>>[];
    final wrong = <Map<String, dynamic>>[];
    var correctCount = 0;
    var total = 0;

    for (final e in events) {
      final taskId = e['task_id'] as String;
      final itemId = e['item_id'] as String;
      if (taskId != 'practice') continue;
      if (answered.contains(itemId)) continue;
      answered.add(itemId);

      final resp = (e['response'] as String).trim();
      final idx = int.tryParse(resp);
      if (idx == null) continue;
      final correct = idx == ai;
      total++;
      if (correct) correctCount++;

      final conf = e['confidence'] as String;
      String? reason;
      if (!correct) {
        reason = 'WRONG';
      } else if (conf == 'uncertain') {
        reason = 'UNCERTAIN';
      } else if (conf == 'guess') {
        reason = 'GUESS';
      }
      if (reason != null) {
        queue.add({
          'task_id': 'review:v1:${e['id']}',
          'item_id': itemId,
          'trigger_id': e['id'],
          'due_at_ms': (e['at_ms'] as int) + 24 * 60 * 60 * 1000,
          'reason': reason,
        });
      }
      if (!correct) {
        wrong.add({
          'item_id': itemId,
          'last_event_id': e['id'],
          'at_ms': e['at_ms'],
          'mistakes': 1,
        });
      }
    }

    return {
      'ok': true,
      'answered': answered,
      'disputed': <String>[],
      'queue': queue,
      'wrong': wrong,
      'score': {'correct': correctCount, 'total': total},
      'scores_by_system': <List<dynamic>>[],
    };
  }
}

Future<QixueAnswerFlow> makeFlow(QixueCore? core) async {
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
  return QixueAnswerFlow(store: QixueStore.forTesting(db), bridge: core);
}

const key = QuestionKeyDto(system: '合成', optionCount: 4, answerIndex: 1);

void main() {
  test('T9 正确 + 模糊（uncertain）→ 产生复测，reason=UNCERTAIN', () async {
    final flow = await makeFlow(FakeCore());
    final r = await flow.submit(
      learnerId: 'demo', itemId: 'a', itemVersion: '1', response: '1',
      confidence: Confidence.uncertain, questionKey: key, occurredAtMs: 1000,
    );
    expect(r.status, 'committed');
    expect(r.correct, isTrue);
    expect(r.reviewReason, 'UNCERTAIN');
    expect(r.dueAtMs, 1000 + 24 * 60 * 60 * 1000);
  });

  test('T10 并发相同 eventId：一笔写入，其余不新增', () async {
    final flow = await makeFlow(FakeCore());
    const eid = 'e-concurrent-same';
    final results = await Future.wait([
      flow.submit(learnerId: 'demo', itemId: 'a', itemVersion: '1', response: '1',
          confidence: Confidence.certain, questionKey: key, occurredAtMs: 1000, eventId: eid),
      flow.submit(learnerId: 'demo', itemId: 'a', itemVersion: '1', response: '1',
          confidence: Confidence.certain, questionKey: key, occurredAtMs: 1000, eventId: eid),
    ]);
    final committed = results.where((r) => r.status == 'committed').length;
    expect(await flow.store.countAttempts(), 1, reason: '同 ID 只落一条');
    expect(committed + results.where((r) => r.status == 'duplicate').length, 2);
  });

  test('T11 并发同 ID 不同内容：至多一笔成功，其余 conflict', () async {
    final flow = await makeFlow(FakeCore());
    const eid = 'e-concurrent-diff';
    final results = await Future.wait([
      flow.submit(learnerId: 'demo', itemId: 'a', itemVersion: '1', response: '1',
          confidence: Confidence.unknown, questionKey: key, occurredAtMs: 1000, eventId: eid),
      flow.submit(learnerId: 'demo', itemId: 'a', itemVersion: '1', response: '0',
          confidence: Confidence.unknown, questionKey: key, occurredAtMs: 1000, eventId: eid),
    ]);
    final statuses = results.map((r) => r.status).toList();
    expect(statuses.contains('conflict') || statuses.contains('committed'), isTrue);
    expect(await flow.store.countAttempts(), 1);
  });

  test('T12 不同 ID 并发：两条都保留', () async {
    final flow = await makeFlow(FakeCore());
    await Future.wait([
      flow.submit(learnerId: 'demo', itemId: 'a', itemVersion: '1', response: '1',
          confidence: Confidence.certain, questionKey: key, occurredAtMs: 1000, eventId: 'e1'),
      flow.submit(learnerId: 'demo', itemId: 'a', itemVersion: '1', response: '0',
          confidence: Confidence.unknown, questionKey: key, occurredAtMs: 2000, eventId: 'e2'),
    ]);
    expect(await flow.store.countAttempts(), 2);
  });

  test('T13 投影失败：整笔回滚，事件不落库，无反馈', () async {
    final core = FakeCore(failOnProject: true);
    final flow = await makeFlow(core);
    final r = await flow.submit(
      learnerId: 'demo', itemId: 'a', itemVersion: '1', response: '1',
      confidence: Confidence.certain, questionKey: key, occurredAtMs: 1000,
    );
    expect(r.status, 'persist_failed');
    expect(r.allowFeedback, isFalse);
    expect(await flow.store.countAttempts(), 0, reason: '投影失败必须回滚事件写入');
  });

  test('T14 commit 后重试（回调丢失模拟）：恢复原反馈，不重复证据', () async {
    final flow = await makeFlow(FakeCore());
    const eid = 'e-lost-callback';
    final first = await flow.submit(
      learnerId: 'demo', itemId: 'a', itemVersion: '1', response: '1',
      confidence: Confidence.guess, questionKey: key, occurredAtMs: 1000, eventId: eid,
    );
    expect(first.status, 'committed');
    // 模拟 UI 回调丢失，重启后用同 ID 重试
    final retry = await flow.submit(
      learnerId: 'demo', itemId: 'a', itemVersion: '1', response: '1',
      confidence: Confidence.guess, questionKey: key, occurredAtMs: 1000, eventId: eid,
    );
    expect(retry.status, 'duplicate');
    expect(retry.allowFeedback, isTrue);
    expect(await flow.store.countAttempts(), 1);
  });

  test('T15 提交异常（FFI 抛错）：阻断反馈 + 保留草稿', () async {
    final core = FakeCore(failOnSubmit: true);
    final flow = await makeFlow(core);
    final r = await flow.submit(
      learnerId: 'demo', itemId: 'a', itemVersion: '1', response: '1',
      confidence: Confidence.certain, questionKey: key, occurredAtMs: 1000,
    );
    expect(r.status, 'core_unavailable');
    expect(r.allowFeedback, isFalse);
    expect(r.draft, isNotNull, reason: '必须保留草稿供重试');
    expect(await flow.store.countAttempts(), 0);
  });

  test('T16 qixue.db 独立：不触碰 legacy user_data 表', () async {
    final flow = await makeFlow(FakeCore());
    await flow.submit(
      learnerId: 'demo', itemId: 'a', itemVersion: '1', response: '1',
      confidence: Confidence.certain, questionKey: key, occurredAtMs: 1000,
    );
    // 本测试库只建了 qx_* 三张表；断言不存在任何 legacy 表
    final tables = await flow.store.db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table'");
    final names = tables.map((r) => r['name'] as String).toSet();
    expect(names.any((n) => n.startsWith('qx_')), isTrue);
    expect(names.contains('SpacedReviewItem'), isFalse);
    expect(names.contains('ReviewPlans'), isFalse);
  });
}

// 测试共用的 FakeCore
//
// 严格说明：
//   - 本 Fake 只实现流程测试需要的最小语义，**不是 Rust 规则的等价实现**
//   - 用它跑出的 PASS 只证明「Dart 流程与事务逻辑正确」，不代表真实 Core 通过
//   - 真实 FFI 由 group('real') 与真机 Gate B 覆盖，报告中分开统计
import 'package:yibubang/core/qixue/qixue_bridge.dart';

class FakeCore implements QixueCore {
  FakeCore({
    this.answerIndex = 1,
    this.failOnSubmit = false,
    this.failOnProject = false,
    this.forceOutcome,
  });

  final int answerIndex;
  bool failOnSubmit;
  bool failOnProject;

  /// 强制返回某个 outcome，用于测试未知 verdict 拒绝
  String? forceOutcome;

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
      outcome: forceOutcome ?? 'COMMITTED',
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

    final evaluated = <Map<String, dynamic>>[];
    final answered = <String>[];
    final queue = <Map<String, dynamic>>[];
    final wrong = <Map<String, dynamic>>[];
    var correctCount = 0;
    var total = 0;

    for (final e in events) {
      final taskId = e['task_id'] as String;
      final itemId = e['item_id'] as String;
      if (taskId != 'practice') continue;

      final resp = (e['response'] as String).trim();
      final idx = int.tryParse(resp);
      if (idx == null) continue;
      final correct = idx == ai;

      final isNew = !answered.contains(itemId);
      if (isNew) answered.add(itemId);

      evaluated.add({
        'event_id': e['id'],
        'item_id': itemId,
        'correct': correct,
        'counted': isNew,
      });
      if (!isNew) continue;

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
      'evaluated': evaluated,
      'answered': answered,
      'disputed': <String>[],
      'queue': queue,
      'wrong': wrong,
      'score': {'correct': correctCount, 'total': total},
      'scores_by_system': <List<dynamic>>[],
    };
  }
}

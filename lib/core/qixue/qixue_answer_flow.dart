// 奇学作答流程（G0.3-C）
//
// 唯一事务协调点。顺序不可交换：
//   ① Rust 校验（合法性/幂等）—— 只判规则，不落库
//   ② SQLite 事务：写事件 → 读全量事件 → 调 Rust 重投影 → 写投影
//   ③ 只有 ② 整体成功，才允许向 UI 返回「可展示答案」
//
// 任何一步失败都不产生虚假成功状态。
import 'qixue_bridge.dart';
import 'qixue_store.dart';

/// 自信度词表（对齐 Rust 侧 CONFIDENCE）
class Confidence {
  static const unknown = 'unknown';
  static const certain = 'certain';
  static const uncertain = 'uncertain';
  static const guess = 'guess';
  static const all = [unknown, certain, uncertain, guess];
  static String normalize(String? v) => all.contains(v) ? v! : unknown;
}

/// 题目判分键（与 Rust QuestionKey 对齐）
class QuestionKeyDto {
  const QuestionKeyDto({
    required this.system,
    required this.optionCount,
    required this.answerIndex,
  });
  final String system;
  final int optionCount;
  final int answerIndex;

  Map<String, dynamic> toJson() => {
        'system': system,
        'option_count': optionCount,
        'answer_index': answerIndex,
      };
}

class SubmitOutcome {
  const SubmitOutcome({
    required this.status,
    required this.allowFeedback,
    this.eventId,
    this.payloadHash,
    this.message,
    this.correct,
    this.dueAtMs,
    this.reviewReason,
    this.draft,
  });

  /// committed | duplicate | conflict | rejected | persist_failed | core_unavailable
  final String status;

  /// 只有 true 才允许 UI 展示答案与反馈
  final bool allowFeedback;

  final String? eventId;
  final String? payloadHash;
  final String? message;

  /// 由 Rust projectTraining 判定的结果；null 表示无法判定
  final bool? correct;

  final int? dueAtMs;
  final String? reviewReason;

  /// 失败时保留的草稿，供用户重试（不落库、不产生证据）
  final Map<String, dynamic>? draft;

  bool get isSuccess => allowFeedback;
}

/// 事务内中止信号（携带最终状态，避免误报 persist_failed）
class _AbortTx implements Exception {
  _AbortTx(this.reason);
  final String reason;
}

class QixueAnswerFlow {
  QixueAnswerFlow({required this.store, QixueCore? bridge}) : _bridge = bridge;

  final QixueStore store;
  final QixueCore? _bridge;

  QixueCore? get bridge => _bridge;

  Future<SubmitOutcome> submit({
    required String learnerId,
    required String itemId,
    required String itemVersion,
    required String response,
    required QuestionKeyDto questionKey,
    String? confidence,
    String taskId = 'practice',
    int? occurredAtMs,
    bool sandbox = true,
    String? eventId,
  }) async {
    final conf = Confidence.normalize(confidence);
    final at = occurredAtMs ?? DateTime.now().millisecondsSinceEpoch;
    final eid = eventId ?? _makeEventId(learnerId, itemId, at);

    // 提交草稿快照（失败时回传给 UI 供重试，不落库）
    final draftSnapshot = <String, dynamic>{
      'event_id': eid,
      'learner_id': learnerId,
      'task_id': taskId,
      'item_id': itemId,
      'item_version': itemVersion,
      'response': response,
      'confidence': conf,
      'occurred_at_ms': at,
      'sandbox': sandbox,
    };

    // ---------- ① Rust 校验 ----------
    final b = _bridge;
    if (b == null) {
      // 奇学模式失败必须阻断反馈，不允许静默降级为普通作答
      return SubmitOutcome(
        status: 'core_unavailable',
        allowFeedback: false,
        eventId: eid,
        message: '奇学 Core 不可用。答案未提交，草稿已保留，可重试或显式结束奇学会话',
        draft: draftSnapshot,
      );
    }

    QixueVerdict verdict;
    try {
      verdict = await b.attemptSubmit({
        'event_id': eid,
        'learner_id': learnerId,
        'task_id': taskId,
        'item_id': itemId,
        'item_version': itemVersion,
        'response': response,
        'confidence': conf,
        'occurred_at_ms': at,
        'sandbox': sandbox,
      });
    } on QixueUnavailable catch (e) {
      return SubmitOutcome(
        status: 'core_unavailable',
        allowFeedback: false,
        eventId: eid,
        message: e.toString(),
        draft: draftSnapshot,
      );
    } catch (e) {
      return SubmitOutcome(
        status: 'core_unavailable',
        allowFeedback: false,
        eventId: eid,
        message: 'FFI 调用异常：$e',
        draft: draftSnapshot,
      );
    }

    // 未知或不合法 verdict 一律拒绝，不猜测
    const known = {'COMMITTED', 'DUPLICATE', 'CONFLICT', 'REJECTED'};
    if (!known.contains(verdict.outcome)) {
      return SubmitOutcome(
        status: 'rejected',
        allowFeedback: false,
        eventId: eid,
        message: 'Core 返回未知 verdict：${verdict.outcome}',
        draft: draftSnapshot,
      );
    }

    if (verdict.isRejected) {
      return SubmitOutcome(
        status: 'rejected',
        allowFeedback: false,
        eventId: eid,
        message: verdict.error ?? '作答被规则拒绝',
        draft: draftSnapshot,
      );
    }

    // ---------- ② 事务：写事件 → 重投影 → 写投影 ----------
    int? dueAtMs;
    String? reason;
    bool? correct;
    String? earlyStatus; // duplicate / conflict（事务内判定）
    try {
      await store.db.transaction((txn) async {
        // ---- 事务内最终幂等裁决：比较完整规范化内容 ----
        final same = await txn.query('qx_attempt',
            where: 'event_id = ?', whereArgs: [eid], limit: 1);
        if (same.isNotEmpty) {
          final row = same.first;
          final identical = row['learner_id'] == learnerId &&
              row['task_id'] == taskId &&
              row['item_id'] == itemId &&
              row['item_version'] == itemVersion &&
              row['response'] == response &&
              row['confidence'] == conf &&
              row['occurred_at_ms'] == at &&
              row['sandbox'] == (sandbox ? 1 : 0);
          earlyStatus = identical ? 'duplicate' : 'conflict';
          if (!identical) {
            throw _AbortTx('conflict');
          }
          return; // duplicate：不写库、不重投影
        }

        await store.insertAttempt(txn, {
          'event_id': eid,
          'learner_id': learnerId,
          'task_id': taskId,
          'item_id': itemId,
          'item_version': itemVersion,
          'response': response,
          'confidence': conf,
          'occurred_at_ms': at,
          'sandbox': sandbox ? 1 : 0,
          'payload_hash': verdict.payloadHash ?? '',
          'committed_at_ms': DateTime.now().millisecondsSinceEpoch,
        });

        // ---- 事件集按学习者 / 题目 / 版本 / sandbox 过滤 ----
        final rows = await txn.query(
          'qx_attempt',
          where: 'learner_id = ? AND item_id = ? AND item_version = ? AND sandbox = ?',
          whereArgs: [learnerId, itemId, itemVersion, sandbox ? 1 : 0],
          orderBy: 'occurred_at_ms ASC, event_id ASC',
        );

        final proj = await b.project(
          index: [MapEntry(itemId, questionKey.toJson())],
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

        if (proj['ok'] != true) {
          throw StateError('Rust 投影失败：${proj['error']}');
        }

        // ---- 本次判分必须来自 evaluated 中本条事件，不靠历史 wrong 推断 ----
        final evaluated = (proj['evaluated'] as List?) ?? const [];
        final mine = evaluated.cast<Map<String, dynamic>?>().firstWhere(
              (e) => e != null && e['event_id'] == eid,
              orElse: () => null,
            );
        if (mine == null) {
          throw StateError('投影未返回本次事件的判分');
        }
        correct = mine['correct'] as bool?;

        final queue = (proj['queue'] as List?) ?? const [];
        final task = queue.cast<Map<String, dynamic>?>().firstWhere(
              (t) => t != null && t['item_id'] == itemId,
              orElse: () => null,
            );
        if (task != null) {
          dueAtMs = task['due_at_ms'] as int?;
          reason = task['reason'] as String?;
        }

        final wrongList = (proj['wrong'] as List?) ?? const [];
        await store.upsertProjection(txn, {
          'item_id': itemId,
          'due_at_ms': dueAtMs,
          'reason': reason,
          'trigger_id': task?['trigger_id'],
          'mistakes': wrongList.where((w) => w['item_id'] == itemId).length,
          'updated_at_ms': DateTime.now().millisecondsSinceEpoch,
        });
        await store.setMeta(txn, 'last_event_id', eid);
      });
    } on _AbortTx catch (e) {
      return SubmitOutcome(
        status: e.reason,
        allowFeedback: false,
        eventId: eid,
        message: e.reason == 'conflict'
            ? '同一 eventId 的作答内容不一致，已拒绝覆盖'
            : '事务中止：${e.reason}',
        draft: draftSnapshot,
      );
    } catch (e) {
      return SubmitOutcome(
        status: 'persist_failed',
        allowFeedback: false,
        eventId: eid,
        message: '持久化失败：$e',
        draft: draftSnapshot,
      );
    }

    if (earlyStatus == 'duplicate') {
      final proj = await store.findProjection(itemId);
      return SubmitOutcome(
        status: 'duplicate',
        allowFeedback: true,
        eventId: eid,
        payloadHash: verdict.payloadHash,
        message: '重复提交，已忽略',
        dueAtMs: proj?['due_at_ms'] as int?,
        reviewReason: proj?['reason'] as String?,
      );
    }

    // ---------- ③ 只有到这里才允许反馈 ----------
    return SubmitOutcome(
      status: 'committed',
      allowFeedback: true,
      eventId: eid,
      payloadHash: verdict.payloadHash,
      correct: correct,
      dueAtMs: dueAtMs,
      reviewReason: reason,
    );
  }

  static String _makeEventId(String learner, String item, int at) =>
      'qx-$learner-$item-$at';
}

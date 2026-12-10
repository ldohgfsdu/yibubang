// 奇学作答流程（G0.3-C）
//
// 唯一事务协调点。顺序不可交换：
//   ① Core 校验（合法性/幂等）—— 只判规则，不落库
//   ② SQLite 事务：事务内最终幂等裁决 → 写事件 → 读本隔离范围事件 →
//      Core 重投影 → 写本隔离范围投影
//   ③ 只有 ② 整体成功，才允许向 UI 返回「可展示答案」
//
// 隔离范围：learner_id + item_id + item_version + sandbox
// 投影与事件严格同范围，不允许跨学习者/跨版本/跨 sandbox 串用。
import 'dart:convert';

import '../../db/qixue_backup.dart';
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
    this.answerIndex = -1,
    this.answerIndices = const [],
  });

  final String system;
  final int optionCount;

  /// 单选：唯一正确答案索引
  final int answerIndex;

  /// 多选：完整正确答案索引集合。非空时 Core 走多选完整集合比对。
  ///
  /// 判据：与标准答案集合**完全相等**才算对（少选/多选/越界均判错）。
  /// 提交端拼接顺序不影响结果（Core 内部排序去重后比较）。
  final List<int> answerIndices;

  bool get isMulti => answerIndices.isNotEmpty;

  Map<String, dynamic> toJson() => {
        'system': system,
        'option_count': optionCount,
        'answer_index': answerIndex,
        'answer_indices': answerIndices,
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
    this.currentDueAtMs,
    this.currentReviewReason,
    this.draft,
  });

  /// committed | duplicate | conflict | rejected | persist_failed | core_unavailable
  final String status;

  /// 只有 true 才允许 UI 展示答案与反馈
  final bool allowFeedback;

  final String? eventId;
  final String? payloadHash;
  final String? message;

  /// 本次事件（或 duplicate 时的原始事件）的可信判分
  final bool? correct;

  /// 该事件发生时的任务状态（原始反馈）
  final int? dueAtMs;
  final String? reviewReason;

  /// 当前最新任务状态（可能与原始不同，例如后续事件已重排）
  final int? currentDueAtMs;
  final String? currentReviewReason;

  /// 失败时保留的草稿，供用户重试（不落库、不产生证据）
  final Map<String, dynamic>? draft;

  bool get isSuccess => allowFeedback;
}

/// 事务内中止信号（携带最终状态，避免误报 persist_failed）
class _AbortTx implements Exception {
  _AbortTx(this.reason);
  final String reason;
}

/// verdict 合法性校验结果
class _VerdictCheck {
  const _VerdictCheck(this.valid, [this.reason]);
  final bool valid;
  final String? reason;
}

class QixueAnswerFlow {
  QixueAnswerFlow({required this.store, QixueCore? bridge}) : _bridge = bridge;

  final QixueStore store;
  final QixueCore? _bridge;

  QixueCore? get bridge => _bridge;

  static const _knownOutcomes = {
    'COMMITTED',
    'DUPLICATE',
    'CONFLICT',
    'REJECTED',
  };

  /// 完整校验 Core verdict：ok / outcome / eventId / payloadHash 及组合语义
  _VerdictCheck _checkVerdict(QixueVerdict v, String expectedEventId) {
    if (!_knownOutcomes.contains(v.outcome)) {
      return _VerdictCheck(false, '未知 outcome：${v.outcome}');
    }
    if (v.eventId.isEmpty || v.eventId != expectedEventId) {
      return _VerdictCheck(false, 'eventId 不匹配：返回「${v.eventId}」，期望「$expectedEventId」');
    }
    switch (v.outcome) {
      case 'COMMITTED':
      case 'DUPLICATE':
        if (!v.ok) return const _VerdictCheck(false, 'ok=false 与 outcome 矛盾');
        final h = v.payloadHash;
        if (h == null || h.isEmpty) {
          return const _VerdictCheck(false, '缺少 payloadHash');
        }
        return const _VerdictCheck(true);
      case 'CONFLICT':
        // CONFLICT 必须阻断，不允许继续写入
        return const _VerdictCheck(true);
      case 'REJECTED':
        return const _VerdictCheck(true);
      default:
        return _VerdictCheck(false, '未处理的 outcome：${v.outcome}');
    }
  }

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
    final scope = QixueScope(
      learnerId: learnerId,
      itemId: itemId,
      itemVersion: itemVersion,
      sandbox: sandbox,
    );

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

    // ---------- ① Core 校验 ----------
    final b = _bridge;
    if (b == null) {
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

    final check = _checkVerdict(verdict, eid);
    if (!check.valid) {
      return SubmitOutcome(
        status: 'rejected',
        allowFeedback: false,
        eventId: eid,
        message: 'Core 返回不合法 verdict：${check.reason}',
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

    if (verdict.isConflict) {
      return SubmitOutcome(
        status: 'conflict',
        allowFeedback: false,
        eventId: eid,
        message: 'Core 判定同一 eventId 内容冲突，已拒绝覆盖',
        draft: draftSnapshot,
      );
    }

    // ---------- ② 事务：幂等裁决 → 写事件 → 重投影 ----------
    int? dueAtMs;
    String? reason;
    bool? correct;
    String? earlyStatus;
    int? currentDueAtMs;
    String? currentReviewReason;
    String? originalPayloadHash;

    try {
      await store.db.transaction((txn) async {
        // 事务内最终幂等裁决：比较完整规范化内容
        final same = await txn.query('qx_attempt',
            where: 'event_id = ?', whereArgs: [eid], limit: 1);

        // 最终幂等裁决以 SQLite 实际持久化的事件为准。
        // Core 报 DUPLICATE 但库中查无此事件 → 状态不一致，拒绝提交。
        if (same.isEmpty && verdict.isDuplicate) {
          throw _AbortTx('duplicate_without_record');
        }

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

          if (!identical) {
            throw _AbortTx('conflict');
          }

          // duplicate：必须恢复**该原始事件**的可信反馈
          final originalAt = row['occurred_at_ms'] as int;
          final originalScope = QixueScope(
            learnerId: row['learner_id'] as String,
            itemId: row['item_id'] as String,
            itemVersion: row['item_version'] as String,
            sandbox: (row['sandbox'] as int) == 1,
          );
          originalPayloadHash = row['payload_hash'] as String?;

          // 只取「原始事件及之前」的同范围事件，重建当时的状态
          final prefixRows = await txn.query(
            'qx_attempt',
            where: '${QixueScope.whereClause} AND '
                '(occurred_at_ms < ? OR (occurred_at_ms = ? AND event_id <= ?))',
            whereArgs: [...originalScope.args, originalAt, originalAt, eid],
            orderBy: 'occurred_at_ms ASC, event_id ASC',
          );

          final prefixProj = await b.project(
            index: [MapEntry(originalScope.itemId, questionKey.toJson())],
            events: _toCoreEvents(prefixRows),
          );
          if (prefixProj['ok'] != true) {
            throw StateError('原始投影失败：${prefixProj['error']}');
          }
          final prefixEval = (prefixProj['evaluated'] as List?) ?? const [];
          final mine = prefixEval.cast<Map<String, dynamic>?>().firstWhere(
                (e) => e != null && e['event_id'] == eid,
                orElse: () => null,
              );
          if (mine == null) {
            throw StateError('原始投影未返回该事件判分');
          }
          correct = mine['correct'] as bool?;

          final prefixQueue = (prefixProj['queue'] as List?) ?? const [];
          final originalTask = prefixQueue.cast<Map<String, dynamic>?>().firstWhere(
                (t) => t != null && t['item_id'] == originalScope.itemId,
                orElse: () => null,
              );
          dueAtMs = originalTask?['due_at_ms'] as int?;
          reason = originalTask?['reason'] as String?;

          // 当前最新任务状态（可能与原始不同）
          final currentProj = await b.project(
            index: [MapEntry(originalScope.itemId, questionKey.toJson())],
            events: _toCoreEvents(await txn.query(
              'qx_attempt',
              where: QixueScope.whereClause,
              whereArgs: originalScope.args,
              orderBy: 'occurred_at_ms ASC, event_id ASC',
            )),
          );
          if (currentProj['ok'] == true) {
            final curQueue = (currentProj['queue'] as List?) ?? const [];
            final curTask = curQueue.cast<Map<String, dynamic>?>().firstWhere(
                  (t) => t != null && t['item_id'] == originalScope.itemId,
                  orElse: () => null,
                );
            currentDueAtMs = curTask?['due_at_ms'] as int?;
            currentReviewReason = curTask?['reason'] as String?;
          }

          earlyStatus = 'duplicate';
          return;
        }

        // 新事件：写入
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

        // 读本隔离范围内的全部事件
        final rows = await txn.query(
          'qx_attempt',
          where: QixueScope.whereClause,
          whereArgs: scope.args,
          orderBy: 'occurred_at_ms ASC, event_id ASC',
        );

        final proj = await b.project(
          index: [MapEntry(itemId, questionKey.toJson())],
          events: _toCoreEvents(rows),
        );
        if (proj['ok'] != true) {
          throw StateError('Rust 投影失败：${proj['error']}');
        }

        // 本次判分必须来自 evaluated 中本条事件
        final evaluated = (proj['evaluated'] as List?) ?? const [];
        final mine = evaluated.cast<Map<String, dynamic>?>().firstWhere(
              (e) => e != null && e['event_id'] == eid,
              orElse: () => null,
            );
        if (mine == null) {
          throw StateError('投影未返回本次事件的判分');
        }
        final c = mine['correct'];
        if (c is! bool) {
          throw StateError('evaluated.correct 非布尔值：$c');
        }
        correct = c;

        final queue = (proj['queue'] as List?) ?? const [];
        final task = queue.cast<Map<String, dynamic>?>().firstWhere(
              (t) => t != null && t['item_id'] == itemId,
              orElse: () => null,
            );
        dueAtMs = task?['due_at_ms'] as int?;
        reason = task?['reason'] as String?;
        String? retentionTaskId;
        int? retentionStage;
        // 确定答对：Core 把长期记忆保持排入 retention_queue（EXPERIMENT，3/7/14/30 天）。
        // 纠错链优先；无纠错任务时，用长期保持任务驱动到期调度。两条链对同题互斥。
        if (task == null) {
          final rq = (proj['retention_queue'] as List?) ?? const [];
          final rt = rq.cast<Map<String, dynamic>?>().firstWhere(
                (t) => t != null && t['item_id'] == itemId,
                orElse: () => null,
              );
          if (rt != null) {
            dueAtMs = (rt['due_at_ms'] as num?)?.toInt();
            reason = 'RETENTION';
            retentionTaskId = rt['task_id'] as String?;
            retentionStage = (rt['stage'] as num?)?.toInt();
          }
        }

        final wrongList = (proj['wrong'] as List?) ?? const [];
        await store.upsertProjection(txn, {
          'learner_id': learnerId,
          'item_id': itemId,
          'item_version': itemVersion,
          'sandbox': sandbox ? 1 : 0,
          'due_at_ms': dueAtMs,
          'reason': reason,
          'trigger_id': retentionTaskId ?? task?['trigger_id'],
          'mistakes': wrongList.where((w) => w['item_id'] == itemId).length,
          'updated_at_ms': DateTime.now().millisecondsSinceEpoch,
        });
        // 长期保持阶段与算法版本留痕（列存在才写，兼容旧 schema）。
        if (retentionStage != null) {
          await store.setMeta(txn, qixueRetentionStageMetaKey(itemId), retentionStage.toString());
          await store.setMeta(txn, qixueRetentionAlgoMetaKey(), 'retention-template-v1');
        }
        await store.setMeta(txn, 'last_event_id', eid);
        // 判分键随事件一并归档：恢复后可仅凭 qx_attempt + Core 重算派生调度。
        await store.setMeta(
          txn,
          qixueQuestionKeyMetaKey(itemId, itemVersion),
          jsonEncode(questionKey.toJson()),
        );
      });
    } on _AbortTx catch (e) {
      if (e.reason == 'conflict') {
        return SubmitOutcome(
          status: 'conflict',
          allowFeedback: false,
          eventId: eid,
          message: '同一 eventId 的作答内容不一致，已拒绝覆盖',
          draft: draftSnapshot,
        );
      }
      if (e.reason == 'duplicate_without_record') {
        return SubmitOutcome(
          status: 'rejected',
          allowFeedback: false,
          eventId: eid,
          message: 'Core 判定重复但本地无该事件记录，状态不一致，已拒绝提交',
          draft: draftSnapshot,
        );
      }
      return SubmitOutcome(
        status: 'rejected',
        allowFeedback: false,
        eventId: eid,
        message: '事务中止：${e.reason}',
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

    // ---------- ③ 只有到这里才允许反馈 ----------
    if (earlyStatus == 'duplicate') {
      return SubmitOutcome(
        status: 'duplicate',
        allowFeedback: true,
        eventId: eid,
        payloadHash: originalPayloadHash,
        message: '重复提交，已恢复原始反馈',
        correct: correct,
        dueAtMs: dueAtMs,
        reviewReason: reason,
        currentDueAtMs: currentDueAtMs,
        currentReviewReason: currentReviewReason,
      );
    }

    return SubmitOutcome(
      status: 'committed',
      allowFeedback: true,
      eventId: eid,
      payloadHash: verdict.payloadHash,
      correct: correct,
      dueAtMs: dueAtMs,
      reviewReason: reason,
      currentDueAtMs: dueAtMs,
      currentReviewReason: reason,
    );
  }

  static List<Map<String, dynamic>> _toCoreEvents(List<Map<String, Object?>> rows) =>
      rows
          .map((r) => {
                'id': r['event_id'],
                'task_id': r['task_id'],
                'item_id': r['item_id'],
                'response': r['response'],
                'confidence': r['confidence'],
                'at_ms': r['occurred_at_ms'],
              })
          .toList();

  static String _makeEventId(String learner, String item, int at) =>
      'qx-$learner-$item-$at';
}

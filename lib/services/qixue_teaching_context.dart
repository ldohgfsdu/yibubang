// 奇学个性化教学 · 只读上下文派生
//
// 只做一件事：从 Core 的权威事件流里**只读**派生教学信号。
//
// 硬约束：
//   1 只读：不写 qx_attempt / qx_projection，不改判分与调度
//   2 严格隔离：只取 learner_id + item_id + item_version + sandbox 四元组内的事件
//   3 判分只认 Core：历史事件的 correct 一律来自 QixueCore.project 的 evaluated，
//      Dart 侧不自行判分
//   4 有效事件 = Core 投影 evaluated 中出现的事件（未通过 Core 校验的事件不算）
//   5 近期窗口：30 天内、最近 10 条有效事件
import '../core/qixue/qixue_answer_flow.dart';
import '../core/qixue/qixue_bridge.dart';
import '../core/qixue/qixue_store.dart';
import 'qixue_teaching_models.dart';

/// Core 不可用或投影失败时抛出；调用方必须放弃个性化诊断，不得降级猜测
class TeachingContextUnavailable implements Exception {
  TeachingContextUnavailable(this.message);
  final String message;
  @override
  String toString() => 'TeachingContextUnavailable: $message';
}

class QixueTeachingContext {
  const QixueTeachingContext._();

  /// 近期回溯最多取 10 条有效事件
  static const int maxRecentEvents = 10;

  /// 近期窗口：30 天
  static const int windowDays = 30;
  static const int windowMs = windowDays * 24 * 60 * 60 * 1000;

  static const String reviewTaskPrefix = 'review:v1:';

  /// 派生教学信号。
  ///
  /// [failedValidations] 由教学记录提供（教学后有效验证失败次数）。
  /// 返回的信号永远带 `hasEvaluation`，无判分时由路由层拦截。
  static Future<TeachingSignal> derive({
    required QixueStore store,
    required QixueCore core,
    required QixueScope scope,
    required QuestionKeyDto questionKey,
    required String currentEventId,
    required int nowMs,
    int failedValidations = 0,
  }) async {
    // ① 只读取本隔离范围的事件（升序）
    final rows = await store.attemptsInScope(scope);
    final events = <Map<String, dynamic>>[
      for (final r in rows)
        {
          'id': r['event_id'],
          'task_id': r['task_id'],
          'item_id': r['item_id'],
          'response': r['response'],
          'confidence': r['confidence'],
          'at_ms': r['occurred_at_ms'],
        },
    ];

    // ② 只读调用 Core 投影，取得每条事件的权威判分
    Map<String, dynamic> projection;
    try {
      projection = await core.project(
        index: [MapEntry(scope.itemId, questionKey.toJson())],
        events: events,
      );
    } catch (e) {
      throw TeachingContextUnavailable('Core 投影失败：$e');
    }

    final evaluatedRaw = projection['evaluated'];
    final evaluated = <Map<String, dynamic>>[
      if (evaluatedRaw is List)
        for (final e in evaluatedRaw)
          if (e is Map) e.map((k, v) => MapEntry(k.toString(), v)),
    ];
    final correctByEvent = <String, bool>{
      for (final e in evaluated)
        if (e['event_id'] is String && e['correct'] is bool)
          e['event_id'] as String: e['correct'] as bool,
    };

    // ③ 本次事件必须被 Core 接受，否则不做任何个性化推断
    final currentCorrect = correctByEvent[currentEventId];
    if (currentCorrect == null) {
      return TeachingSignal(
        hasEvaluation: false,
        correct: false,
        confidence: Confidence.unknown,
        isReview: false,
        failedValidations: failedValidations,
      );
    }

    Map<String, Object?>? currentRow;
    for (final r in rows) {
      if (r['event_id'] == currentEventId) {
        currentRow = r;
        break;
      }
    }
    final taskId = (currentRow?['task_id'] as String?) ?? 'practice';
    final confidence = Confidence.normalize(currentRow?['confidence'] as String?);

    // ④ 有效事件 + 30 天窗口 + 最近 10 条
    final windowStart = nowMs - windowMs;
    final valid = <Map<String, Object?>>[
      for (final r in rows)
        if (correctByEvent.containsKey(r['event_id']) &&
            ((r['occurred_at_ms'] as int?) ?? 0) >= windowStart)
          r,
    ];
    final recent = valid.length <= maxRecentEvents
        ? valid
        : valid.sublist(valid.length - maxRecentEvents);

    // ⑤ 近期连续错误（从最新一条往回数，遇到正确即停）
    var streak = 0;
    for (var i = recent.length - 1; i >= 0; i--) {
      final id = recent[i]['event_id'] as String;
      if (correctByEvent[id] == false) {
        streak++;
      } else {
        break;
      }
    }

    // ⑥ 距最近一次错误的天数（窗口内）
    int? daysSinceLastWrong;
    for (var i = recent.length - 1; i >= 0; i--) {
      final id = recent[i]['event_id'] as String;
      if (correctByEvent[id] == false) {
        final at = (recent[i]['occurred_at_ms'] as int?) ?? nowMs;
        daysSinceLastWrong = ((nowMs - at) / (24 * 60 * 60 * 1000)).floor();
        break;
      }
    }

    // ⑦ 累计错误：取 Core 投影的 wrong 列表（辅助信息，不参与定档）
    var mistakes = 0;
    final wrongRaw = projection['wrong'];
    if (wrongRaw is List) {
      for (final w in wrongRaw) {
        if (w is Map && w['item_id'] == scope.itemId) {
          mistakes = (w['mistakes'] as num?)?.toInt() ?? 0;
          break;
        }
      }
    }

    return TeachingSignal(
      hasEvaluation: true,
      correct: currentCorrect,
      confidence: confidence,
      isReview: taskId.startsWith(reviewTaskPrefix),
      recentWrongStreak: streak,
      mistakes: mistakes,
      daysSinceLastWrong: daysSinceLastWrong,
      failedValidations: failedValidations,
    );
  }
}

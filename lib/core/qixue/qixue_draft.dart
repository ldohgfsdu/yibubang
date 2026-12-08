// 奇学作答草稿（G0.4）
//
// 题目页与复习页共用同一份草稿实现，避免两套同构逻辑漂移。
//
// 规则：
//   1 首次提交前冻结，重试复用同一对象
//   2 重试不得改变任何原始字段（eventId / response / confidence / occurredAtMs）
//   3 成功后丢弃，允许下一题重新冻结
class QixueDraft {
  QixueDraft({
    required this.eventId,
    required this.learnerId,
    required this.itemId,
    required this.itemVersion,
    required this.taskId,
    required this.response,
    required this.confidence,
    required this.occurredAtMs,
    required this.sandbox,
  });

  final String eventId;
  final String learnerId;
  final String itemId;
  final String itemVersion;
  final String taskId;

  /// 作答编码：单选单 key；多选选中 key 升序拼接
  final String response;

  /// 首次提交时的自信度；重试不得改变
  final String confidence;

  /// 首次提交时的时间戳；重试不得改变
  final int occurredAtMs;

  final bool sandbox;

  /// 冻结一份草稿。时间与 eventId 在此时确定，之后不可变。
  factory QixueDraft.freeze({
    required String learnerId,
    required String itemId,
    required String itemVersion,
    required String taskId,
    required String response,
    required String confidence,
    required bool sandbox,
    int? nowMs,
  }) {
    final at = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    return QixueDraft(
      eventId: 'qx-$learnerId-$itemId-$at',
      learnerId: learnerId,
      itemId: itemId,
      itemVersion: itemVersion,
      taskId: taskId,
      response: response,
      confidence: confidence,
      occurredAtMs: at,
      sandbox: sandbox,
    );
  }

  Map<String, dynamic> toJson() => {
        'event_id': eventId,
        'learner_id': learnerId,
        'item_id': itemId,
        'item_version': itemVersion,
        'task_id': taskId,
        'response': response,
        'confidence': confidence,
        'occurred_at_ms': occurredAtMs,
        'sandbox': sandbox,
      };
}

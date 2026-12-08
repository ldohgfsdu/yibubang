// 奇学到期任务查询（G0.4 · B02）
//
// 从 qixue.db 读到期任务，供每日计划/复习入口使用。
// 只读查询，不写库、不改调度；调度由 Core 在作答时产出。
import 'qixue_store.dart';

class QixueDueTask {
  const QixueDueTask({
    required this.learnerId,
    required this.itemId,
    required this.itemVersion,
    required this.sandbox,
    required this.triggerId,
    required this.dueAtMs,
    required this.reason,
    required this.mistakes,
  });

  final String learnerId;
  final String itemId;
  final String itemVersion;
  final bool sandbox;
  final String triggerId;
  final int dueAtMs;
  final String? reason;
  final int mistakes;

  /// Core 的复习任务 ID
  String get taskId => 'review:v1:$triggerId';

  bool isDueAt(int nowMs) => dueAtMs <= nowMs;
}

class QixueTaskRepository {
  QixueTaskRepository(this.store);

  final QixueStore store;

  /// 取某学习者的全部任务（按到期时间升序）
  Future<List<QixueDueTask>> tasksOf(String learnerId,
      {bool sandbox = true}) async {
    final rows = await store.db.query(
      'qx_projection',
      where: 'learner_id = ? AND sandbox = ? AND due_at_ms IS NOT NULL',
      whereArgs: [learnerId, sandbox ? 1 : 0],
      orderBy: 'due_at_ms ASC',
    );
    return rows.map(_toTask).toList();
  }

  /// 取某学习者「已到期」的任务
  Future<List<QixueDueTask>> dueTasks(String learnerId,
      {int? nowMs, bool sandbox = true}) async {
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final all = await tasksOf(learnerId, sandbox: sandbox);
    return all.where((t) => t.isDueAt(now)).toList();
  }

  /// 取某题的当前任务（不论是否到期）
  Future<QixueDueTask?> taskOf(
    String learnerId,
    String itemId,
    String itemVersion, {
    bool sandbox = true,
  }) async {
    final row = await store.findProjection(QixueScope(
      learnerId: learnerId,
      itemId: itemId,
      itemVersion: itemVersion,
      sandbox: sandbox,
    ));
    if (row == null || row['due_at_ms'] == null) return null;
    return _toTask(row);
  }

  /// 统计到期数量（供计划页展示）
  Future<int> dueCount(String learnerId, {int? nowMs, bool sandbox = true}) async {
    final list = await dueTasks(learnerId, nowMs: nowMs, sandbox: sandbox);
    return list.length;
  }

  /// 未来 N 天到期分布（供计划页 7 天预测卡）
  ///
  /// key 与上游 `SpacedReviewRepository.getDueForecast` 保持一致：
  /// 本地时区的 `yyyy-MM-dd`。奇学模式下计划页必须用本方法，
  /// 否则预测恒为 0，与到期队列不同源。
  Future<Map<String, int>> dueForecast(
    String learnerId, {
    int days = 7,
    DateTime? now,
    bool sandbox = true,
  }) async {
    final base = (now ?? DateTime.now()).toLocal();
    final all = await tasksOf(learnerId, sandbox: sandbox);

    String keyOf(DateTime d) =>
        '${d.year.toString().padLeft(4, '0')}-'
        '${d.month.toString().padLeft(2, '0')}-'
        '${d.day.toString().padLeft(2, '0')}';

    final result = <String, int>{};
    for (int i = 0; i < days; i++) {
      result[keyOf(DateTime(base.year, base.month, base.day + i))] = 0;
    }
    for (final t in all) {
      final k = keyOf(DateTime.fromMillisecondsSinceEpoch(t.dueAtMs).toLocal());
      if (result.containsKey(k)) {
        result[k] = result[k]! + 1;
      }
    }
    return result;
  }

  QixueDueTask _toTask(Map<String, Object?> r) => QixueDueTask(
        learnerId: r['learner_id'] as String,
        itemId: r['item_id'] as String,
        itemVersion: r['item_version'] as String,
        sandbox: (r['sandbox'] as int? ?? 1) == 1,
        triggerId: (r['trigger_id'] as String?) ?? '',
        dueAtMs: (r['due_at_ms'] as int?) ?? 0,
        reason: r['reason'] as String?,
        mistakes: (r['mistakes'] as int?) ?? 0,
      );
}

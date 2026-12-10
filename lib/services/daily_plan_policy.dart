// 奇学正式备考 WP4 · 每日任务与统计补齐的纯口径层。
//
// 设计约束（裁决逐项）：
//   1 高频优先新题：按题库真实依据排序（真题复现次数 high_frequency、year、试卷位置），
//     0/空视为「无证据=未知」，排在有证据题后面，不虚构高频。
//   2 到期/逾期：逾期单独计数并优先处理，未完成任务保留（断点恢复）。
//   3 综合训练：跨章节跨学科，区分首做/原题复测/综合作答。
//   4 45/35/20 时间预算可调整；无到期复习时复习预算释放给新题；积压提高复习优先级
//     但设新题下限，不长期挤占新题。
//   5 未来 7/14/30 天复习负载简化估算。
//   6 今日已完成/待完成；7 当前题库与学习目标。
//   9 题库覆盖率：首学/合格题与存疑题单列。
//  10 首做正确率与复测正确率独立统计（Core: PRACTICE_TASK / review:v1: / counted）。
//  11 蒙对/模糊/高自信错误统计（ReviewReason{Wrong,Uncertain,Guess} + confidence）。
//  12 存疑题隔离：filter_type='doubtful' 不进新题池、不进权威判分；题库保留供阅读。
//
// 本文件只依赖 dart:core，不依赖 Flutter / sqflite，便于 flutter test 直接覆盖。
library;

import 'dart:math' as math;

/// Core 的任务类型常量（与 Rust `study-core` 的 PRACTICE_TASK /
/// REVIEW_TASK_PREFIX 对齐）。上层据此区分首做、原题复测、综合作答。
class PracticeTaskKind {
  static const String practice = 'practice';
  static const String reviewPrefix = 'review:v1:';
  static const String dispute = 'practice:doubt';

  static bool isReview(String taskId) => taskId.startsWith(reviewPrefix);
  static bool isPractice(String taskId) => taskId == practice;
  static bool isDispute(String taskId) => taskId == dispute;
}

/// 一次作答的归属：首做 / 原题复测 / 综合作答。
enum AttemptPhase { firstAttempt, originalRetest, comprehensive }

AttemptPhase classifyAttemptPhase(
  String taskId, {
  bool crossScope = false,
}) {
  if (crossScope) return AttemptPhase.comprehensive;
  if (PracticeTaskKind.isReview(taskId)) return AttemptPhase.originalRetest;
  return AttemptPhase.firstAttempt;
}

/// ---------- 1. 高频排序 ----------

/// 从 high_frequency 文本中解析「真题复现次数」；无数字/<=0 视为无证据(0)。
int parseRepeatCount(String? raw) {
  if (raw == null) return 0;
  final match = RegExp(r'\d+').firstMatch(raw);
  if (match == null) return 0;
  // 还原文本语义：前缀为 '-' 的负数（如 -2）视为无证据，不计次数。
  if (match.start > 0 && raw[match.start - 1] == '-') return 0;
  final value = int.tryParse(match.group(0) ?? '') ?? 0;
  return value < 0 ? 0 : value;
}

int parseYear(String? raw) => int.tryParse((raw ?? '').trim()) ?? 0;

/// 试卷位置（sort/number）升序；无法解析时排到末尾，不打乱相对顺序。
int parsePosition(String? raw) {
  final value = int.tryParse((raw ?? '').trim());
  return value ?? 0x3fffffff;
}

class NewQuestionEvidence {
  final String id;
  final int repeatCount;
  final int year;
  final int position;
  final bool doubtful;

  const NewQuestionEvidence({
    required this.id,
    this.repeatCount = 0,
    this.year = 0,
    this.position = 0x3fffffff,
    this.doubtful = false,
  });

  bool get hasEvidence => repeatCount > 0;
}

/// 排序：有真题证据(count>0)在前且次数降序 → year 降序 → 试卷位置升序 → id 升序。
/// 无证据题高频=未知，落在本组末尾，不虚构。稳定 id 兜底杜绝随机 shuffle。
List<String> orderNewQuestionsByEvidence(
  Iterable<String> ids,
  Map<String, NewQuestionEvidence> evidence,
) {
  final ranked = List<String>.from(ids);
  ranked.sort((a, b) {
    final ea = evidence[a];
    final eb = evidence[b];
    final ha = ea?.hasEvidence ?? false;
    final hb = eb?.hasEvidence ?? false;
    if (ha != hb) return ha ? -1 : 1;
    if (ha && ea != null && eb != null && ea.repeatCount != eb.repeatCount) {
      return eb.repeatCount.compareTo(ea.repeatCount);
    }
    final ya = ea?.year ?? 0;
    final yb = eb?.year ?? 0;
    if (ya != yb) return yb.compareTo(ya);
    final pa = ea?.position ?? parsePosition(null);
    final pb = eb?.position ?? parsePosition(null);
    if (pa != pb) return pa.compareTo(pb);
    return a.compareTo(b);
  });
  return ranked;
}

/// ---------- 2. 到期 / 逾期 ----------

class DueCandidate {
  final String id;
  final int dueAtMs;

  const DueCandidate({required this.id, required this.dueAtMs});

  bool isOverdueAt(DateTime now) =>
      dueAtMs < DateTime(now.year, now.month, now.day).millisecondsSinceEpoch;
}

class DueBuckets {
  final List<DueCandidate> overdue;
  final List<DueCandidate> dueToday;

  const DueBuckets({required this.overdue, required this.dueToday});

  int get overdueCount => overdue.length;
  int get dueTodayCount => dueToday.length;
  int get totalDue => overdue.length + dueToday.length;

  /// 逾期优先：逾期按到期时间升序在前，今日到期随后。
  List<DueCandidate> get prioritized {
    final a = List<DueCandidate>.from(overdue)
      ..sort((x, y) => x.dueAtMs.compareTo(y.dueAtMs));
    final b = List<DueCandidate>.from(dueToday)
      ..sort((x, y) => x.dueAtMs.compareTo(y.dueAtMs));
    return [...a, ...b];
  }
}

DueBuckets splitDueBuckets(Iterable<DueCandidate> items, DateTime now) {
  final overdue = <DueCandidate>[];
  final dueToday = <DueCandidate>[];
  for (final item in items) {
    if (item.isOverdueAt(now)) {
      overdue.add(item);
    } else {
      dueToday.add(item);
    }
  }
  return DueBuckets(overdue: overdue, dueToday: dueToday);
}

/// 断点恢复：用今日已完成 id 集合从待办中剔除，保留所有未完成项。
List<String> resumePending(
  Iterable<String> pendingIds,
  Iterable<String> completedIds,
) {
  final done = completedIds.toSet();
  return pendingIds.where((id) => !done.contains(id)).toList();
}

/// ---------- 3. 综合训练（跨章节跨学科扩散） ----------

/// 轮转取题：按章节键 round-robin，保证同一批次尽量跨章节/跨学科。
List<String> spreadAcrossSections(
  Iterable<String> ids, {
  required Map<String, String> sectionOf,
}) {
  final buckets = <String, List<String>>{};
  for (final id in ids) {
    final key = sectionOf[id] ?? '_unknown_';
    buckets.putIfAbsent(key, () => <String>[]).add(id);
  }
  if (buckets.isEmpty) return <String>[];
  final keys = buckets.keys.toList()..sort();
  final result = <String>[];
  var added = true;
  while (added) {
    added = false;
    for (final key in keys) {
      final list = buckets[key]!;
      if (list.isNotEmpty) {
        result.add(list.removeAt(0));
        added = true;
      }
    }
  }
  return result;
}

/// ---------- 4. 时间预算 45/35/20 ----------

class DailyTimeBudget {
  final int newMinutes;
  final int reviewMinutes;
  final int comprehensiveMinutes;

  const DailyTimeBudget({
    this.newMinutes = 45,
    this.reviewMinutes = 35,
    this.comprehensiveMinutes = 20,
  });

  static const DailyTimeBudget defaults = DailyTimeBudget();

  DailyTimeBudget copyWith({
    int? newMinutes,
    int? reviewMinutes,
    int? comprehensiveMinutes,
  }) {
    return DailyTimeBudget(
      newMinutes: newMinutes ?? this.newMinutes,
      reviewMinutes: reviewMinutes ?? this.reviewMinutes,
      comprehensiveMinutes:
          comprehensiveMinutes ?? this.comprehensiveMinutes,
    );
  }

  Map<String, dynamic> toMap() => {
        'new': newMinutes,
        'review': reviewMinutes,
        'comprehensive': comprehensiveMinutes,
      };

  factory DailyTimeBudget.fromMap(Map<dynamic, dynamic> map) {
    int read(String key, int fallback) {
      final v = map[key];
      if (v is int) return v < 0 ? 0 : v;
      if (v is num) return v < 0 ? 0 : v.toInt();
      return fallback;
    }

    return DailyTimeBudget(
      newMinutes: read('new', 45),
      reviewMinutes: read('review', 35),
      comprehensiveMinutes: read('comprehensive', 20),
    );
  }
}

class BudgetAllocation {
  final int newUnits;
  final int reviewUnits;
  final int comprehensiveUnits;
  final bool releasedReviewToNew;
  final bool backlogBoosted;

  const BudgetAllocation({
    required this.newUnits,
    required this.reviewUnits,
    required this.comprehensiveUnits,
    required this.releasedReviewToNew,
    required this.backlogBoosted,
  });

  int get total => newUnits + reviewUnits + comprehensiveUnits;
}

/// 预算重分配：
///   无到期复习（due==0 且 backlog==0）→ 复习预算全部释放给新题；
///   有积压（backlog>0）→ 复习优先级提高，但新题保留 [newFloor] 下限，
///     避免长期挤占新题；综合训练预算恒定。
BudgetAllocation reallocateBudget(
  DailyTimeBudget budget, {
  required int dueCount,
  required int backlogCount,
  int newFloor = 15,
  int backlogBoostCap = 20,
}) {
  final due = math.max(0, dueCount);
  final backlog = math.max(0, backlogCount);
  final baseNew = math.max(0, budget.newMinutes);
  final baseReview = math.max(0, budget.reviewMinutes);
  final comp = math.max(0, budget.comprehensiveMinutes);

  if (due == 0 && backlog == 0) {
    return BudgetAllocation(
      newUnits: baseNew + baseReview,
      reviewUnits: 0,
      comprehensiveUnits: comp,
      releasedReviewToNew: true,
      backlogBoosted: false,
    );
  }

  var newUnits = baseNew;
  var reviewUnits = baseReview;
  var boosted = false;
  if (backlog > 0) {
    final boost = math.min(backlog, backlogBoostCap);
    final room = math.max(0, baseNew - math.min(newFloor, baseNew));
    final actualBoost = math.min(boost, room).toInt();
    if (actualBoost > 0) {
      reviewUnits += actualBoost;
      newUnits -= actualBoost;
      boosted = true;
    }
  }
  return BudgetAllocation(
    newUnits: newUnits,
    reviewUnits: reviewUnits,
    comprehensiveUnits: comp,
    releasedReviewToNew: false,
    backlogBoosted: boosted,
  );
}

/// ---------- 9. 题库覆盖率 ----------

class CoverageStats {
  final int total;
  final int firstStudied;
  final int qualified;
  final int doubtful;

  const CoverageStats({
    required this.total,
    required this.firstStudied,
    required this.qualified,
    required this.doubtful,
  });

  double get coverageRate => total == 0 ? 0 : firstStudied / total;
  double get qualifiedRate => total == 0 ? 0 : qualified / total;
}

CoverageStats computeCoverage({
  required int total,
  required int firstStudied,
  required int qualified,
  required int doubtful,
}) {
  final t = math.max(0, total);
  int clampValue(int v) => v < 0 ? 0 : (v > t ? t : v);
  return CoverageStats(
    total: t,
    firstStudied: clampValue(firstStudied),
    qualified: clampValue(qualified),
    doubtful: clampValue(doubtful),
  );
}

/// ---------- 10/11. 首做 vs 复测口径、蒙对/模糊/高自信错误 ----------

class AttemptRecord {
  final String taskId;
  final bool counted;
  final bool correct;
  final String confidence;
  final String? reason;

  const AttemptRecord({
    required this.taskId,
    required this.counted,
    required this.correct,
    required this.confidence,
    this.reason,
  });

  bool get isReview => PracticeTaskKind.isReview(taskId);
  bool get isDisputed =>
      PracticeTaskKind.isDispute(taskId) || taskId == 'doubtful';
}

class ReviewReasonCode {
  static const String wrong = 'WRONG';
  static const String uncertain = 'UNCERTAIN';
  static const String guess = 'GUESS';
}

/// 依 Rust `ReviewReason::from(correct, confidence)` 推导原因；只做口径标注。
String reviewReasonFor({
  required bool correct,
  required String confidence,
  String? explicit,
}) {
  if (explicit != null && explicit.isNotEmpty) return explicit;
  if (!correct) return ReviewReasonCode.wrong;
  if (confidence == 'uncertain') return ReviewReasonCode.uncertain;
  if (confidence == 'guess') return ReviewReasonCode.guess;
  return '';
}

class AccuracyBreakdown {
  final int firstAttemptAnswered;
  final int firstAttemptCorrect;
  final int retestAnswered;
  final int retestCorrect;
  final int guessCount;
  final int uncertainCount;
  final int highConfidenceErrorCount;
  final int disputedCount;

  const AccuracyBreakdown({
    this.firstAttemptAnswered = 0,
    this.firstAttemptCorrect = 0,
    this.retestAnswered = 0,
    this.retestCorrect = 0,
    this.guessCount = 0,
    this.uncertainCount = 0,
    this.highConfidenceErrorCount = 0,
    this.disputedCount = 0,
  });

  /// 首做正确率：只统计 counted 且非 disputed 的首次 practice。
  double get firstAttemptAccuracy => firstAttemptAnswered == 0
      ? 0
      : firstAttemptCorrect / firstAttemptAnswered;

  /// 复测正确率：review:v1: 事件（Core counted=false，但仍是独立复测口径）。
  double get retestAccuracy =>
      retestAnswered == 0 ? 0 : retestCorrect / retestAnswered;
}

/// 汇总口径：
///   - disputed / doubtful 事件完全不进权威判分与掌握评价（仅单列 disputedCount）；
///   - 首做正确率只看 counted 的首次 practice；
///   - 复测正确率看 review:v1:；
///   - 蒙对=guess、模糊=uncertain、高自信错误=!correct 且 certain。
AccuracyBreakdown computeAccuracyBreakdown(Iterable<AttemptRecord> records) {
  int fa = 0, fc = 0, ra = 0, rc = 0;
  int guess = 0, uncertain = 0, hce = 0, disputed = 0;
  for (final r in records) {
    if (r.isDisputed) {
      disputed++;
      continue;
    }
    final reason = reviewReasonFor(
      correct: r.correct,
      confidence: r.confidence,
      explicit: r.reason,
    );
    if (reason == ReviewReasonCode.guess) guess++;
    if (reason == ReviewReasonCode.uncertain) uncertain++;
    if (!r.correct && r.confidence == 'certain') hce++;

    if (r.isReview) {
      ra++;
      if (r.correct) rc++;
    } else if (r.counted) {
      fa++;
      if (r.correct) fc++;
    }
  }
  return AccuracyBreakdown(
    firstAttemptAnswered: fa,
    firstAttemptCorrect: fc,
    retestAnswered: ra,
    retestCorrect: rc,
    guessCount: guess,
    uncertainCount: uncertain,
    highConfidenceErrorCount: hce,
    disputedCount: disputed,
  );
}

/// ---------- 12. 存疑题隔离 ----------

bool isDoubtfulFilter(String? filterType) =>
    (filterType ?? '').trim().toLowerCase() == 'doubtful';

/// 从新题池剔除存疑题；题库本身保留供直接阅读。
List<String> excludeDoubtful(
  Iterable<String> ids,
  Map<String, bool> doubtfulById,
) {
  return ids.where((id) => doubtfulById[id] != true).toList();
}

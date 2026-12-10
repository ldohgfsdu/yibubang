// WP4 每日任务与统计补齐：口径层单元测试。
// 覆盖裁决指定的 5 个必备点：高频排序、预算重分配、逾期计数、
// 首做 vs 复测口径、存疑排除；并补充断点恢复、覆盖率、蒙对/模糊/高自信错误。
import 'package:flutter_test/flutter_test.dart';
import 'package:yibubang/services/daily_plan_policy.dart';

void main() {
  group('WP4-1 高频优先新题排序', () {
    test('真题复现次数降序，year 与试卷位置仅作次级排序', () {
      final evidence = {
        'a': const NewQuestionEvidence(id: 'a', repeatCount: 2, year: 2020, position: 3),
        'b': const NewQuestionEvidence(id: 'b', repeatCount: 5, year: 2018, position: 9),
        'c': const NewQuestionEvidence(id: 'c', repeatCount: 5, year: 2021, position: 4),
        'd': const NewQuestionEvidence(id: 'd', repeatCount: 5, year: 2021, position: 2),
      };
      final result = orderNewQuestionsByEvidence(
        ['a', 'b', 'c', 'd'],
        evidence,
      );
      // 5 次在前：同次数先比 year 降序(c/d 2021)，再比位置升序(d=2 < c=4)
      expect(result, ['d', 'c', 'b', 'a']);
    });

    test('无证据(高=0/空)排在有证据之后，不虚构高频', () {
      final evidence = {
        'no1': const NewQuestionEvidence(id: 'no1'),
        'yes': const NewQuestionEvidence(id: 'yes', repeatCount: 1, year: 2019),
        'no2': const NewQuestionEvidence(id: 'no2', year: 2025),
      };
      final result = orderNewQuestionsByEvidence(
        ['no1', 'no2', 'yes'],
        evidence,
      );
      expect(result.first, 'yes');
      expect(result.sublist(1), containsAll(['no1', 'no2']));
      // 无证据组内部仍按 year 降序再 id 兜底，稳定不随机
      expect(result.sublist(1), ['no2', 'no1']);
    });

    test('high_frequency 文本解析：次数/无数字/负数', () {
      expect(parseRepeatCount('3'), 3);
      expect(parseRepeatCount('真题复现 7 次'), 7);
      expect(parseRepeatCount('0'), 0);
      expect(parseRepeatCount(''), 0);
      expect(parseRepeatCount(null), 0);
      expect(parseRepeatCount('-2'), 0);
      expect(parseRepeatCount('未知'), 0);
    });

    test('排序稳定：相同证据按 id 升序，多次调用结果一致', () {
      final evidence = {
        'z': const NewQuestionEvidence(id: 'z', repeatCount: 3),
        'a': const NewQuestionEvidence(id: 'a', repeatCount: 3),
      };
      final first = orderNewQuestionsByEvidence(['z', 'a'], evidence);
      final second = orderNewQuestionsByEvidence(['a', 'z'], evidence);
      expect(first, ['a', 'z']);
      expect(second, first);
    });
  });

  group('WP4-4 时间预算 45/35/20 与重分配', () {
    test('默认预算为 45/35/20 且可调', () {
      const b = DailyTimeBudget();
      expect(b.newMinutes, 45);
      expect(b.reviewMinutes, 35);
      expect(b.comprehensiveMinutes, 20);
      final adjusted = b.copyWith(newMinutes: 60, reviewMinutes: 25);
      expect(adjusted.newMinutes, 60);
      expect(adjusted.reviewMinutes, 25);
      expect(adjusted.comprehensiveMinutes, 20); // 未变
      expect(DailyTimeBudget.fromMap(adjusted.toMap()).newMinutes, 60);
    });

    test('无到期复习时复习预算全部释放给新题', () {
      final alloc = reallocateBudget(
        const DailyTimeBudget(),
        dueCount: 0,
        backlogCount: 0,
      );
      expect(alloc.releasedReviewToNew, isTrue);
      expect(alloc.newUnits, 45 + 35);
      expect(alloc.reviewUnits, 0);
      expect(alloc.comprehensiveUnits, 20);
      expect(alloc.total, 100);
    });

    test('有到期复习时保留复习预算', () {
      final alloc = reallocateBudget(
        const DailyTimeBudget(),
        dueCount: 10,
        backlogCount: 0,
      );
      expect(alloc.releasedReviewToNew, isFalse);
      expect(alloc.newUnits, 45);
      expect(alloc.reviewUnits, 35);
    });

    test('积压提高复习优先级但保留新题下限，不长期挤占', () {
      final alloc = reallocateBudget(
        const DailyTimeBudget(),
        dueCount: 40,
        backlogCount: 100,
        newFloor: 15,
        backlogBoostCap: 20,
      );
      expect(alloc.backlogBoosted, isTrue);
      expect(alloc.reviewUnits, 35 + 20); // 封顶 +20
      expect(alloc.newUnits, 45 - 20); // 仍保留 >= 15
      expect(alloc.newUnits, greaterThanOrEqualTo(15));
      expect(alloc.total, 100); // 总量守恒
    });

    test('新题预算本身低于下限时不再被挤压', () {
      final alloc = reallocateBudget(
        const DailyTimeBudget(newMinutes: 10),
        dueCount: 5,
        backlogCount: 99,
        newFloor: 15,
      );
      expect(alloc.newUnits, 10); // 未被借走
      expect(alloc.backlogBoosted, isFalse);
    });
  });

  group('WP4-2 到期/逾期计数与优先', () {
    final now = DateTime(2026, 11, 8, 12);

    test('逾期与今日到期分开计数', () {
      final today = DateTime(now.year, now.month, now.day).millisecondsSinceEpoch;
      final buckets = splitDueBuckets([
        const DueCandidate(id: 'over1', dueAtMs: 1),
        DueCandidate(id: 'over2', dueAtMs: today - 1),
        DueCandidate(id: 'today1', dueAtMs: today + 1000),
      ], now);
      expect(buckets.overdueCount, 2);
      expect(buckets.dueTodayCount, 1);
      expect(buckets.totalDue, 3);
    });

    test('逾期优先：按到期时间升序排在今日到期之前', () {
      final today = DateTime(now.year, now.month, now.day).millisecondsSinceEpoch;
      final buckets = splitDueBuckets([
        const DueCandidate(id: 'overLate', dueAtMs: 200),
        const DueCandidate(id: 'overEarly', dueAtMs: 100),
        DueCandidate(id: 'today', dueAtMs: today + 1),
      ], now);
      final prioritized = buckets.prioritized.map((e) => e.id).toList();
      expect(prioritized, ['overEarly', 'overLate', 'today']);
    });
  });

  group('WP4-8 断点恢复保留未完成任务', () {
    test('仅剔除今日已完成，未完成项全部保留', () {
      final pending = ['q1', 'q2', 'q3', 'q4'];
      final done = ['q2', 'q4'];
      expect(resumePending(pending, done), ['q1', 'q3']);
      expect(resumePending(pending, const []), pending);
    });
  });

  group('WP4-10/11 首做与复测独立口径 + 蒙对/模糊/高自信错误', () {
    test('首做正确率只用 counted 的首次 practice，复测独立统计', () {
      final stats = computeAccuracyBreakdown([
        // 首做：counted，2 对 1 错
        const AttemptRecord(taskId: 'practice', counted: true, correct: true, confidence: 'certain'),
        const AttemptRecord(taskId: 'practice', counted: true, correct: true, confidence: 'uncertain'),
        const AttemptRecord(taskId: 'practice', counted: true, correct: false, confidence: 'certain'),
        // 非 counted 的 practice（dispute 重做）不计入首做
        const AttemptRecord(taskId: 'practice', counted: false, correct: true, confidence: 'certain'),
        // 复测：counted=false 但独立统计，1 对 1 错
        const AttemptRecord(taskId: 'review:v1:e1', counted: false, correct: true, confidence: 'guess'),
        const AttemptRecord(taskId: 'review:v1:e2', counted: false, correct: false, confidence: 'certain'),
      ]);
      expect(stats.firstAttemptAnswered, 3);
      expect(stats.firstAttemptCorrect, 2);
      expect(stats.firstAttemptAccuracy, closeTo(2 / 3, 1e-9));
      expect(stats.retestAnswered, 2);
      expect(stats.retestCorrect, 1);
      expect(stats.retestAccuracy, 0.5);
    });

    test('蒙对/模糊/高自信错误分别计数', () {
      final stats = computeAccuracyBreakdown([
        const AttemptRecord(taskId: 'practice', counted: true, correct: true, confidence: 'guess'),
        const AttemptRecord(taskId: 'practice', counted: true, correct: true, confidence: 'uncertain'),
        const AttemptRecord(taskId: 'practice', counted: true, correct: false, confidence: 'certain'),
        const AttemptRecord(taskId: 'practice', counted: true, correct: true, confidence: 'certain'),
      ]);
      expect(stats.guessCount, 1);
      expect(stats.uncertainCount, 1);
      expect(stats.highConfidenceErrorCount, 1);
    });

    test('存疑/争议事件不进权威判分，仅单列', () {
      final stats = computeAccuracyBreakdown([
        const AttemptRecord(taskId: 'practice', counted: true, correct: true, confidence: 'certain'),
        const AttemptRecord(taskId: 'practice:doubt', counted: true, correct: true, confidence: 'guess'),
        const AttemptRecord(taskId: 'doubtful', counted: true, correct: false, confidence: 'certain'),
      ]);
      expect(stats.firstAttemptAnswered, 1);
      expect(stats.firstAttemptCorrect, 1);
      expect(stats.disputedCount, 2);
      expect(stats.guessCount, 0); // 存疑事件不贡献蒙对统计
      expect(stats.highConfidenceErrorCount, 0);
    });

    test('ReviewReason 与 Rust Core 口径一致', () {
      expect(reviewReasonFor(correct: false, confidence: 'certain'), ReviewReasonCode.wrong);
      expect(reviewReasonFor(correct: true, confidence: 'uncertain'), ReviewReasonCode.uncertain);
      expect(reviewReasonFor(correct: true, confidence: 'guess'), ReviewReasonCode.guess);
      expect(reviewReasonFor(correct: true, confidence: 'certain'), '');
      expect(reviewReasonFor(correct: false, confidence: 'guess', explicit: 'WRONG'), 'WRONG');
    });

    test('任务类型区分首做/原题复测/综合作答', () {
      expect(classifyAttemptPhase('practice'), AttemptPhase.firstAttempt);
      expect(classifyAttemptPhase('review:v1:abc'), AttemptPhase.originalRetest);
      expect(classifyAttemptPhase('practice', crossScope: true), AttemptPhase.comprehensive);
      expect(PracticeTaskKind.isReview('review:v1:x'), isTrue);
      expect(PracticeTaskKind.isPractice('practice'), isTrue);
    });
  });

  group('WP4-3 综合训练跨章节扩散', () {
    test('轮转取题保证跨章节交错', () {
      final result = spreadAcrossSections(
        ['a1', 'a2', 'a3', 'b1', 'b2'],
        sectionOf: {
          'a1': 'chapA', 'a2': 'chapA', 'a3': 'chapA',
          'b1': 'chapB', 'b2': 'chapB',
        },
      );
      expect(result, ['a1', 'b1', 'a2', 'b2', 'a3']);
    });
  });

  group('WP4-9 题库覆盖率', () {
    test('首学/合格/存疑单列且边界收敛', () {
      final c = computeCoverage(
        total: 100,
        firstStudied: 40,
        qualified: 25,
        doubtful: 5,
      );
      expect(c.coverageRate, 0.4);
      expect(c.qualifiedRate, 0.25);
      expect(c.doubtful, 5);

      final clamped = computeCoverage(
        total: 10,
        firstStudied: 99,
        qualified: -3,
        doubtful: 99,
      );
      expect(clamped.firstStudied, 10);
      expect(clamped.qualified, 0);
      expect(clamped.doubtful, 10);
    });
  });

  group('WP4-12 存疑题隔离', () {
    test('filter_type=doubtful 判定与排除', () {
      expect(isDoubtfulFilter('doubtful'), isTrue);
      expect(isDoubtfulFilter(' DOUBTFUL '), isTrue);
      expect(isDoubtfulFilter('normal'), isFalse);
      expect(isDoubtfulFilter(null), isFalse);

      final result = excludeDoubtful(
        ['q1', 'q2', 'q3'],
        {'q2': true},
      );
      expect(result, ['q1', 'q3']);
    });
  });
}

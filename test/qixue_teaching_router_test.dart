// 教学路由 v2 判据测试（纯函数，无 IO）
import 'package:flutter_test/flutter_test.dart';
import 'package:yibubang/core/qixue/qixue_answer_flow.dart';
import 'package:yibubang/services/qixue_teaching_models.dart';
import 'package:yibubang/services/qixue_teaching_router.dart';

TeachingSignal sig({
  bool hasEvaluation = true,
  bool correct = true,
  String confidence = Confidence.certain,
  bool isReview = false,
  int streak = 0,
  int mistakes = 0,
  int? daysSinceLastWrong,
  int failedValidations = 0,
}) =>
    TeachingSignal(
      hasEvaluation: hasEvaluation,
      correct: correct,
      confidence: confidence,
      isReview: isReview,
      recentWrongStreak: streak,
      mistakes: mistakes,
      daysSinceLastWrong: daysSinceLastWrong,
      failedValidations: failedValidations,
    );

void main() {
  group('无权威判分', () {
    test('R1 无判分 → notGraded，禁止个性化诊断', () {
      final plan = QixueTeachingRouter.route(
        sig(hasEvaluation: false, correct: false),
      );
      expect(plan.band, TeachingBand.notGraded);
      expect(plan.personalized, isFalse);
      expect(plan.suggestsTeaching, isFalse);
    });

    test('R2 无判分时不推断对错', () {
      final plan = QixueTeachingRouter.route(
        sig(hasEvaluation: false, correct: true, confidence: Confidence.certain),
      );
      expect(plan.band, TeachingBand.notGraded);
      expect(plan.highConfidenceError, isFalse);
    });
  });

  group('答对分支', () {
    test('R3 确定答对 → 不教学', () {
      final plan = QixueTeachingRouter.route(sig());
      expect(plan.band, TeachingBand.none);
      expect(plan.suggestsTeaching, isFalse);
      expect(plan.textbookCap, 0);
    });

    test('R4 答对 + unknown → 保持未知，不推断为确定', () {
      final plan = QixueTeachingRouter.route(
        sig(confidence: Confidence.unknown),
      );
      expect(plan.band, TeachingBand.keepUnknown);
      expect(plan.keepUnknown, isTrue);
      expect(plan.suggestsTeaching, isFalse);
    });

    test('R5 模糊答对 → 巩固判据，L1，不取教材', () {
      final plan = QixueTeachingRouter.route(
        sig(confidence: Confidence.uncertain),
      );
      expect(plan.band, TeachingBand.reinforce);
      expect(plan.depth, TeachingDepth.l1);
      expect(plan.textbookCap, 0);
      expect(plan.questionCap, 1);
      expect(plan.suggestsTeaching, isTrue);
    });

    test('R6 蒙对 → 补推理', () {
      final plan = QixueTeachingRouter.route(sig(confidence: Confidence.guess));
      expect(plan.band, TeachingBand.reasoning);
      expect(plan.depth, TeachingDepth.l2);
      expect(plan.textbookCap, 2);
    });
  });

  group('答错分支', () {
    test('R7 单次错误 → singleError', () {
      final plan = QixueTeachingRouter.route(
        sig(correct: false, confidence: Confidence.unknown, streak: 1),
      );
      expect(plan.band, TeachingBand.singleError);
      expect(plan.highConfidenceError, isFalse);
    });

    test('R8 近期连续错误 ≥2 → repeatedError', () {
      final plan = QixueTeachingRouter.route(
        sig(correct: false, confidence: Confidence.unknown, streak: 2),
      );
      expect(plan.band, TeachingBand.repeatedError);
      expect(plan.depth, TeachingDepth.l3);
      expect(plan.relatedCap, 3);
    });

    test('R9 到期复测仍错 → reviewStillWrong（优先于连续性）', () {
      final plan = QixueTeachingRouter.route(
        sig(correct: false, isReview: true, streak: 1),
      );
      expect(plan.band, TeachingBand.reviewStillWrong);
      expect(plan.budgetWeight, 5);
    });

    test('R10 高自信答错 → 独立标记，档位仍按连续性', () {
      final plan = QixueTeachingRouter.route(
        sig(correct: false, confidence: Confidence.certain, streak: 1),
      );
      expect(plan.band, TeachingBand.singleError);
      expect(plan.highConfidenceError, isTrue);
    });

    test('R11 高自信答错 + 连续错误 → 标记与档位并存', () {
      final plan = QixueTeachingRouter.route(
        sig(correct: false, confidence: Confidence.certain, streak: 3),
      );
      expect(plan.band, TeachingBand.repeatedError);
      expect(plan.highConfidenceError, isTrue);
    });

    test('R12 累计 mistakes 不参与定档（陈旧错误不算持续未掌握）', () {
      final plan = QixueTeachingRouter.route(
        sig(
          correct: false,
          confidence: Confidence.uncertain,
          streak: 1,
          mistakes: 9,
          daysSinceLastWrong: 120,
        ),
      );
      expect(plan.band, TeachingBand.singleError);
      expect(plan.reason, contains('陈旧错误'));
    });

    test('R13 累计 mistakes 大但近期连续正确后单次错 → 仍是 singleError', () {
      final plan = QixueTeachingRouter.route(
        sig(correct: false, confidence: Confidence.unknown, streak: 1, mistakes: 4),
      );
      expect(plan.band, TeachingBand.singleError);
    });
  });

  group('教学无效上限', () {
    test('R14 有效验证失败 3 次 → exhausted，停止建议', () {
      final plan = QixueTeachingRouter.route(
        sig(correct: false, streak: 2, failedValidations: 3),
      );
      expect(plan.band, TeachingBand.exhausted);
      expect(plan.suggestsTeaching, isFalse);
    });

    test('R15 失败 2 次仍正常定档', () {
      final plan = QixueTeachingRouter.route(
        sig(correct: false, streak: 2, failedValidations: 2),
      );
      expect(plan.band, TeachingBand.repeatedError);
    });

    test('R16 讲解次数不是判据：failedValidations=0 时不限', () {
      final plan = QixueTeachingRouter.route(
        sig(correct: false, streak: 1, failedValidations: 0),
      );
      expect(plan.band, TeachingBand.singleError);
    });
  });

  group('预算与条数口径', () {
    test('R17 教材条数是上限：各档 cap 与设计一致', () {
      expect(
        QixueTeachingRouter.route(sig(confidence: Confidence.uncertain))
            .textbookCap,
        0,
      );
      expect(
        QixueTeachingRouter.route(sig(confidence: Confidence.guess))
            .textbookCap,
        2,
      );
      expect(
        QixueTeachingRouter.route(sig(correct: false, streak: 1)).textbookCap,
        2,
      );
      expect(
        QixueTeachingRouter.route(sig(correct: false, streak: 2)).textbookCap,
        5,
      );
      expect(
        QixueTeachingRouter.route(sig(correct: false, isReview: true))
            .textbookCap,
        5,
      );
    });

    test('R18 权重随严重程度递增', () {
      final reinforce =
          QixueTeachingRouter.route(sig(confidence: Confidence.uncertain));
      final single =
          QixueTeachingRouter.route(sig(correct: false, streak: 1));
      final review =
          QixueTeachingRouter.route(sig(correct: false, isReview: true));
      expect(reinforce.budgetWeight, lessThan(single.budgetWeight));
      expect(single.budgetWeight, lessThan(review.budgetWeight));
    });
  });
}

// 奇学个性化教学 · 路由 v2（纯函数）
//
// 判据全部来自本地只读派生，不含任何模型输出：
//   hasEvaluation      权威判分是否存在（evaluated 中包含本次事件）
//   correct            本次权威判分
//   confidence         certain / uncertain / guess / unknown
//   isReview           本次事件是否为到期复测
//   recentWrongStreak  30 天窗口内最近 10 条有效事件中的连续错误条数
//   mistakes           累计错误（只作辅助，不参与定档）
//   failedValidations  教学后有效验证失败次数（不是讲解次数）
//
// 硬约束：
//   1 无权威判分 → 禁止个性化错误诊断（notGraded）
//   2 unknown 保持未知，不推断为确定
//   3 高自信错误保留独立标记，与档位叠加不互斥
//   4 累计 mistakes 不等同持续未掌握：定档只看近期连续性
//   5 教材条数是上限，由证据层按质量取用，不强制凑满
import '../core/qixue/qixue_answer_flow.dart' show Confidence;
import 'qixue_teaching_models.dart';

class QixueTeachingRouter {
  const QixueTeachingRouter._();

  /// 教学无效上限：以「教学后的有效验证失败」计数，不以讲解次数计数
  static const int maxFailedValidations = 3;

  /// 近期连续错误阈值（达到即判为持续错误）
  static const int repeatedErrorStreak = 2;

  /// 陈旧错误提示阈值（仅用于理由文案，不影响档位）
  static const int staleWrongDays = 30;

  static TeachingPlan route(TeachingSignal s) {
    // ① 无权威判分：禁止个性化错误诊断
    if (!s.hasEvaluation) {
      return const TeachingPlan(
        band: TeachingBand.notGraded,
        personalized: false,
        highConfidenceError: false,
        keepUnknown: false,
        action: '不提供个性化错误诊断',
        depth: TeachingDepth.none,
        textbookCap: 0,
        questionCap: 0,
        relatedCap: 0,
        maxChars: 0,
        budgetWeight: 0,
        reason: '无权威判分结果，禁止个性化错误诊断',
      );
    }

    // ② 教学无效上限
    if (s.failedValidations >= maxFailedValidations) {
      return TeachingPlan(
        band: TeachingBand.exhausted,
        personalized: true,
        highConfidenceError: false,
        keepUnknown: false,
        action: '停止建议，转前置知识或人工',
        depth: TeachingDepth.none,
        textbookCap: 0,
        questionCap: 0,
        relatedCap: 0,
        maxChars: 0,
        budgetWeight: 0,
        reason: '教学后有效验证失败 ${s.failedValidations} 次，'
            '已达上限 $maxFailedValidations',
      );
    }

    final stale = (s.daysSinceLastWrong ?? 0) > staleWrongDays;

    // ③ 答错分支
    if (!s.correct) {
      final highConf = s.isHighConfidenceError;
      final TeachingBand band;
      if (s.isReview) {
        band = TeachingBand.reviewStillWrong;
      } else if (s.recentWrongStreak >= repeatedErrorStreak) {
        band = TeachingBand.repeatedError;
      } else {
        band = TeachingBand.singleError;
      }
      return switch (band) {
        TeachingBand.reviewStillWrong => TeachingPlan(
            band: band,
            personalized: true,
            highConfidenceError: highConf,
            keepUnknown: false,
            action: '调整教学策略与讲解深度',
            depth: TeachingDepth.l3,
            textbookCap: 5,
            questionCap: 1,
            relatedCap: 3,
            maxChars: 800,
            budgetWeight: 5,
            reason: '到期复测仍错'
                '${highConf ? '，且高自信答错（独立标记）' : ''}'
                '；连续错误 ${s.recentWrongStreak} 条',
          ),
        TeachingBand.repeatedError => TeachingPlan(
            band: band,
            personalized: true,
            highConfidenceError: highConf,
            keepUnknown: false,
            action: '分析持续错误模式',
            depth: TeachingDepth.l3,
            textbookCap: 5,
            questionCap: 1,
            relatedCap: 3,
            maxChars: 800,
            budgetWeight: 4,
            reason: '近期连续错误 ${s.recentWrongStreak} 条（非复测）'
                '${highConf ? '，且高自信答错（独立标记）' : ''}',
          ),
        _ => TeachingPlan(
            band: TeachingBand.singleError,
            personalized: true,
            highConfidenceError: highConf,
            keepUnknown: false,
            action: '解释错误与正确依据',
            depth: TeachingDepth.l2,
            textbookCap: 2,
            questionCap: 1,
            relatedCap: 0,
            maxChars: 300,
            budgetWeight: 3,
            reason: '单次错误（近期连续错误 ${s.recentWrongStreak} 条）'
                '${highConf ? '，且高自信答错（独立标记）' : ''}'
                '${stale ? '；历史错误多为陈旧错误，不计入持续性' : ''}',
          ),
      };
    }

    // ④ 答对分支
    if (s.confidence == Confidence.certain) {
      return const TeachingPlan(
        band: TeachingBand.none,
        personalized: true,
        highConfidenceError: false,
        keepUnknown: false,
        action: '不额外讲解',
        depth: TeachingDepth.none,
        textbookCap: 0,
        questionCap: 0,
        relatedCap: 0,
        maxChars: 0,
        budgetWeight: 0,
        reason: '确定且答对',
      );
    }

    if (s.confidence == Confidence.unknown) {
      return const TeachingPlan(
        band: TeachingBand.keepUnknown,
        personalized: true,
        highConfidenceError: false,
        keepUnknown: true,
        action: '不额外讲解，保持未知',
        depth: TeachingDepth.none,
        textbookCap: 0,
        questionCap: 0,
        relatedCap: 0,
        maxChars: 0,
        budgetWeight: 0,
        reason: '答对但自信度未知：保持未知，不推断为确定',
      );
    }

    if (s.confidence == Confidence.uncertain) {
      return TeachingPlan(
        band: TeachingBand.reinforce,
        personalized: true,
        highConfidenceError: false,
        keepUnknown: false,
        action: '巩固关键判断依据',
        depth: TeachingDepth.l1,
        textbookCap: 0,
        questionCap: 1,
        relatedCap: 0,
        maxChars: 80,
        budgetWeight: 1,
        reason: '模糊答对（uncertain）'
            '${stale ? '；历史错误多为陈旧错误，不计入持续性' : ''}',
      );
    }

    // guess
    return TeachingPlan(
      band: TeachingBand.reasoning,
      personalized: true,
      highConfidenceError: false,
      keepUnknown: false,
      action: '补足推理过程',
      depth: TeachingDepth.l2,
      textbookCap: 2,
      questionCap: 1,
      relatedCap: 0,
      maxChars: 300,
      budgetWeight: 2,
      reason: '蒙对（guess）'
          '${s.recentWrongStreak > 0 ? '；近期连续错误 ${s.recentWrongStreak} 条' : ''}',
    );
  }
}

// 奇学个性化教学 · 数据模型
//
// 边界：
//   1 本文件只定义数据形状，不含业务判定
//   2 教学记录只写用户库的独立表，不写 Core 权威表（qx_attempt / qx_projection）
//   3 不引入掌握度模型，不产生任何掌握状态
//   4 路由判据见 qixue_teaching_router.dart
import 'dart:convert';

import '../core/qixue/qixue_answer_flow.dart' show Confidence;

/// 教学档位（路由 v2）
enum TeachingBand {
  /// T0 确定答对：不教学
  none,

  /// T0u 答对但自信度未知：保持未知，不推断为确定
  keepUnknown,

  /// T1 模糊答对：巩固关键判断依据
  reinforce,

  /// T2 蒙对：补足推理过程
  reasoning,

  /// T3 单次错误：解释错误与正确依据
  singleError,

  /// T5 持续错误：近期连续错误 ≥ 2（非复测）
  repeatedError,

  /// T6 复测仍错
  reviewStillWrong,

  /// 教学无效上限：停止建议，转前置知识 / 人工
  exhausted,

  /// 无权威判分：禁止个性化错误诊断
  notGraded,
}

/// 讲解深度
enum TeachingDepth { none, l1, l2, l3 }

extension TeachingBandX on TeachingBand {
  String get code => name;

  static TeachingBand fromCode(String code) => TeachingBand.values.firstWhere(
        (b) => b.name == code,
        orElse: () => TeachingBand.none,
      );
}

extension TeachingDepthX on TeachingDepth {
  String get code => name;
}

/// 路由输入：全部来自本地只读派生，不含任何模型输出
class TeachingSignal {
  const TeachingSignal({
    required this.hasEvaluation,
    required this.correct,
    required this.confidence,
    required this.isReview,
    this.recentWrongStreak = 0,
    this.mistakes = 0,
    this.daysSinceLastWrong,
    this.failedValidations = 0,
  });

  /// 是否存在权威判分结果（evaluated 中包含本次事件）
  final bool hasEvaluation;

  /// 本次权威判分结果
  final bool correct;

  /// certain / uncertain / guess / unknown
  final String confidence;

  /// 本次事件是否为到期复测（task_id 以 review:v1: 开头）
  final bool isReview;

  /// 30 天窗口内、最近 10 条有效事件中的连续错误条数
  final int recentWrongStreak;

  /// 累计错误次数（只作辅助，不参与定档）
  final int mistakes;

  /// 距最近一次错误的天数（窗口外为 null）
  final int? daysSinceLastWrong;

  /// 教学后有效验证失败次数（不是讲解次数）
  final int failedValidations;

  bool get isHighConfidenceError => !correct && confidence == Confidence.certain;

  TeachingSignal copyWith({
    bool? hasEvaluation,
    bool? correct,
    String? confidence,
    bool? isReview,
    int? recentWrongStreak,
    int? mistakes,
    int? daysSinceLastWrong,
    int? failedValidations,
  }) {
    return TeachingSignal(
      hasEvaluation: hasEvaluation ?? this.hasEvaluation,
      correct: correct ?? this.correct,
      confidence: confidence ?? this.confidence,
      isReview: isReview ?? this.isReview,
      recentWrongStreak: recentWrongStreak ?? this.recentWrongStreak,
      mistakes: mistakes ?? this.mistakes,
      daysSinceLastWrong: daysSinceLastWrong ?? this.daysSinceLastWrong,
      failedValidations: failedValidations ?? this.failedValidations,
    );
  }
}

/// 路由输出：档位 + 教学动作 + 证据预算上限 + 可追溯理由
class TeachingPlan {
  const TeachingPlan({
    required this.band,
    required this.personalized,
    required this.highConfidenceError,
    required this.keepUnknown,
    required this.action,
    required this.depth,
    required this.textbookCap,
    required this.questionCap,
    required this.relatedCap,
    required this.maxChars,
    required this.budgetWeight,
    required this.reason,
  });

  final TeachingBand band;

  /// false 时禁止个性化错误诊断（无权威判分）
  final bool personalized;

  /// 高自信错误独立标记（与档位叠加，不互斥）
  final bool highConfidenceError;

  /// 自信度未知保持标记
  final bool keepUnknown;

  final String action;
  final TeachingDepth depth;

  /// 教材条数上限（不强制凑满）
  final int textbookCap;

  /// 题库解析条数上限
  final int questionCap;

  /// 相关题目条数上限
  final int relatedCap;

  /// 讲解字数上限
  final int maxChars;

  /// 预算权重（预算紧张时按权重取舍）
  final int budgetWeight;

  /// 可追溯理由（RC1.1 §8.3：每个推荐任务可追溯原因）
  final String reason;

  /// 是否建议进入教学（首期由用户主动触发，这里只表示「值得讲」）
  bool get suggestsTeaching =>
      personalized &&
      band != TeachingBand.none &&
      band != TeachingBand.keepUnknown &&
      band != TeachingBand.exhausted &&
      band != TeachingBand.notGraded;

  Map<String, dynamic> toJson() => {
        'band': band.code,
        'personalized': personalized,
        'high_confidence_error': highConfidenceError,
        'keep_unknown': keepUnknown,
        'action': action,
        'depth': depth.code,
        'textbook_cap': textbookCap,
        'question_cap': questionCap,
        'related_cap': relatedCap,
        'max_chars': maxChars,
        'budget_weight': budgetWeight,
        'reason': reason,
      };
}

/// 教学事件记录（对应 TeachingEvents 表）
class TeachingEventRecord {
  const TeachingEventRecord({
    required this.id,
    required this.learnerId,
    required this.itemId,
    required this.itemVersion,
    required this.sandbox,
    required this.band,
    required this.personalized,
    required this.highConfidenceError,
    required this.keepUnknown,
    required this.status,
    required this.createdAt,
    this.triggerEventId,
    this.correct,
    this.confidence,
    this.recentWrongStreak = 0,
    this.mistakes = 0,
    this.isReview = false,
    this.hasExplain = true,
    this.depth,
    this.action,
    this.reason,
    this.evidenceIds = const [],
    this.evidenceCount = 0,
    this.promptChars = 0,
    this.outputText,
    this.citations = const [],
    this.modelConfigId,
    this.modelId,
    this.promptTokens,
    this.completionTokens,
    this.error,
    this.validationStatus = 'pending',
    this.validatedEventId,
  });

  final String id;
  final String learnerId;
  final String itemId;
  final String itemVersion;
  final bool sandbox;
  final String? triggerEventId;
  final String band;
  final bool personalized;
  final bool highConfidenceError;
  final bool keepUnknown;
  final bool? correct;
  final String? confidence;
  final int recentWrongStreak;
  final int mistakes;
  final bool isReview;
  final bool hasExplain;
  final String? depth;
  final String? action;
  final String? reason;
  final List<String> evidenceIds;
  final int evidenceCount;
  final int promptChars;
  final String? outputText;
  final List<Map<String, dynamic>> citations;
  final String? modelConfigId;
  final String? modelId;
  final int? promptTokens;
  final int? completionTokens;

  /// suggested / generated / failed / invalid
  final String status;
  final String? error;

  /// pending / passed / failed
  final String validationStatus;
  final String? validatedEventId;
  final int createdAt;

  Map<String, dynamic> toRow() => {
        'id': id,
        'learner_id': learnerId,
        'item_id': itemId,
        'item_version': itemVersion,
        'sandbox': sandbox ? 1 : 0,
        'trigger_event_id': triggerEventId,
        'band': band,
        'personalized': personalized ? 1 : 0,
        'high_confidence_error': highConfidenceError ? 1 : 0,
        'keep_unknown': keepUnknown ? 1 : 0,
        'correct': correct == null ? null : (correct! ? 1 : 0),
        'confidence': confidence,
        'recent_wrong_streak': recentWrongStreak,
        'mistakes': mistakes,
        'is_review': isReview ? 1 : 0,
        'has_explain': hasExplain ? 1 : 0,
        'depth': depth,
        'action': action,
        'reason': reason,
        'evidence_ids': jsonEncode(evidenceIds),
        'evidence_count': evidenceCount,
        'prompt_chars': promptChars,
        'output_text': outputText,
        'citations': jsonEncode(citations),
        'model_config_id': modelConfigId,
        'model_id': modelId,
        'prompt_tokens': promptTokens,
        'completion_tokens': completionTokens,
        'status': status,
        'error': error,
        'validation_status': validationStatus,
        'validated_event_id': validatedEventId,
        'created_at': createdAt,
      };
}

/// 即时闭卷回忆记录（对应 TeachingRecall 表）
///
/// 只写本表：不写 qx_attempt、不改 qx_projection、不重置原定复测时间。
class TeachingRecallRecord {
  const TeachingRecallRecord({
    required this.id,
    required this.teachingId,
    required this.learnerId,
    required this.itemId,
    required this.itemVersion,
    required this.sandbox,
    required this.rawText,
    required this.createdAt,
    this.scoringPoints = const [],
    this.selfRating,
  });

  final String id;
  final String teachingId;
  final String learnerId;
  final String itemId;
  final String itemVersion;
  final bool sandbox;
  final String rawText;
  final List<String> scoringPoints;
  final String? selfRating;
  final int createdAt;

  Map<String, dynamic> toRow() => {
        'id': id,
        'teaching_id': teachingId,
        'learner_id': learnerId,
        'item_id': itemId,
        'item_version': itemVersion,
        'sandbox': sandbox ? 1 : 0,
        'raw_text': rawText,
        'scoring_points': jsonEncode(scoringPoints),
        'self_rating': selfRating,
        'created_at': createdAt,
      };
}

// 检索后证据处理：重排序 + 充分性判据（不重建检索系统）
//
// 现状与问题（依据真机截图与探针实测）：
//   1 教材证据的 relevance 在客户端固定为 1，顺序完全由服务端决定，
//     无法按教学意图与学科相关性重排（截图：同一「血液循环」问题命中
//     生理学、医学物理学、组织学与胚胎学、医学影像学、病理学 5 本教材）。
//   2 题库相关性只看 2 字滑窗覆盖率，关键词重合 ≠ 实际考查内容。
//   3 充分性用「有效条数 ≥ maxEvidence」判断，容易为了填满预算而多取。
//   4 客户端只拿到 900 字注入片段（后端 search_snippet 截取），
//     **整页文本不外发**，因此「页面整体相关性」在客户端不可直接计算。
//
// 本层只做检索后的处理：
//   - 重排序：片段相关性 + 学科相关性 + 教学意图 + 相邻页/章节簇 + 题库考查内容
//   - 选取：核心教材优先，跨学科按需补充，证据充分即停止，不填满
//   - 明确区分「页面整体相关性」与「注入片段相关性」，页面级不可得时如实标记
//
// 边界：
//   1 不新增检索请求，不改检索词，不重建检索基础设施
//   2 不调用生成模型，不引入向量检索
//   3 教材不做「因覆盖率低而丢弃」的二次初筛（保留 E6b 的防误杀意图），
//     只改变顺序与选取；可用 preserveServerOrder 回退
//   4 图表理解暂不实现，仅预留 figureHint 字段位（imageKey 已可取原页图）
import 'qixue_evidence_retriever.dart';

/// 教学意图：影响证据偏好
enum EvidenceIntent {
  general,
  definition,
  mechanism,
  differential,
  diagnosis,
  treatment,
  calculation,
  recall,
}

/// 重排序上下文（全部本地可得，不含任何模型输出）
class RerankContext {
  const RerankContext({
    required this.query,
    this.intent = EvidenceIntent.general,
    this.subjectHints = const [],
    this.keyTerms = const [],
    this.answerTerms = const [],
    this.preserveServerOrder = false,
  });

  final String query;
  final EvidenceIntent intent;

  /// 题目所属学科（用于核心教材优先），如 ['生理学']
  final List<String> subjectHints;

  /// 考查点术语（用于覆盖度与充分性）
  final List<String> keyTerms;

  /// 正确答案 / 选项术语（题库「实际考查内容」判据）
  final List<String> answerTerms;

  /// true 时完全保持服务端顺序（本层不介入排序）
  final bool preserveServerOrder;

  RerankContext copyWith({
    String? query,
    EvidenceIntent? intent,
    List<String>? subjectHints,
    List<String>? keyTerms,
    List<String>? answerTerms,
    bool? preserveServerOrder,
  }) =>
      RerankContext(
        query: query ?? this.query,
        intent: intent ?? this.intent,
        subjectHints: subjectHints ?? this.subjectHints,
        keyTerms: keyTerms ?? this.keyTerms,
        answerTerms: answerTerms ?? this.answerTerms,
        preserveServerOrder: preserveServerOrder ?? this.preserveServerOrder,
      );
}

/// 单条证据的分解得分
class RerankScore {
  const RerankScore({
    required this.total,
    required this.snippet,
    required this.page,
    required this.subject,
    required this.intent,
    required this.continuity,
    required this.questionFit,
    required this.pageTextAvailable,
    required this.reasons,
  });

  /// 加权总分
  final double total;

  /// 注入片段相关性（客户端实际注入的 900 字窗口）
  final double snippet;

  /// 页面整体相关性；整页文本不外发时为代理值并标记 pageTextAvailable=false
  final double page;

  /// 学科相关性：核心教材 1.0 / 相关学科 0.6 / 跨学科 0.3 / 无提示 0.5
  final double subject;

  /// 教学意图匹配
  final double intent;

  /// 相邻页 / 章节簇加成
  final double continuity;

  /// 题库「实际考查内容」匹配（教材恒为 0）
  final double questionFit;

  /// 整页文本是否可得（当前后端不外发整页，恒为 false）
  final bool pageTextAvailable;

  final List<String> reasons;

  Map<String, dynamic> toJson() => {
        'total': double.parse(total.toStringAsFixed(4)),
        'snippet': double.parse(snippet.toStringAsFixed(4)),
        'page': double.parse(page.toStringAsFixed(4)),
        'subject': double.parse(subject.toStringAsFixed(4)),
        'intent': double.parse(intent.toStringAsFixed(4)),
        'continuity': double.parse(continuity.toStringAsFixed(4)),
        'question_fit': double.parse(questionFit.toStringAsFixed(4)),
        'page_text_available': pageTextAvailable,
        'reasons': reasons,
      };
}

class ScoredEvidence {
  const ScoredEvidence({
    required this.evidence,
    required this.score,
    required this.rank,
  });

  final QixueEvidence evidence;
  final RerankScore score;

  /// 服务端原始顺序（用于回退与对比）
  final int rank;

  bool get isCoreTextbook =>
      evidence.kind == 'textbook' && score.subject >= 0.9;
}

/// 充分性判据结果
class SufficiencyResult {
  const SufficiencyResult({
    required this.sufficient,
    required this.qualifiedCount,
    required this.coreTextbookCount,
    required this.keyTermCoverage,
    required this.missingTerms,
  });

  final bool sufficient;
  final int qualifiedCount;
  final int coreTextbookCount;
  final double keyTermCoverage;
  final List<String> missingTerms;

  Map<String, dynamic> toJson() => {
        'sufficient': sufficient,
        'qualified': qualifiedCount,
        'core_textbook': coreTextbookCount,
        'key_term_coverage': double.parse(keyTermCoverage.toStringAsFixed(4)),
        'missing_terms': missingTerms,
      };
}

class QixueEvidenceReranker {
  const QixueEvidenceReranker._();

  /// 片段相关性下限（与检索初筛同口径）
  static const double minSnippet = 0.12;

  /// 无考查点时的最少达标条数（保守下限，避免过度截断）
  static const int minQualified = 4;

  /// 有考查点时的最少达标条数（以覆盖度为主）
  static const int minQualifiedWithTerms = 2;

  /// 核心教材命中即可认为充分（配合达标条数）
  static const double coreSubjectFloor = 0.9;

  /// 无学科提示或核心教材缺失时的要点覆盖下限
  static const double coverageFloor = 0.6;

  static const Map<EvidenceIntent, List<String>> _intentTerms = {
    EvidenceIntent.definition: ['定义', '概念', '是指', '称为', '包括', '分类'],
    EvidenceIntent.mechanism: ['机制', '过程', '途径', '原理', '作用', '产生'],
    EvidenceIntent.differential: ['鉴别', '区别', '不同', '对比', '易混', '相似'],
    EvidenceIntent.diagnosis: ['诊断', '表现', '体征', '检查', '阳性', '阴性', '分期'],
    EvidenceIntent.treatment: ['治疗', '处理', '用药', '手术', '适应证', '禁忌'],
    EvidenceIntent.calculation: ['公式', '计算', '正常值', '参考值', '单位'],
    EvidenceIntent.recall: ['要点', '关键', '首选', '最常见', '典型'],
  };

  /// 从查询推断教学意图（纯规则，不调模型）
  static EvidenceIntent inferIntent(String query) {
    var best = EvidenceIntent.general;
    var bestHits = 0;
    for (final entry in _intentTerms.entries) {
      var hits = 0;
      for (final t in entry.value) {
        if (query.contains(t)) hits++;
      }
      if (hits > bestHits) {
        bestHits = hits;
        best = entry.key;
      }
    }
    return best;
  }

  /// 重排序：返回带分解得分的新顺序（不改证据内容）
  static List<ScoredEvidence> rerank(
    List<QixueEvidence> input,
    RerankContext ctx,
  ) {
    final base = <_Scored>[];
    for (var i = 0; i < input.length; i++) {
      final e = input[i];
      final snippet = _snippetScore(ctx, e);
      final page = _pageScore(ctx, e);
      final subject = _subjectScore(ctx, e);
      final intent = _intentScore(ctx, e);
      final questionFit = _questionFit(ctx, e);
      base.add(
        _Scored(
          evidence: e,
          rank: i,
          snippet: snippet,
          page: page,
          subject: subject,
          intent: intent,
          questionFit: questionFit,
        ),
      );
    }

    // 相邻页 / 章节簇：同书且 pdf_page 相差 ≤ 1 视为同簇
    final continuity = <String, double>{};
    for (final s in base) {
      if (s.evidence.kind != 'textbook') continue;
      var mates = 0;
      for (final o in base) {
        if (identical(o, s)) continue;
        if (o.evidence.kind != 'textbook') continue;
        if (o.evidence.bookId != s.evidence.bookId) continue;
        if (o.evidence.sourceVersion != s.evidence.sourceVersion) continue;
        if ((o.evidence.pdfPage - s.evidence.pdfPage).abs() <= 1) mates++;
      }
      continuity[s.evidence.dedupKey] = mates == 0 ? 0.0 : (mates >= 2 ? 1.0 : 0.6);
    }

    final scored = <ScoredEvidence>[];
    for (final s in base) {
      final cont = continuity[s.evidence.dedupKey] ?? 0.0;
      final total = 0.35 * s.snippet +
          0.20 * s.page +
          0.20 * s.subject +
          0.10 * s.intent +
          0.10 * cont +
          0.05 * s.questionFit;
      final reasons = <String>[];
      if (s.subject >= coreSubjectFloor) reasons.add('core_textbook');
      if (s.subject <= 0.3) reasons.add('cross_subject');
      if (s.snippet >= minSnippet) reasons.add('snippet_ok');
      if (cont > 0) reasons.add('adjacent_page_cluster');
      if (s.questionFit > 0) reasons.add('question_content_match');
      if (s.intent > 0) reasons.add('intent_match');
      reasons.add('page_text_unavailable');
      scored.add(
        ScoredEvidence(
          evidence: s.evidence,
          rank: s.rank,
          score: RerankScore(
            total: total,
            snippet: s.snippet,
            page: s.page,
            subject: s.subject,
            intent: s.intent,
            continuity: cont,
            questionFit: s.questionFit,
            pageTextAvailable: false,
            reasons: reasons,
          ),
        ),
      );
    }

    if (ctx.preserveServerOrder) {
      return scored;
    }

    // 稳定排序：总分降序，同分保持服务端顺序
    final sorted = List<ScoredEvidence>.of(scored)
      ..sort((a, b) {
        final byTotal = b.score.total.compareTo(a.score.total);
        return byTotal != 0 ? byTotal : a.rank.compareTo(b.rank);
      });
    return sorted;
  }

  /// 充分性：达标条数 + 核心教材命中 + 要点覆盖
  static SufficiencyResult judge(
    List<ScoredEvidence> scored,
    RerankContext ctx, {
    int minQualifiedCount = minQualified,
    double snippetFloor = minSnippet,
  }) {
    final qualified = scored
        .where((s) => s.score.snippet >= snippetFloor)
        .toList(growable: false);
    final core = scored
        .where((s) => s.isCoreTextbook && s.score.snippet >= snippetFloor)
        .length;

    final terms = ctx.keyTerms.isEmpty ? const <String>[] : ctx.keyTerms;
    final missing = <String>[];
    if (terms.isNotEmpty) {
      final blob = qualified
          .map((s) => '${s.evidence.title} ${s.evidence.snippet}')
          .join(' ');
      for (final t in terms) {
        if (!blob.contains(t)) missing.add(t);
      }
    }
    final coverage =
        terms.isEmpty ? 1.0 : (terms.length - missing.length) / terms.length;

    // 与 select 的逐条判定同一口径，避免「判充分却继续取」或「判不足却提前停」
    final sufficient = _isSufficient(scored, ctx, minQualifiedCount);

    return SufficiencyResult(
      sufficient: sufficient,
      qualifiedCount: qualified.length,
      coreTextbookCount: core,
      keyTermCoverage: coverage,
      missingTerms: missing,
    );
  }

  /// 选取：核心教材优先 → 题库 → 相关学科 → 跨学科；
  /// 每取一条重新评估充分性，**充分即停**，不强制填满预算。
  static List<ScoredEvidence> select(
    List<ScoredEvidence> scored, {
    required int maxTextbook,
    required int maxQuestion,
    required int maxTotal,
    RerankContext? context,
    int minQualifiedCount = minQualified,
    double snippetFloor = minSnippet,
  }) {
    final core = <ScoredEvidence>[];
    final related = <ScoredEvidence>[];
    final cross = <ScoredEvidence>[];
    final questions = <ScoredEvidence>[];

    for (final s in scored) {
      if (s.evidence.kind == 'textbook') {
        if (s.score.subject >= coreSubjectFloor) {
          core.add(s);
        } else if (s.score.subject >= 0.6) {
          related.add(s);
        } else {
          cross.add(s);
        }
      } else {
        questions.add(s);
      }
    }

    // 组内保持重排序结果（total 降序），组间按优先级
    final ordered = <ScoredEvidence>[
      ...core,
      ...questions,
      ...related,
      ...cross,
    ];

    final picked = <ScoredEvidence>[];
    var textbookCount = 0;
    var questionCount = 0;
    for (final s in ordered) {
      if (picked.length >= maxTotal) break;
      final isTextbook = s.evidence.kind == 'textbook';
      if (isTextbook) {
        if (textbookCount >= maxTextbook) continue;
      } else {
        if (questionCount >= maxQuestion) continue;
      }
      if (s.score.snippet < snippetFloor) continue;
      picked.add(s);
      if (isTextbook) {
        textbookCount++;
      } else {
        questionCount++;
      }
      // 充分即停：不再补充低优先级来源
      if (context != null && _isSufficient(picked, context, minQualifiedCount)) {
        break;
      }
    }
    return picked;
  }

  static bool _isSufficient(
    List<ScoredEvidence> picked,
    RerankContext ctx,
    int minQualifiedCount,
  ) {
    final qualified =
        picked.where((s) => s.score.snippet >= minSnippet).length;
    final core = picked.where((s) => s.isCoreTextbook).length;

    // 有考查点：以覆盖度为准，条数要求放宽
    if (ctx.keyTerms.isNotEmpty) {
      if (qualified < minQualifiedWithTerms) return false;
      final blob = picked
          .map((s) => '${s.evidence.title} ${s.evidence.snippet}')
          .join(' ');
      var covered = 0;
      for (final t in ctx.keyTerms) {
        if (blob.contains(t)) covered++;
      }
      return covered / ctx.keyTerms.length >= coverageFloor;
    }

    // 无考查点：以达标条数与核心教材为准（保守，避免过度截断）
    if (qualified < minQualifiedCount) return false;
    return core >= 2 || picked.length >= minQualifiedCount;
  }

  // ------------------------------------------------------------------
  // 打分细节
  // ------------------------------------------------------------------

  static double _snippetScore(RerankContext ctx, QixueEvidence e) {
    if (e.snippet.isEmpty) return 0;
    final base = QixueEvidenceRetriever.keywordCoverage(ctx.query, e.snippet);
    // 命中集中度：命中 gram 越集中在片段前中段，越可能是被截取到的正文
    final density = _density(ctx.query, e.snippet);
    return (base * 0.8 + density * 0.2).clamp(0.0, 1.0);
  }

  /// 页面整体相关性：整页文本不外发，用 title + snippet 作代理并如实标记
  static double _pageScore(RerankContext ctx, QixueEvidence e) {
    final blob = '${e.title} ${e.snippet}';
    return QixueEvidenceRetriever.keywordCoverage(ctx.query, blob)
        .clamp(0.0, 1.0);
  }

  static double _subjectScore(RerankContext ctx, QixueEvidence e) {
    if (e.kind != 'textbook') return 0.5;
    if (ctx.subjectHints.isEmpty) return 0.5;
    final title = e.bookTitle.isEmpty ? e.title : e.bookTitle;
    if (title.isEmpty) return 0.3;
    for (final s in ctx.subjectHints) {
      if (s.isEmpty) continue;
      if (title.contains(s) || s.contains(title)) return 1.0;
    }
    // 共享 2 字词 → 相关学科
    var shared = 0;
    for (final s in ctx.subjectHints) {
      for (var i = 0; i + 2 <= s.length; i++) {
        final g = s.substring(i, i + 2);
        if (title.contains(g)) shared++;
      }
    }
    return shared >= 2 ? 0.6 : 0.3;
  }

  static double _intentScore(RerankContext ctx, QixueEvidence e) {
    if (ctx.intent == EvidenceIntent.general) return 0;
    final terms = _intentTerms[ctx.intent] ?? const <String>[];
    if (terms.isEmpty) return 0;
    final blob = '${e.title} ${e.snippet}';
    var hits = 0;
    for (final t in terms) {
      if (blob.contains(t)) hits++;
    }
    return (hits / 3).clamp(0.0, 1.0);
  }

  /// 题库「实际考查内容」：不只看关键词重合
  static double _questionFit(RerankContext ctx, QixueEvidence e) {
    if (e.kind == 'textbook') return 0;
    var score = 0.0;
    final blob = '${e.title} ${e.snippet}';
    // ① 正确答案 / 选项术语是否出现在解析中
    if (ctx.answerTerms.isNotEmpty) {
      var hits = 0;
      for (final t in ctx.answerTerms) {
        if (t.isNotEmpty && blob.contains(t)) hits++;
      }
      score += 0.5 * (hits / ctx.answerTerms.length);
    }
    // ② 解析是否带「（X对）/（X错）」这类判断结构（真正在讲这道题的判据）
    final judged = RegExp(r'[（(][A-E][对错][)）]').hasMatch(e.snippet);
    if (judged) score += 0.3;
    // ③ 考查点术语覆盖
    if (ctx.keyTerms.isNotEmpty) {
      var hits = 0;
      for (final t in ctx.keyTerms) {
        if (t.isNotEmpty && blob.contains(t)) hits++;
      }
      score += 0.2 * (hits / ctx.keyTerms.length);
    }
    return score.clamp(0.0, 1.0);
  }

  static double _density(String query, String text) {
    if (query.isEmpty || text.isEmpty) return 0;
    final grams = <String>{};
    for (var i = 0; i + 2 <= query.length; i++) {
      grams.add(query.substring(i, i + 2));
    }
    if (grams.isEmpty) return 0;
    final head = text.length <= 300 ? text : text.substring(0, 300);
    final hitHead = grams.where(head.contains).length;
    return hitHead / grams.length;
  }
}

class _Scored {
  const _Scored({
    required this.evidence,
    required this.rank,
    required this.snippet,
    required this.page,
    required this.subject,
    required this.intent,
    required this.questionFit,
  });

  final QixueEvidence evidence;
  final int rank;
  final double snippet;
  final double page;
  final double subject;
  final double intent;
  final double questionFit;
}

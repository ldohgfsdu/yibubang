// 奇学个性化教学 · 证据组装
//
// 复用 B 阶段能力：QixueEvidenceRetriever（云端教材 + 本地题库 + 引用定位）。
// 本层只加一件事：**达标判据**——相关性、来源、定位、授权四条同时满足才可用，
// 条数只是上限，不强制凑满。
//
// 硬约束：
//   1 不修改检索器本身的行为（教材保持服务端顺序、题库保留初筛）
//   2 0.12 只作检索初筛阈值，不等于「证据充分」
//   3 教材外发许可未决的来源必须可隔离：needs_review 一律隔离；
//      无来源级许可元数据时标记 licenseUnknown，随教学记录留痕
//   4 无达标证据 → 空证据分支，声明无依据，禁止编造页码与编号
//   5 首期不做补充检索（避免额外消耗教材配额），不做同章节相关题目检索
import 'qixue_evidence_reranker.dart';
import 'qixue_evidence_retriever.dart';
import 'qixue_teaching_models.dart';

class TeachingEvidenceItem {
  const TeachingEvidenceItem({
    required this.evidence,
    required this.quality,
    required this.licenseUnknown,
  });

  final QixueEvidence evidence;
  final double quality;

  /// 教材来源缺少许可元数据（当前后端未返回来源级许可字段）
  final bool licenseUnknown;

  String get id => evidence.dedupKey;
}

class TeachingEvidenceBundle {
  const TeachingEvidenceBundle({
    required this.items,
    required this.isolated,
    required this.stats,
    required this.allowCloudTextbook,
    required this.relatedImplemented,
    this.sufficiency,
  });

  /// 通过达标判据、按质量取用后的证据（不凑满）
  final List<TeachingEvidenceItem> items;

  /// 被隔离的证据及原因（留痕用，不进入生成上下文）
  final List<Map<String, String>> isolated;

  final QixueRetrievalStats stats;
  final bool allowCloudTextbook;

  /// 同章节相关题目检索首期未实现
  final bool relatedImplemented;

  /// 充分性判据结果（充分即停的依据）
  final SufficiencyResult? sufficiency;

  bool get isEmpty => items.isEmpty;

  List<QixueEvidence> get evidence =>
      items.map((e) => e.evidence).toList(growable: false);

  int get textbookCount =>
      items.where((e) => e.evidence.kind == 'textbook').length;

  int get questionCount =>
      items.where((e) => e.evidence.kind != 'textbook').length;

  bool get hasLicenseUnknown => items.any((e) => e.licenseUnknown);

  List<String> get evidenceIds =>
      items.map((e) => e.id).toList(growable: false);
}

class QixueTeachingEvidence {
  const QixueTeachingEvidence._();

  /// 检索初筛阈值（沿用 B 阶段口径），**不等于证据充分**
  static const double minRelevance = 0.12;

  /// 教材达标下限：教材在检索器内不做客户端初筛，教学侧必须自己判相关性
  static const double textbookCoverageFloor = 0.12;

  static Future<TeachingEvidenceBundle> assemble({
    required QixueEvidenceRetriever retriever,
    required TeachingPlan plan,
    required String query,
    required bool allowCloudTextbook,
    RerankContext? rerankContext,
  }) async {
    final scoped = retriever.withOptions(
      QixueRetrievalOptions(
        // 首期不做补充检索：一次检索，按质量取用，不凑满
        maxSupplements: 0,
        maxEvidence: plan.textbookCap + plan.questionCap,
        maxTextbookEvidence: plan.textbookCap,
        maxQuestionEvidence: plan.questionCap,
        minRelevance: minRelevance,
        snippetChars: retriever.options.snippetChars,
        allowCloudTextbook: allowCloudTextbook,
        syntheticOnly: false,
        // 重排序放在教学层做：避免与教学侧的达标判据重复过滤
        enableRerank: false,
      ),
    );

    final (raw, stats) = await scoped.retrieve(query);

    final passed = <TeachingEvidenceItem>[];
    final isolated = <Map<String, String>>[];
    for (final e in raw) {
      final reason = _rejectReason(e, query, allowCloudTextbook);
      if (reason != null) {
        isolated.add({'id': e.dedupKey, 'reason': reason});
        continue;
      }
      passed.add(
        TeachingEvidenceItem(
          evidence: e,
          quality: _quality(e, query),
          licenseUnknown: e.kind == 'textbook',
        ),
      );
    }

    // 检索后重排序：学科相关性 / 片段相关性 / 教学意图 / 相邻页与章节簇
    final ctx = rerankContext ??
        RerankContext(
          query: query,
          intent: QixueEvidenceReranker.inferIntent(query),
        );
    final byKey = <String, TeachingEvidenceItem>{
      for (final item in passed) item.id: item,
    };
    final reranked = QixueEvidenceReranker.rerank(
      passed.map((e) => e.evidence).toList(growable: false),
      ctx,
    );
    final suff = QixueEvidenceReranker.judge(reranked, ctx);
    final selected = QixueEvidenceReranker.select(
      reranked,
      maxTextbook: plan.textbookCap,
      maxQuestion: plan.questionCap,
      maxTotal: plan.textbookCap + plan.questionCap,
      context: ctx,
    );

    final picked = <TeachingEvidenceItem>[
      for (final s in selected)
        byKey[s.evidence.dedupKey] ??
            TeachingEvidenceItem(
              evidence: s.evidence,
              quality: s.score.total,
              licenseUnknown: s.evidence.kind == 'textbook',
            ),
    ];

    return TeachingEvidenceBundle(
      items: picked,
      isolated: isolated,
      stats: stats,
      allowCloudTextbook: allowCloudTextbook,
      relatedImplemented: false,
      sufficiency: suff,
    );
  }

  /// 返回 null 表示通过；否则返回隔离原因
  static String? _rejectReason(
    QixueEvidence e,
    String query,
    bool allowCloudTextbook,
  ) {
    if (e.needsReview) return 'needs_review';
    if (e.kind == 'textbook') {
      if (!allowCloudTextbook) return 'textbook_share_disabled';
      if (e.bookId.isEmpty || e.sourceVersion.isEmpty || e.pdfPage <= 0) {
        return 'not_locatable';
      }
      final coverage =
          QixueEvidenceRetriever.keywordCoverage(query, '${e.title} ${e.snippet}');
      if (coverage < textbookCoverageFloor) return 'low_coverage';
      return null;
    }
    if (e.questionId.isEmpty) return 'no_source_id';
    if (e.relevance < minRelevance) return 'low_relevance';
    return null;
  }

  static double _quality(QixueEvidence e, String query) {
    if (e.kind == 'textbook') {
      return QixueEvidenceRetriever.keywordCoverage(
        query,
        '${e.title} ${e.snippet}',
      );
    }
    return e.relevance;
  }
}

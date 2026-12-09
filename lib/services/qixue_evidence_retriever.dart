// 第三方模型证据检索（G0.5-B）
//
// 目标：让第三方模型在不经过医不帮内置生成模型的前提下，
// 拿到可验证的教材片段与本地题库证据，并产出可点击定位的引用。
//
// 设计约束：
//   1 复用现有 TextbookClient 与本地 SQLite 题库，不新建检索系统
//   2 不调用任何生成模型（检索与生成彻底分离）
//   3 云端教材内容外发授权未确认前，默认不外发；用合成片段验证链路
//   4 检索次数有上限：初次 1 次 + 最多补充 2 次
//   5 引用元数据原样保留，edition 缺失就不显示，不编造
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';


import '../models/ai_search.dart';
import '../repositories/question_search_repository.dart';
import 'qixue_evidence_reranker.dart';
import 'textbook_client.dart';

/// 一条证据：来源可追溯，可点击定位。
class QixueEvidence {
  const QixueEvidence({
    required this.kind,
    required this.title,
    required this.snippet,
    this.bookId = '',
    this.bookTitle = '',
    this.sourceVersion = '',
    this.edition = '',
    this.printedPage = '',
    this.pdfPage = 0,
    this.imageKey = '',
    this.pageCount = 0,
    this.sourceIds = const [],
    this.questionId = '',
    this.needsReview = false,
    this.relevance = 0,
  });

  /// 'textbook' | 'question'
  final String kind;
  final String title;
  final String snippet;
  final String bookId;
  final String bookTitle;
  final String sourceVersion;
  final String edition;
  final String printedPage;
  final int pdfPage;

  /// 教材原文页图 key 与总页数。
  /// 必须透传：`TextbookGateway._validatePage` 要求 `1 ≤ pdfPage ≤ pageCount`，
  /// 缺任一项都会让「点击教材引用打开原文」直接抛「教材页码无效」。
  final String imageKey;
  final int pageCount;

  final List<String> sourceIds;
  final String questionId;
  final bool needsReview;

  /// 轻量初筛得分，仅用于排序与截断，**不是**最终相关性判断。
  final double relevance;

  /// 去重身份：bookId + sourceVersion + pdfPage
  /// 比「书名+页码」可靠，避免不同教材版本被错误合并。
  String get dedupKey {
    if (kind == 'question') return 'q:$questionId';
    return 't:$bookId|$sourceVersion|$pdfPage';
  }

  /// 引用编号文本，供 prompt 使用
  String get citationTag {
    if (kind == 'question') return 'Q:$questionId';
    final p = printedPage.isNotEmpty ? 'p$printedPage' : 'PDF p$pdfPage';
    return '${bookTitle.isEmpty ? bookId : bookTitle} $p';
  }

  /// 转成 AiCitation，复用现有引用点击与阅读页组件
  AiCitation toCitation(int number) => AiCitation(
        number: number,
        questionId: questionId,
        title: title,
        sourceIds: sourceIds,
        kind: kind,
        bookId: bookId,
        bookTitle: bookTitle,
        sourceVersion: sourceVersion,
        edition: edition,
        printedPage: printedPage,
        imageKey: imageKey,
        pdfPage: pdfPage,
        pageCount: pageCount,
        needsReview: needsReview,
      );
}

/// 检索统计，用于记录实际调用成本。
class QixueRetrievalStats {
  QixueRetrievalStats();

  int textbookRequests = 0;
  int questionQueries = 0;
  int supplementRounds = 0;
  int rawHits = 0;
  int afterDedup = 0;
  int afterFilter = 0;
  int contextChars = 0;
  int elapsedMs = 0;

  /// 本轮是否启用了检索后重排序
  bool rerankApplied = false;

  /// 充分性判据摘要（启用重排序时写入，精简不含正文）
  Map<String, dynamic>? sufficiency;

  String? error;

  /// 教材检索失败原因（单独记录，不影响题库证据）
  String? textbookError;

  /// 题库检索失败原因
  String? questionError;

  Map<String, dynamic> toJson() => {
        'textbook_requests': textbookRequests,
        'question_queries': questionQueries,
        'supplement_rounds': supplementRounds,
        'raw_hits': rawHits,
        'after_dedup': afterDedup,
        'after_filter': afterFilter,
        'context_chars': contextChars,
        'elapsed_ms': elapsedMs,
        if (rerankApplied) 'rerank_applied': true,
        if (sufficiency != null) 'sufficiency': sufficiency,
        if (error != null) 'error': error,
        if (textbookError != null) 'textbook_error': textbookError,
        if (questionError != null) 'question_error': questionError,
      };
}

/// 检索配置
class QixueRetrievalOptions {
  const QixueRetrievalOptions({
    this.maxSupplements = 2,
    this.maxEvidence = 12,
    this.maxTextbookEvidence = 8,
    this.maxQuestionEvidence = 4,
    this.minRelevance = 0.12,
    this.snippetChars = 900,
    this.allowCloudTextbook = true,
    this.syntheticOnly = false,
    this.enableRerank = false,
  });

  /// 最多补充检索次数（不含初次）
  final int maxSupplements;

  /// 送入 prompt 的证据总条数上限，对齐内置 `ai_search_result_count` 默认 12。
  /// **按需选取，不强行凑满**：只取通过初筛的证据，不为填满上限而放宽阈值。
  final int maxEvidence;

  /// 教材证据条数上限，对齐内置 `ai_search_textbook_count` 默认 8。
  final int maxTextbookEvidence;

  /// 题库证据条数上限，对齐内置 `result_count - textbook_count` 默认 4。
  final int maxQuestionEvidence;

  /// 初筛阈值，低于此值丢弃
  final double minRelevance;

  final int snippetChars;

  /// 云端教材是否允许检索并外发给第三方模型。
  ///
  /// 默认开启：教材检索与引用是内置 AI 的既有能力，第三方替换必须对齐。
  /// 外发范围限定为**清洗后的文本片段**（900 字/条），不含 PDF、页图与坐标明细；
  /// 用户可在设置页关闭，关闭后只走本地题库证据。
  final bool allowCloudTextbook;

  /// 为 true 时只使用合成片段（外发链路验证用）
  final bool syntheticOnly;

  /// 检索后是否启用证据重排序与充分性选取。
  ///
  /// 默认关闭以保持既有契约；生产装配（第三方 AI 搜索与教学路径）显式开启。
  /// 开启后：核心教材优先、跨学科按需补充、证据充分即停止、不强制填满。
  final bool enableRerank;
}

class QixueEvidenceRetriever {
  QixueEvidenceRetriever({
    required this.textbook,
    this.questionSearch,
    this.options = const QixueRetrievalOptions(),
    this.settingsManaged = false,
  });

  /// 为 true 时，检索配置由客户端每轮按用户设置刷新（生产装配）。
  /// 为 false 时保留调用方显式给定的配置（测试注入 / 自定义装配）。
  final bool settingsManaged;

  /// 按新配置重建检索器（复用同一教材网关与题库回调，不新建任何资源）。
  /// 用于每轮提问前按当前设置（外发授权、证据预算）刷新配置。
  QixueEvidenceRetriever withOptions(QixueRetrievalOptions newOptions) =>
      QixueEvidenceRetriever(
        textbook: textbook,
        questionSearch: questionSearch,
        options: newOptions,
        settingsManaged: settingsManaged,
      );

  /// 本地题库检索：直接复用 QuestionSearchRepository.loadPage，
  /// 不自行实现 SQL，避免与上游检索行为产生差异。
  ///
  /// 只读题库 SQLite，不调用任何生成模型。
  ///
  /// 上游 loadPage 是 `LIKE '%term%'` 整串包含匹配：自然语言长问句
  /// （如「细胞膜流动镶嵌模型中，磷脂双分子层的作用是什么？」）整句必然落空。
  /// 真机 r10 实测：question_queries=1 但 raw_hits=0，证据未注入，模型只能裸答。
  /// 因此降级为多候选词检索：先整句与标点子句，无命中再走 3/2 字滑窗，
  /// 滑窗粒度与 keywordCoverage 同源，保证「检索到了」与「相关性初筛」口径一致。
  static Future<List<Map<String, String>>> searchQuestionBank(
    QuestionSearchRepository repo,
    String keyword,
  ) async {
    final term = keyword.trim();
    if (term.isEmpty) return const [];
    try {
      final banks = await repo.listSearchBanks();
      final offsets = {for (final b in banks) b.bankId: 0};
      return await searchWithTerms(
        (t) async {
          final page = await repo.loadPage(t, offsets);
          final rows = <Map<String, String>>[];
          for (final results in page.values) {
            for (final r in results) {
              final explain = r.explain ?? '';
              if (explain.isEmpty) continue;
              rows.add({
                'id': r.questionId,
                'title': r.title,
                'explain': explain,
              });
            }
          }
          return rows;
        },
        term,
      );
    } catch (e) {
      // 不静默吞异常：记录到统计，供调试定位断点
      _lastQuestionError = e.toString();
      return const [];
    }
  }

  /// 单次题库检索的候选条数安全上限。
  /// 真正的按来源限流在 [QixueEvidenceRetriever.retrieve] 里按
  /// [QixueRetrievalOptions.maxQuestionEvidence] 执行，这里只防内存膨胀。
  static const int maxQuestionEvidence = 12;

  /// 滑窗候选词上限：控制单次检索的 SQL 次数硬上限。
  /// 3 字 + 2 字滑窗对长问句会超过 40 个，这里给足覆盖；
  /// 实际扫描量由 [searchWithTerms] 的「够数即停」控制。
  static const int maxQuestionTerms = 48;

  /// 多候选词检索 + 按 questionId 去重 + 按命中候选词次数降序。
  ///
  /// 抽成接收 [probe] 的纯逻辑，便于在不依赖真实 SQLite 的情况下断言降级行为。
  static Future<List<Map<String, String>>> searchWithTerms(
    Future<List<Map<String, String>>> Function(String term) probe,
    String keyword,
  ) async {
    final term = keyword.trim();
    if (term.isEmpty) return const [];

    final rows = <String, Map<String, String>>{};
    final hits = <String, int>{};

    Future<void> run(List<String> terms, {bool stopWhenEnough = false}) async {
      for (final t in terms) {
        for (final row in await probe(t)) {
          final id = row['id'] ?? '';
          if (id.isEmpty) continue;
          rows.putIfAbsent(id, () => row);
          hits[id] = (hits[id] ?? 0) + 1;
        }
        // 滑窗层够数即停：再跑只会增加全表扫描，证据已由后续相关性初筛收敛
        if (stopWhenEnough && rows.length >= maxQuestionEvidence) return;
      }
    }

    // 精确层：整句与标点子句。短关键词场景一次即命中，不额外扫描。
    await run(preciseQuestionTerms(term));
    // 滑窗层：仅在精确层无命中时启用，避免短词场景多做无谓的 LIKE 全表扫描。
    if (rows.isEmpty) {
      await run(gramQuestionTerms(term), stopWhenEnough: true);
    }

    final ids = rows.keys.toList()
      ..sort((a, b) {
        final byHits = (hits[b] ?? 0).compareTo(hits[a] ?? 0);
        return byHits != 0 ? byHits : a.compareTo(b);
      });
    return ids.take(maxQuestionEvidence).map((id) => rows[id]!).toList();
  }

  /// 补充检索关键词（对应内置「问题改写」设置）。
  ///
  /// 内置由服务端用查询改写模型生成；第三方路径不额外调用生成模型，
  /// 避免多一次请求与 Token 消耗，改用标点子句作为补充检索词。
  /// 只在问题改写开启时使用，最多 [max] 个。
  ///
  /// 问题没有标点时子句为空（真机 r14 实测「内源性与外源性凝血途径的启动差异」
  /// 导致 supplement_rounds=0，改写设置形同未生效），此时退回 3 字滑窗。
  static List<String> supplementKeywordsFor(String query, {int max = 2}) {
    final q = query.trim();
    if (q.isEmpty) return const [];
    // preciseQuestionTerms 首项是整句（初次检索已用），其余为子句
    final clauses = preciseQuestionTerms(q).skip(1).toList();
    if (clauses.isNotEmpty) return clauses.take(max).toList();
    return gramQuestionTerms(q).where((t) => t.length >= 3).take(max).toList();
  }

  /// 精确层候选词：整句 + 按标点切分的子句（长度 ≥ 2，长子句优先）。
  static List<String> preciseQuestionTerms(String keyword) {
    final q = keyword.trim();
    if (q.isEmpty) return const [];
    final out = <String>[q];
    final seen = <String>{q};
    final clauses = q
        .replaceAll(RegExp(r'''[\s，。？！、；：,.;:?!（）()【】\[\]「」“”"'—-]+'''), ' ')
        .split(' ')
        .where((s) => s.length >= 2)
        .toList()
      ..sort((a, b) => b.length.compareTo(a.length));
    for (final c in clauses) {
      if (seen.add(c)) out.add(c);
    }
    return out;
  }

  /// 滑窗层候选词：3 字滑窗（术语粒度）优先，2 字滑窗兜底。
  static List<String> gramQuestionTerms(String keyword) {
    final q = keyword.trim();
    if (q.isEmpty) return const [];
    final out = <String>[];
    final seen = <String>{};
    void add(String t) {
      if (seen.add(t)) out.add(t);
    }

    for (var i = 0; i + 3 <= q.length; i++) {
      add(q.substring(i, i + 3));
    }
    for (var i = 0; i + 2 <= q.length; i++) {
      add(q.substring(i, i + 2));
    }
    return out.take(maxQuestionTerms).toList();
  }

  /// 最近一次题库检索异常（调试用）
  static String? _lastQuestionError;
  static String? get lastQuestionError => _lastQuestionError;

  final TextbookGateway textbook;

  /// 本地题库检索回调：返回 (questionId, title, explain) 三元组。
  /// 由调用方注入，避免本层直接依赖数据库管理器。
  final Future<List<Map<String, String>>> Function(String keyword)?
      questionSearch;

  final QixueRetrievalOptions options;

  /// 合成片段：用于在云端教材授权未确认时验证外发链路。
  /// 内容为虚构教学示例，不对应任何真实教材页码。
  static const List<QixueEvidence> syntheticSamples = [
    QixueEvidence(
      kind: 'textbook',
      title: '合成示例：细胞膜结构',
      bookTitle: '合成教材（链路验证用）',
      bookId: 'syn-book-1',
      sourceVersion: 'syn-v1',
      printedPage: '12',
      pdfPage: 20,
      sourceIds: ['syn-0001'],
      snippet:
          '【合成片段，仅用于验证证据注入链路，不对应真实教材】'
          '流动镶嵌模型认为磷脂双分子层构成膜的基本骨架，'
          '蛋白质镶嵌其中并可移动；胆固醇调节膜流动性而非使其刚性化。',
    ),
    QixueEvidence(
      kind: 'question',
      title: '合成示例：跨膜运输方式',
      questionId: 'SYN-DEMO-2',
      sourceIds: ['syn-0002'],
      snippet:
          '【合成片段，仅用于验证证据注入链路】'
          '单纯扩散、易化扩散、主动转运属于跨膜运输；'
          '胞吞作用属于膜泡运输，不属于跨膜运输。',
    ),
  ];

  /// 关键词覆盖率初筛。
  ///
  /// 只用于排序与截断，**不是**最终相关性评分：
  /// 医学同义词、缩写、相似疾病干扰需要模型在 prompt 内自行判断。
  static double keywordCoverage(String query, String text) {
    if (query.isEmpty || text.isEmpty) return 0;
    final q = query.toLowerCase();
    final t = text.toLowerCase();

    // 中文没有空格，整句会被当成一个 term，命中率恒为 0/1。
    // 因此统一用 2 字滑窗（CJK 友好的粗粒度匹配）。
    // 英文/缩写也按 2 字符滑窗，对短词足够，且不会因为分词失败而漏判。
    final grams = <String>{};
    for (var i = 0; i + 2 <= q.length; i++) {
      grams.add(q.substring(i, i + 2));
    }
    if (grams.isEmpty) {
      // 查询只有 1 个字符时退化为包含判断
      return t.contains(q) ? 1.0 : 0.0;
    }
    final hit = grams.where(t.contains).length;
    return hit / grams.length;
  }

  /// 检索主流程：初次检索 → 不足时最多补充 2 次 → 去重 → 初筛 → 截断
  Future<(List<QixueEvidence>, QixueRetrievalStats)> retrieve(
    String query, {
    List<String> supplementKeywords = const [],
    RerankContext? rerankContext,
  }) async {
    final stats = QixueRetrievalStats();
    final sw = Stopwatch()..start();
    final collected = <QixueEvidence>[];

    try {
      if (options.syntheticOnly) {
        final picked = List<QixueEvidence>.of(syntheticSamples);
        stats.afterDedup = picked.length;
        stats.afterFilter = picked.length;
        stats.contextChars = picked.fold<int>(
          0,
          (s, e) => s + e.snippet.length + e.citationTag.length,
        );
        stats.elapsedMs = sw.elapsedMilliseconds;
        return (picked, stats);
      }

      // ---- 初次检索 ----
      // 云端教材未授权外发时不检索：避免无效网络请求与配额消耗。
      // 用户主动查看教材走 TextbookSearchPage，不受此影响。
      if (options.allowCloudTextbook) {
        collected.addAll(await _searchTextbook(query, stats));
      }
      collected.addAll(await _searchQuestions(query, stats));

      // ---- 补充检索：只在有效证据不足时进行 ----
      //
      // 是否补检索只由「证据是否不足」决定（上面的 break 条件），
      // 不做「已有教材就永不补」的硬限制：首次证据充分时不重复检索、
      // 不浪费配额；证据不足或主题偏离时仍允许有限补检索（≤ maxSupplements）。
      var round = 0;
      for (final kw in supplementKeywords) {
        if (round >= options.maxSupplements) break;
        if (_effective(collected, query) >= options.maxEvidence) break;
        round++;
        stats.supplementRounds++;
        if (options.allowCloudTextbook) {
          collected.addAll(await _searchTextbook(kw, stats));
        }
        collected.addAll(await _searchQuestions(kw, stats));
      }

      // ---- 去重（bookId + sourceVersion + pdfPage）----
      final seen = <String>{};
      final deduped = <QixueEvidence>[];
      for (final e in collected) {
        if (seen.add(e.dedupKey)) deduped.add(e);
      }
      stats.afterDedup = deduped.length;

      // ---- 初筛 + 授权过滤 + 排序 ----
      //
      // 教材与题库的相关性判据不同：
      //   教材：云端检索引擎已按相关性排序返回，客户端不再做二次初筛。
      //         长问句的 2 字滑窗覆盖率会被稀释（如「内源性与外源性凝血途径」
      //         对「第三章 血液（二）凝血过程」只命中 1/10），会误杀服务端
      //         已判相关的片段，浪费已消耗的检索配额。
      //   题库：本地 LIKE 检索噪声大，保留关键词覆盖率初筛。
      final scored = <QixueEvidence>[];
      for (final e in deduped) {
        if (e.kind == 'textbook') {
          if (!options.allowCloudTextbook) continue;
          scored.add(_withRelevance(e, 1));
          continue;
        }
        final rel = keywordCoverage(query, '${e.title} ${e.snippet}');
        if (rel < options.minRelevance) continue;
        scored.add(_withRelevance(e, rel));
      }
      scored.sort((a, b) => b.relevance.compareTo(a.relevance));

      // 按需选取，不凑满：只取通过初筛的证据，并按来源分别限流，
      // 对齐内置 textbook_count / result_count 的预算口径。
      final picked = options.enableRerank
          ? _rerankPick(scored, query, rerankContext, stats)
          : _legacyPick(scored);
      stats.afterFilter = picked.length;
      // 脱敏调试日志：只记数量与 ID，不记证据正文
      QixueRetrievalDebug.log(
        query: query,
        stats: stats,
        evidenceIds: picked.map((e) => e.dedupKey).toList(),
      );
      stats.contextChars = picked.fold<int>(
        0,
        (s, e) => s + e.snippet.length + e.citationTag.length,
      );
      stats.elapsedMs = sw.elapsedMilliseconds;
      return (picked, stats);
    } catch (e) {
      stats.error = e.toString();
      stats.elapsedMs = sw.elapsedMilliseconds;
      QixueRetrievalDebug.log(query: query, stats: stats, evidenceIds: const []);
      // 检索失败返回空证据，交给上层明确告知模型「无依据」，不静默编造
      return (const <QixueEvidence>[], stats);
    }
  }

  /// 既有选取口径：保持服务端顺序 + 按来源限流（enableRerank=false 时使用）
  List<QixueEvidence> _legacyPick(List<QixueEvidence> scored) {
    final picked = <QixueEvidence>[];
    var textbookPicked = 0;
    var questionPicked = 0;
    for (final e in scored) {
      if (picked.length >= options.maxEvidence) break;
      if (e.kind == 'textbook') {
        if (textbookPicked >= options.maxTextbookEvidence) continue;
        textbookPicked++;
      } else {
        if (questionPicked >= options.maxQuestionEvidence) continue;
        questionPicked++;
      }
      picked.add(e);
    }
    return picked;
  }

  /// 重排序选取：核心教材优先、跨学科按需补充、证据充分即停止
  List<QixueEvidence> _rerankPick(
    List<QixueEvidence> scored,
    String query,
    RerankContext? context,
    QixueRetrievalStats stats,
  ) {
    final ctx = context ??
        RerankContext(
          query: query,
          intent: QixueEvidenceReranker.inferIntent(query),
        );
    final reranked = QixueEvidenceReranker.rerank(scored, ctx);
    final suff = QixueEvidenceReranker.judge(reranked, ctx);
    final selected = QixueEvidenceReranker.select(
      reranked,
      maxTextbook: options.maxTextbookEvidence,
      maxQuestion: options.maxQuestionEvidence,
      maxTotal: options.maxEvidence,
      context: ctx,
    );
    stats.rerankApplied = true;
    stats.sufficiency = {
      'sufficient': suff.sufficient,
      'qualified': suff.qualifiedCount,
      'core_textbook': suff.coreTextbookCount,
      'key_term_coverage':
          double.parse(suff.keyTermCoverage.toStringAsFixed(3)),
    };
    return selected.map((s) => s.evidence).toList(growable: false);
  }

  QixueEvidence _withRelevance(QixueEvidence e, double rel) => QixueEvidence(
        kind: e.kind,
        title: e.title,
        snippet: e.snippet,
        bookId: e.bookId,
        bookTitle: e.bookTitle,
        sourceVersion: e.sourceVersion,
        edition: e.edition,
        printedPage: e.printedPage,
        pdfPage: e.pdfPage,
        imageKey: e.imageKey,
        pageCount: e.pageCount,
        sourceIds: e.sourceIds,
        questionId: e.questionId,
        needsReview: e.needsReview,
        relevance: rel,
      );

  int _effective(List<QixueEvidence> list, String query) => list.where((e) {
        // 教材由云端按相关性排序，不做客户端覆盖率判断（与初筛口径一致）
        if (e.kind == 'textbook') return true;
        return keywordCoverage(query, '${e.title} ${e.snippet}') >=
            options.minRelevance;
      }).length;

  Future<List<QixueEvidence>> _searchTextbook(
    String query,
    QixueRetrievalStats stats,
  ) async {
    final out = <QixueEvidence>[];
    try {
      stats.textbookRequests++;
      final r = await textbook.search(query);
      stats.rawHits += r.items.length;
      for (final hit in r.items) {
        final c = hit.citation;
        out.add(QixueEvidence(
          kind: 'textbook',
          title: c.title,
          snippet: hit.snippet.length > options.snippetChars
              ? hit.snippet.substring(0, options.snippetChars)
              : hit.snippet,
          bookId: c.bookId,
          bookTitle: c.bookTitle,
          sourceVersion: c.sourceVersion,
          edition: c.edition,
          printedPage: c.printedPage,
          pdfPage: c.pdfPage,
          imageKey: c.imageKey,
          pageCount: c.pageCount,
          sourceIds: c.sourceIds,
          needsReview: c.needsReview,
        ));
      }
    } catch (e) {
      // 教材服务不可用不阻断题库证据：单一来源失败必须隔离，
      // 否则会连带拖垮整个检索链路。
      stats.textbookError = e.toString();
    }
    return out;
  }

  Future<List<QixueEvidence>> _searchQuestions(
    String query,
    QixueRetrievalStats stats,
  ) async {
    final fn = questionSearch;
    if (fn == null) return const [];
    try {
      stats.questionQueries++;
      final rows = await fn(query);
      final out = <QixueEvidence>[];
      for (final row in rows) {
        final explain = row['explain'] ?? '';
        if (explain.isEmpty) continue;
        out.add(QixueEvidence(
          kind: 'question',
          title: row['title'] ?? '',
          questionId: row['id'] ?? '',
          snippet: explain.length > options.snippetChars
              ? explain.substring(0, options.snippetChars)
              : explain,
          sourceIds: [row['id'] ?? ''],
        ));
      }
      stats.rawHits += out.length;
      // 回调内部异常（searchQuestionBank 内部 catch 的）上浮到统计，
      // 否则断点无法定位。
      if (out.isEmpty && lastQuestionError != null) {
        stats.questionError = lastQuestionError;
        _lastQuestionError = null;
      }
      return out;
    } catch (e) {
      stats.questionError = e.toString();
      return const [];
    }
  }

  /// 组装证据 prompt。
  ///
  /// 每条证据带编号与来源标注，让模型能自行判断该不该引用；
  /// 明确禁止编造引用。
  static String buildEvidencePrompt(
    String question,
    List<QixueEvidence> evidence, {
    bool synthetic = false,
  }) {
    if (evidence.isEmpty) {
      return '用户问题：$question\n\n'
          '当前没有可用的检索证据。请直接回答，并明确说明你没有教材或题库依据，'
          '不要编造任何引用、页码或教材名称。';
    }
    final b = StringBuffer();
    b.writeln('用户问题：$question');
    b.writeln();
    b.writeln('以下是检索到的证据${synthetic ? '（合成片段，仅用于链路验证）' : ''}。');
    b.writeln('引用规则：');
    b.writeln('1. 只能引用下面列出的证据，用 [编号] 标注来源');
    b.writeln('2. 证据与问题不相关时不要引用，也不要为了凑数而引用');
    b.writeln('3. 严禁编造证据中不存在的教材名称、页码或结论');
    b.writeln('4. 证据不足以回答时，明确说明缺什么');
    b.writeln();
    for (var i = 0; i < evidence.length; i++) {
      final e = evidence[i];
      b.writeln('[${i + 1}] 来源：${e.citationTag}'
          '${e.edition.isNotEmpty ? '（${e.edition}）' : ''}');
      if (e.title.isNotEmpty) b.writeln('标题：${e.title}');
      b.writeln('内容：${e.snippet}');
      b.writeln();
    }
    return b.toString();
  }

  /// 把证据转成引用列表，复用现有 AiCitation
  static List<AiCitation> toCitations(List<QixueEvidence> evidence) {
    return [
      for (var i = 0; i < evidence.length; i++) evidence[i].toCitation(i + 1),
    ];
  }

  /// 统计 JSON，便于日志与验收
  static String statsJson(QixueRetrievalStats s) => jsonEncode(s.toJson());
}


/// 检索调试日志（脱敏）。
///
/// 只输出数量、耗时与证据身份，不输出证据正文、用户问题原文或 API Key。
/// 走 debugPrint，release 下不展示在 UI，仅用于定位链路断点。
class QixueRetrievalDebug {
  static const String prefsKey = 'qixue_retrieval_debug';

  /// 写入最近一次检索统计（脱敏），供详情入口与排查读取。
  /// release 下 debugPrint 会被 tree-shake，因此同时落 prefs。
  static Future<void> persist(
    QixueRetrievalStats stats,
    List<String> evidenceIds,
  ) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        prefsKey,
        jsonEncode({
          ...stats.toJson(),
          'ids': evidenceIds,
          'at_ms': DateTime.now().millisecondsSinceEpoch,
        }),
      );
    } catch (_) {
      // 调试信息写入失败不影响主流程
    }
  }

  static void log({
    required String query,
    required QixueRetrievalStats stats,
    required List<String> evidenceIds,
  }) {
    unawaited(persist(stats, evidenceIds));
    final parts = <String>[
      'q_len=${query.length}',
      'tb_req=${stats.textbookRequests}',
      'q_req=${stats.questionQueries}',
      'supp=${stats.supplementRounds}',
      'raw=${stats.rawHits}',
      'dedup=${stats.afterDedup}',
      'filter=${stats.afterFilter}',
      'ctx_chars=${stats.contextChars}',
      'ms=${stats.elapsedMs}',
      if (stats.textbookError != null) 'tb_err=yes',
      if (stats.questionError != null) 'q_err=yes',
      if (stats.error != null) 'fatal=yes',
      'ids=${evidenceIds.join(",")}',
    ];
    debugPrint('[qixue-retrieval] ${parts.join(" ")}');
  }
}

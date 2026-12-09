// 真实教材检索评测集：优化前后对比（用真实实现跑真实检索结果）
//
// 评测集来源：artifacts/evidence_eval/raw/*.json
//   由 collect.py 调用生产后端 /v1/textbooks/search 采集（10 个 query、99 条真实证据）。
//   原始 items 只含 900 字注入片段与页码元数据，不含整页文本。
//
// 对比口径：
//   baseline  = 服务端顺序 + 按来源限流（enableRerank=false 的既有行为）
//   optimized = 重排序（学科相关性 / 片段相关性 / 意图 / 相邻页）+ 充分性选取
//
// 指标：核心教材首位命中、核心教材条数、跨学科噪声、注入字数、证据条数。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yibubang/services/qixue_evidence_reranker.dart';
import 'package:yibubang/services/qixue_evidence_retriever.dart';

const String evalDir = '/workspace/qixue-lab/artifacts/evidence_eval';

class EvalRow {
  EvalRow(this.id, this.question, this.expected);
  final String id;
  final String question;
  final List<String> expected;

  int baseCount = 0;
  int optCount = 0;
  bool baseCoreTop1 = false;
  bool optCoreTop1 = false;
  int baseCore = 0;
  int optCore = 0;
  int baseCross = 0;
  int optCross = 0;
  int baseChars = 0;
  int optChars = 0;
  bool sufficient = false;
  double coverage = 0;
}

QixueEvidence fromItem(Map<String, dynamic> it) => QixueEvidence(
      kind: (it['kind'] as String?) ?? 'textbook',
      title: (it['title'] as String?) ?? '',
      snippet: (it['snippet'] as String?) ?? '',
      bookId: (it['book_id'] as String?) ?? '',
      bookTitle: (it['book_title'] as String?) ?? '',
      sourceVersion: (it['source_version'] as String?) ?? '',
      edition: (it['edition'] as String?) ?? '',
      printedPage: (it['printed_page'] as String?) ?? '',
      pdfPage: (it['pdf_page'] as num?)?.toInt() ?? 0,
      imageKey: (it['image_key'] as String?) ?? '',
      pageCount: (it['page_count'] as num?)?.toInt() ?? 0,
      sourceIds: [
        for (final s in (it['source_ids'] as List? ?? const [])) s.toString(),
      ],
      questionId: (it['question_id'] as String?) ?? '',
      needsReview: it['needs_review'] == true,
      relevance: 1,
    );

bool isExpected(String bookTitle, List<String> expected) {
  for (final e in expected) {
    if (bookTitle.contains(e) || e.contains(bookTitle)) return true;
  }
  return false;
}

void main() {
  test('真实检索评测集：优化前后对比', () {
    final rawDir = Directory('$evalDir/raw');
    if (!rawDir.existsSync()) {
      markTestSkipped('评测集不存在：$evalDir/raw');
      return;
    }

    final files = rawDir
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.json'))
        .toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    expect(files, isNotEmpty);

    final rows = <EvalRow>[];
    for (final f in files) {
      final data = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
      final row = EvalRow(
        data['id'] as String,
        data['question'] as String,
        [
          for (final e in (data['expected_subjects'] as List? ?? const []))
            e.toString(),
        ],
      );
      final items = [
        for (final it in (data['items'] as List? ?? const []))
          fromItem(Map<String, dynamic>.from(it as Map)),
      ];

      final ctx = RerankContext(
        query: row.question,
        intent: QixueEvidenceReranker.inferIntent(row.question),
        subjectHints: row.expected,
      );

      // baseline：服务端顺序 + 教材上限 8
      final baseScored = QixueEvidenceReranker.rerank(
        items,
        ctx.copyWith(preserveServerOrder: true),
      ).take(8).toList();
      // optimized：重排序 + 充分性选取
      final optScored = QixueEvidenceReranker.rerank(items, ctx);
      final suff = QixueEvidenceReranker.judge(optScored, ctx);
      final optPicked = QixueEvidenceReranker.select(
        optScored,
        maxTextbook: 8,
        maxQuestion: 0,
        maxTotal: 12,
        context: ctx,
      );

      row.baseCount = baseScored.length;
      row.optCount = optPicked.length;
      row.baseCoreTop1 = baseScored.isNotEmpty &&
          isExpected(baseScored.first.evidence.bookTitle, row.expected);
      row.optCoreTop1 = optPicked.isNotEmpty &&
          isExpected(optPicked.first.evidence.bookTitle, row.expected);
      row.baseCore = baseScored
          .where((s) => isExpected(s.evidence.bookTitle, row.expected))
          .length;
      row.optCore = optPicked
          .where((s) => isExpected(s.evidence.bookTitle, row.expected))
          .length;
      row.baseCross = baseScored.where((s) => s.score.subject <= 0.3).length;
      row.optCross = optPicked.where((s) => s.score.subject <= 0.3).length;
      row.baseChars =
          baseScored.fold<int>(0, (a, s) => a + s.evidence.snippet.length);
      row.optChars =
          optPicked.fold<int>(0, (a, s) => a + s.evidence.snippet.length);
      row.sufficient = suff.sufficient;
      row.coverage = suff.keyTermCoverage;
      rows.add(row);
    }

    final n = rows.length;
    double avg(int Function(EvalRow r) f) =>
        rows.fold<int>(0, (a, r) => a + f(r)) / n;

    final baseTop1 = avg((r) => r.baseCoreTop1 ? 1 : 0);
    final optTop1 = avg((r) => r.optCoreTop1 ? 1 : 0);
    final baseCore = avg((r) => r.baseCore);
    final optCore = avg((r) => r.optCore);
    final baseCross = avg((r) => r.baseCross);
    final optCross = avg((r) => r.optCross);
    final baseChars = avg((r) => r.baseChars);
    final optChars = avg((r) => r.optChars);
    final baseCount = avg((r) => r.baseCount);
    final optCount = avg((r) => r.optCount);

    final report = StringBuffer();
    report.writeln('# 真实检索评测集 · 优化前后对比');
    report.writeln();
    report.writeln('- 样本：$n 个 query，真实教材检索结果（生产后端 /v1/textbooks/search）');
    report.writeln('- baseline：服务端顺序 + 教材上限 8');
    report.writeln('- optimized：学科相关性重排序 + 充分性选取（充分即停）');
    report.writeln();
    report.writeln('| 指标 | baseline | optimized | 变化 |');
    report.writeln('|---|---|---|---|');
    report.writeln('| 核心教材首位命中 | ${(baseTop1 * 100).toStringAsFixed(0)}% '
        '| ${(optTop1 * 100).toStringAsFixed(0)}% '
        '| ${((optTop1 - baseTop1) * 100).toStringAsFixed(0)}pp |');
    report.writeln('| 核心教材条数（均值） | ${baseCore.toStringAsFixed(2)} '
        '| ${optCore.toStringAsFixed(2)} '
        '| ${(optCore - baseCore).toStringAsFixed(2)} |');
    report.writeln('| 跨学科噪声条数 | ${baseCross.toStringAsFixed(2)} '
        '| ${optCross.toStringAsFixed(2)} '
        '| ${(optCross - baseCross).toStringAsFixed(2)} |');
    report.writeln('| 注入字数（Token 代理） | ${baseChars.toStringAsFixed(0)} '
        '| ${optChars.toStringAsFixed(0)} '
        '| ${(optChars - baseChars).toStringAsFixed(0)} |');
    report.writeln('| 证据条数 | ${baseCount.toStringAsFixed(2)} '
        '| ${optCount.toStringAsFixed(2)} '
        '| ${(optCount - baseCount).toStringAsFixed(2)} |');
    report.writeln();
    report.writeln('## 逐题明细');
    report.writeln();
    report.writeln('| query | 期望学科 | base首位 | opt首位 | base核心/条数 '
        '| opt核心/条数 | base噪声 | opt噪声 | base字数 | opt字数 | 充分 |');
    report.writeln('|---|---|---|---|---|---|---|---|---|---|---|');
    for (final r in rows) {
      report.writeln('| ${r.id} | ${r.expected.join("/")} '
          '| ${r.baseCoreTop1 ? "✓" : "✗"} | ${r.optCoreTop1 ? "✓" : "✗"} '
          '| ${r.baseCore}/${r.baseCount} | ${r.optCore}/${r.optCount} '
          '| ${r.baseCross} | ${r.optCross} '
          '| ${r.baseChars} | ${r.optChars} | ${r.sufficient ? "是" : "否"} |');
    }

    File('$evalDir/report.md').writeAsStringSync(report.toString());
    File('$evalDir/report.json').writeAsStringSync(
      jsonEncode({
        'samples': n,
        'baseline': {
          'core_top1': baseTop1,
          'core_count': baseCore,
          'cross_noise': baseCross,
          'context_chars': baseChars,
          'evidence_count': baseCount,
        },
        'optimized': {
          'core_top1': optTop1,
          'core_count': optCore,
          'cross_noise': optCross,
          'context_chars': optChars,
          'evidence_count': optCount,
        },
        'rows': [
          for (final r in rows)
            {
              'id': r.id,
              'expected': r.expected,
              'base_top1': r.baseCoreTop1,
              'opt_top1': r.optCoreTop1,
              'base_core': r.baseCore,
              'opt_core': r.optCore,
              'base_count': r.baseCount,
              'opt_count': r.optCount,
              'base_cross': r.baseCross,
              'opt_cross': r.optCross,
              'base_chars': r.baseChars,
              'opt_chars': r.optChars,
              'sufficient': r.sufficient,
            },
        ],
      }),
    );

    // 优化不劣于基线
    expect(optTop1, greaterThanOrEqualTo(baseTop1), reason: '核心教材首位命中不得下降');
    expect(optCross, lessThanOrEqualTo(baseCross), reason: '跨学科噪声不得增加');
    expect(optChars, lessThanOrEqualTo(baseChars), reason: '注入字数不得增加');
    expect(
      optCore / optCount,
      greaterThanOrEqualTo(baseCore / baseCount),
      reason: '核心教材占比不得下降',
    );
    expect(optCore, greaterThanOrEqualTo(3), reason: '不得因过度截断导致核心证据不足');
  });
}

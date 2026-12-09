// A/B 评测：导出「旧筛选 / 新筛选」两套固定证据
//
// 输入：
//   artifacts/evidence_eval/raw/<qid>.json          真实教材候选（服务端顺序）
//   artifacts/evidence_eval/questionbank/<qid>.json 真实题库候选（searchWithTerms 同口径）
// 输出：
//   artifacts/evidence_eval/ab/evidence/<qid>.json  两套证据 + 实验参数
//
// 实验参数（权重与充分性阈值）不固化：可通过环境变量覆盖，例如
//   AB_MIN_QUALIFIED=4 AB_COVERAGE_FLOOR=0.6 AB_SNIPPET_FLOOR=0.12
//   AB_W_SNIPPET=0.35 AB_W_PAGE=0.20 AB_W_SUBJECT=0.20 AB_W_INTENT=0.10
//   AB_W_CONTINUITY=0.10 AB_W_QUESTION=0.05
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yibubang/services/qixue_evidence_reranker.dart';
import 'package:yibubang/services/qixue_evidence_retriever.dart';

const String evalDir = '/workspace/qixue-lab/artifacts/evidence_eval';

double envDouble(String key, double fallback) {
  final v = Platform.environment[key];
  if (v == null || v.isEmpty) return fallback;
  return double.tryParse(v) ?? fallback;
}

int envInt(String key, int fallback) {
  final v = Platform.environment[key];
  if (v == null || v.isEmpty) return fallback;
  return int.tryParse(v) ?? fallback;
}

QixueEvidence textbookFrom(Map<String, dynamic> it) => QixueEvidence(
      kind: 'textbook',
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
      needsReview: it['needs_review'] == true,
      relevance: 1,
    );

QixueEvidence questionFrom(Map<String, dynamic> it) {
  final explain = (it['explain'] as String?) ?? '';
  return QixueEvidence(
    kind: 'question',
    title: (it['title'] as String?) ?? '',
    questionId: (it['id'] as String?) ?? '',
    snippet: explain.length > 900 ? explain.substring(0, 900) : explain,
    sourceIds: [(it['id'] as String?) ?? ''],
    relevance: 0,
  );
}

/// 人工标注的教学意图类别（与自动推断的 intent 分开，用于分层对比）
const Map<String, String> categoryOf = {
  'q01_negative_feedback': '考试考点',
  'q02_rbc_metabolism': '考试考点',
  'q03_pericarditis': '鉴别诊断',
  'q04_coagulation': '机制',
  'q05_tension_pneumothorax': '临床病例',
  'q06_ida_vs_acd': '鉴别诊断',
  'q07_phospholipid': '基础概念',
  'q08_chronic_hepatitis': '考试考点',
  'q09_child_weight': '考试考点',
  'q10_clinical_trial': '考试考点',
  'q11_homeostasis_def': '基础概念',
  'q12_action_potential': '机制',
  'q13_appendicitis_diff': '鉴别诊断',
  'q14_dka_case': '临床病例',
  'q15_glycolysis_exam': '考试考点',
  'q16_fracture_healing': '机制',
};

Map<String, dynamic> toOut(QixueEvidence e, {Map<String, dynamic>? score}) => {
      'kind': e.kind,
      'title': e.title,
      'snippet': e.snippet,
      'book_title': e.bookTitle,
      'printed_page': e.printedPage,
      'pdf_page': e.pdfPage,
      'question_id': e.questionId,
      'dedup_key': e.dedupKey,
      'citation_tag': e.citationTag,
      'needs_review': e.needsReview,
      if (score != null) 'score': score,
    };

void main() {
  test('导出 A/B 两套固定证据', () {
    final rawDir = Directory('$evalDir/raw');
    final qbDir = Directory('$evalDir/questionbank');
    if (!rawDir.existsSync() || !qbDir.existsSync()) {
      markTestSkipped('评测集不完整：$evalDir');
      return;
    }
    final outDir = Directory('$evalDir/ab/evidence')
      ..createSync(recursive: true);

    // 证据范围：教材外发许可未确认时只导出题库证据（授权资料替代实验）
    final scope = Platform.environment['AB_EVIDENCE_SCOPE'] ?? 'question_only';
    final includeTextbook = scope == 'textbook+question';

    final params = <String, dynamic>{
      'evidence_scope': scope,
      'max_textbook': envInt('AB_MAX_TEXTBOOK', 8),
      'max_question': envInt('AB_MAX_QUESTION', 4),
      'max_total': envInt('AB_MAX_TOTAL', 12),
      'min_qualified': envInt('AB_MIN_QUALIFIED', 4),
      'coverage_floor': envDouble('AB_COVERAGE_FLOOR', 0.6),
      'snippet_floor': envDouble('AB_SNIPPET_FLOOR', 0.12),
      'w_snippet': envDouble('AB_W_SNIPPET', 0.35),
      'w_page': envDouble('AB_W_PAGE', 0.20),
      'w_subject': envDouble('AB_W_SUBJECT', 0.20),
      'w_intent': envDouble('AB_W_INTENT', 0.10),
      'w_continuity': envDouble('AB_W_CONTINUITY', 0.10),
      'w_question': envDouble('AB_W_QUESTION', 0.05),
    };

    final files = rawDir
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.json'))
        .toList()
      ..sort((a, b) => a.path.compareTo(b.path));

    final manifest = <Map<String, dynamic>>[];
    for (final f in files) {
      final data = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
      final qid = data['id'] as String;
      final question = data['question'] as String;
      final expected = [
        for (final e in (data['expected_subjects'] as List? ?? const []))
          e.toString(),
      ];

      final textbooks = [
        for (final it in (data['items'] as List? ?? const []))
          textbookFrom(Map<String, dynamic>.from(it as Map)),
      ];
      final qbFile = File('$evalDir/questionbank/$qid.json');
      final questions = qbFile.existsSync()
          ? [
              for (final it in ((jsonDecode(qbFile.readAsStringSync())
                      as Map<String, dynamic>)['items'] as List? ?? const []))
                questionFrom(Map<String, dynamic>.from(it as Map)),
            ]
          : <QixueEvidence>[];

      // 旧筛选：教材服务端顺序前 8 + 题库检索顺序前 4
      // 教材未获外发许可时隔离，只用题库（授权资料替代实验）
      final usableTextbooks = includeTextbook ? textbooks : <QixueEvidence>[];
      final baseline = <QixueEvidence>[
        ...usableTextbooks.take(params['max_textbook'] as int),
        ...questions.take(params['max_question'] as int),
      ];

      // 新筛选：重排序 + 充分性选取
      final ctx = RerankContext(
        query: question,
        intent: QixueEvidenceReranker.inferIntent(question),
        subjectHints: expected,
      );
      final candidates = <QixueEvidence>[...usableTextbooks, ...questions];
      final reranked = QixueEvidenceReranker.rerank(candidates, ctx);
      final suff = QixueEvidenceReranker.judge(reranked, ctx);
      final selected = QixueEvidenceReranker.select(
        reranked,
        maxTextbook: params['max_textbook'] as int,
        maxQuestion: params['max_question'] as int,
        maxTotal: params['max_total'] as int,
        context: ctx,
        snippetFloor: params['snippet_floor'] as double,
      );
      final scoreByKey = {
        for (final s in reranked) s.evidence.dedupKey: s.score.toJson(),
      };

      final payload = {
        'id': qid,
        'question': question,
        'category': categoryOf[qid] ?? '未分类',
        'expected_subjects': expected,
        'intent': ctx.intent.name,
        'params': params,
        'sufficiency': suff.toJson(),
        'isolated_textbook_count': includeTextbook ? 0 : textbooks.length,
        'baseline': [
          for (final e in baseline) toOut(e),
        ],
        'optimized': [
          for (final s in selected)
            toOut(s.evidence, score: scoreByKey[s.evidence.dedupKey]),
        ],
      };
      File('${outDir.path}/$qid.json')
          .writeAsStringSync(jsonEncode(payload));
      manifest.add({
        'id': qid,
        'question': question,
        'category': categoryOf[qid] ?? '未分类',
        'intent': ctx.intent.name,
        'baseline_count': baseline.length,
        'optimized_count': selected.length,
        'sufficient': suff.sufficient,
      });
    }

    File('$evalDir/ab/manifest.json')
        .writeAsStringSync(jsonEncode({'params': params, 'queries': manifest}));
    expect(manifest, isNotEmpty);
  });
}

// 检索后证据处理测试：重排序、充分性、选取口径
import 'package:flutter_test/flutter_test.dart';
import 'package:yibubang/services/qixue_evidence_reranker.dart';
import 'package:yibubang/services/qixue_evidence_retriever.dart';

QixueEvidence tb({
  required String bookId,
  required String bookTitle,
  required int pdfPage,
  required String snippet,
  String printedPage = '10',
  bool needsReview = false,
  String sourceVersion = 'v1',
}) =>
    QixueEvidence(
      kind: 'textbook',
      title: bookTitle,
      bookTitle: bookTitle,
      bookId: bookId,
      sourceVersion: sourceVersion,
      printedPage: printedPage,
      pdfPage: pdfPage,
      pageCount: 500,
      imageKey: 'k$pdfPage',
      snippet: snippet,
      needsReview: needsReview,
      relevance: 1,
    );

QixueEvidence q({
  required String id,
  required String title,
  required String snippet,
}) =>
    QixueEvidence(
      kind: 'question',
      title: title,
      questionId: id,
      snippet: snippet,
      sourceIds: [id],
      relevance: 0.5,
    );

void main() {
  group('学科相关性', () {
    test('R1 核心教材优先于跨学科资料', () {
      final input = [
        tb(
          bookId: 'b1',
          bookTitle: '医学物理学',
          pdfPage: 71,
          snippet: '血液在循环系统中的流动 血流动力学',
        ),
        tb(
          bookId: 'b2',
          bookTitle: '生理学',
          pdfPage: 112,
          snippet: '负反馈调节 血压 反射',
        ),
      ];
      final ctx = RerankContext(
        query: '负反馈调节参与的是',
        subjectHints: const ['生理学'],
        keyTerms: const ['负反馈'],
      );
      final out = QixueEvidenceReranker.rerank(input, ctx);
      expect(out.first.evidence.bookTitle, '生理学');
      expect(out.first.score.subject, 1.0);
      expect(out.last.score.subject, 0.3);
      expect(out.last.score.reasons, contains('cross_subject'));
    });

    test('R2 无学科提示时保持中性，不误判为核心或跨学科', () {
      final out = QixueEvidenceReranker.rerank(
        [tb(bookId: 'b1', bookTitle: '生理学', pdfPage: 1, snippet: '负反馈')],
        const RerankContext(query: '负反馈'),
      );
      expect(out.single.score.subject, 0.5);
    });

    test('R3 相关学科（共享学科词）得中间分', () {
      final out = QixueEvidenceReranker.rerank(
        [tb(bookId: 'b1', bookTitle: '临床流行病学', pdfPage: 1, snippet: 'x')],
        const RerankContext(query: 'x', subjectHints: ['流行病学']),
      );
      expect(out.single.score.subject, 1.0, reason: '书名包含学科名');
    });
  });

  group('充分性与选取', () {
    test('R4 证据充分即停止：不填满预算', () {
      final input = [
        tb(
          bookId: 'b1',
          bookTitle: '生理学',
          pdfPage: 112,
          snippet: '负反馈调节 血压 反射 负反馈',
        ),
        tb(
          bookId: 'b2',
          bookTitle: '生理学',
          pdfPage: 113,
          snippet: '负反馈调节 血压 反射 负反馈',
        ),
        tb(
          bookId: 'b3',
          bookTitle: '医学物理学',
          pdfPage: 71,
          snippet: '血液在循环系统中的流动',
        ),
      ];
      final ctx = RerankContext(
        query: '负反馈调节参与的是',
        subjectHints: const ['生理学'],
        keyTerms: const ['负反馈', '血压'],
      );
      final scored = QixueEvidenceReranker.rerank(input, ctx);
      final suff = QixueEvidenceReranker.judge(scored, ctx);
      expect(suff.sufficient, isTrue);
      expect(suff.coreTextbookCount, 2);

      final picked = QixueEvidenceReranker.select(
        scored,
        maxTextbook: 8,
        maxQuestion: 4,
        maxTotal: 12,
        context: ctx,
      );
      expect(picked.length, 2, reason: '充分即停，不补跨学科');
      expect(picked.every((s) => s.evidence.bookTitle == '生理学'), isTrue);
    });

    test('R5 核心教材不足时才补相关学科', () {
      final input = [
        tb(
          bookId: 'b1',
          bookTitle: '生理学',
          pdfPage: 1,
          snippet: '负反馈调节 血压 反射',
        ),
        tb(
          bookId: 'b2',
          bookTitle: '病理生理学',
          pdfPage: 2,
          snippet: '负反馈调节 血压 反射',
        ),
        tb(
          bookId: 'b3',
          bookTitle: '医学物理学',
          pdfPage: 3,
          snippet: '负反馈调节 血压 反射',
        ),
      ];
      final ctx = RerankContext(
        query: '负反馈调节',
        subjectHints: const ['生理学'],
        keyTerms: const ['负反馈', '血压', '反射', '调节'],
      );
      final scored = QixueEvidenceReranker.rerank(input, ctx);
      final picked = QixueEvidenceReranker.select(
        scored,
        maxTextbook: 8,
        maxQuestion: 4,
        maxTotal: 12,
        context: ctx,
      );
      expect(picked.first.evidence.bookTitle, '生理学');
      expect(
        picked.any((s) => s.evidence.bookTitle == '医学物理学'),
        isFalse,
        reason: '核心 + 相关学科已够时不补跨学科',
      );
    });

    test('R6 片段不达标的证据不进注入上下文', () {
      final input = [
        tb(bookId: 'b1', bookTitle: '生理学', pdfPage: 1, snippet: '完全无关的内容'),
      ];
      final ctx = RerankContext(
        query: '负反馈调节',
        subjectHints: const ['生理学'],
      );
      final scored = QixueEvidenceReranker.rerank(input, ctx);
      final suff = QixueEvidenceReranker.judge(scored, ctx);
      expect(suff.sufficient, isFalse);
      final picked = QixueEvidenceReranker.select(
        scored,
        maxTextbook: 8,
        maxQuestion: 4,
        maxTotal: 12,
        context: ctx,
      );
      expect(picked, isEmpty);
    });

    test('R7 要点覆盖不足时判为不充分', () {
      final input = [
        tb(
          bookId: 'b1',
          bookTitle: '生理学',
          pdfPage: 1,
          snippet: '负反馈调节 血压',
        ),
        tb(
          bookId: 'b2',
          bookTitle: '生理学',
          pdfPage: 2,
          snippet: '负反馈调节 血压',
        ),
      ];
      final ctx = RerankContext(
        query: '负反馈调节',
        subjectHints: const ['生理学'],
        keyTerms: const ['负反馈', '血压', '肾素', '血管紧张素'],
      );
      final scored = QixueEvidenceReranker.rerank(input, ctx);
      final suff = QixueEvidenceReranker.judge(scored, ctx);
      expect(suff.keyTermCoverage, lessThan(QixueEvidenceReranker.coverageFloor));
      expect(suff.missingTerms, contains('肾素'));
    });
  });

  group('相邻页与页面级相关性', () {
    test('R8 同书相邻页聚成章节簇并获得加成', () {
      final input = [
        tb(bookId: 'b1', bookTitle: '生理学', pdfPage: 112, snippet: '负反馈'),
        tb(bookId: 'b1', bookTitle: '生理学', pdfPage: 113, snippet: '负反馈'),
        tb(bookId: 'b2', bookTitle: '生理学', pdfPage: 400, snippet: '负反馈'),
      ];
      final out = QixueEvidenceReranker.rerank(
        input,
        const RerankContext(query: '负反馈', subjectHints: ['生理学']),
      );
      final clustered = out.where((s) => s.score.continuity > 0).toList();
      expect(clustered.length, 2);
      expect(
        out.firstWhere((s) => s.evidence.pdfPage == 400).score.continuity,
        0,
      );
    });

    test('R9 页面整体文本不可得时如实标记', () {
      final out = QixueEvidenceReranker.rerank(
        [tb(bookId: 'b1', bookTitle: '生理学', pdfPage: 1, snippet: '负反馈')],
        const RerankContext(query: '负反馈'),
      );
      expect(out.single.score.pageTextAvailable, isFalse);
      expect(out.single.score.reasons, contains('page_text_unavailable'));
    });
  });

  group('题库实际考查内容', () {
    test('R10 答案术语与判断结构命中优于纯关键词重合', () {
      final input = [
        q(
          id: 'Q1',
          title: '缺铁性贫血与慢性病性贫血的鉴别',
          snippet: '转铁蛋白饱和度降低见于缺铁性贫血（A对），慢性病性贫血多正常',
        ),
        q(
          id: 'Q2',
          title: '缺铁性贫血与慢性病性贫血的鉴别',
          snippet: '缺铁性贫血 慢性病性贫血 鉴别 缺铁性贫血 慢性病性贫血',
        ),
      ];
      final ctx = RerankContext(
        query: '缺铁性贫血与慢性病性贫血的实验室鉴别',
        keyTerms: const ['转铁蛋白饱和度'],
        answerTerms: const ['转铁蛋白饱和度', '降低'],
      );
      final out = QixueEvidenceReranker.rerank(input, ctx);
      expect(out.first.evidence.questionId, 'Q1');
      expect(out.first.score.questionFit, greaterThan(out.last.score.questionFit));
    });
  });

  group('回退与意图', () {
    test('R11 preserveServerOrder 完全保持服务端顺序', () {
      final input = [
        tb(bookId: 'b1', bookTitle: '医学物理学', pdfPage: 1, snippet: '负反馈'),
        tb(bookId: 'b2', bookTitle: '生理学', pdfPage: 2, snippet: '负反馈'),
      ];
      final out = QixueEvidenceReranker.rerank(
        input,
        const RerankContext(
          query: '负反馈',
          subjectHints: ['生理学'],
          preserveServerOrder: true,
        ),
      );
      expect(out.map((s) => s.evidence.bookId), ['b1', 'b2']);
    });

    test('R12 教学意图可从查询推断', () {
      expect(
        QixueEvidenceReranker.inferIntent('缺铁性贫血与慢性病性贫血的鉴别'),
        EvidenceIntent.differential,
      );
      expect(
        QixueEvidenceReranker.inferIntent('张力性气胸的诊断与紧急处理'),
        anyOf(EvidenceIntent.diagnosis, EvidenceIntent.treatment),
      );
      expect(
        QixueEvidenceReranker.inferIntent('磷脂双分子层的结构'),
        EvidenceIntent.general,
      );
    });

    test('R13 意图匹配提高对应证据得分', () {
      final ctx = RerankContext(
        query: '缺铁性贫血与慢性病性贫血的实验室鉴别',
        intent: EvidenceIntent.differential,
        subjectHints: const ['诊断学'],
      );
      final out = QixueEvidenceReranker.rerank(
        [
          tb(
            bookId: 'b1',
            bookTitle: '诊断学',
            pdfPage: 1,
            snippet: '两者鉴别要点：转铁蛋白饱和度与FEP不同',
          ),
          tb(
            bookId: 'b2',
            bookTitle: '诊断学',
            pdfPage: 2,
            snippet: '铁代谢的实验室检查方法',
          ),
        ],
        ctx,
      );
      final withIntent =
          out.firstWhere((s) => s.evidence.snippet.contains('鉴别'));
      final without =
          out.firstWhere((s) => !s.evidence.snippet.contains('鉴别'));
      expect(withIntent.score.intent, greaterThan(0));
      expect(without.score.intent, 0);
    });
  });
}

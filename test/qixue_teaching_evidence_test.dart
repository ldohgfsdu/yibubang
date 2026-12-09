// 教学证据达标判据测试：相关性 / 来源 / 定位 / 授权，不凑满
import 'package:flutter_test/flutter_test.dart';
import 'package:yibubang/models/ai_search.dart';
import 'package:yibubang/services/qixue_evidence_retriever.dart';
import 'package:yibubang/services/qixue_teaching_evidence.dart';
import 'package:yibubang/services/qixue_teaching_models.dart';
import 'package:yibubang/services/textbook_client.dart';

class _FakeTextbook extends TextbookGateway {
  _FakeTextbook(this.hits);

  final List<TextbookHit> hits;
  int searchCalls = 0;

  @override
  Future<List<Map<String, dynamic>>> books() async => const [];

  @override
  Future<TextbookResults> search(
    String query, {
    String bookId = '',
    String pageToken = '',
  }) async {
    searchCalls++;
    return TextbookResults(hits, '', const AiQuota(remaining: 10, day: '2026-12-09'));
  }

  @override
  Future<Map<String, dynamic>> page(AiCitation citation, int page) async =>
      const {};

  @override
  void dispose() {}
}

TextbookHit hit({
  String title = '内科学',
  String snippet = '缺铁性贫血 转铁蛋白饱和度 小细胞低色素',
  String bookId = 'tb_1',
  String sourceVersion = 'v1',
  int pdfPage = 578,
  bool needsReview = false,
}) =>
    TextbookHit(
      AiCitation(
        number: 1,
        questionId: '',
        title: title,
        kind: 'textbook',
        bookId: bookId,
        bookTitle: title,
        sourceVersion: sourceVersion,
        printedPage: '543',
        pdfPage: pdfPage,
        pageCount: 900,
        needsReview: needsReview,
      ),
      snippet,
    );

const query = '缺铁性贫血 转铁蛋白饱和度 鉴别';

TeachingPlan planOf({int textbookCap = 2, int questionCap = 1}) => TeachingPlan(
      band: TeachingBand.singleError,
      personalized: true,
      highConfidenceError: false,
      keepUnknown: false,
      action: '解释错误与正确依据',
      depth: TeachingDepth.l2,
      textbookCap: textbookCap,
      questionCap: questionCap,
      relatedCap: 0,
      maxChars: 300,
      budgetWeight: 3,
      reason: 'test',
    );

void main() {
  test('E1 needs_review 的教材来源被隔离', () async {
    final textbook = _FakeTextbook([hit(needsReview: true)]);
    final retriever = QixueEvidenceRetriever(
      textbook: textbook,
      options: const QixueRetrievalOptions(),
    );
    final bundle = await QixueTeachingEvidence.assemble(
      retriever: retriever,
      plan: planOf(),
      query: query,
      allowCloudTextbook: true,
    );
    expect(bundle.items, isEmpty);
    expect(bundle.isolated.single['reason'], 'needs_review');
  });

  test('E2 无法定位（缺页码 / 版本）被隔离', () async {
    final textbook = _FakeTextbook([hit(pdfPage: 0), hit(sourceVersion: '')]);
    final retriever = QixueEvidenceRetriever(
      textbook: textbook,
      options: const QixueRetrievalOptions(),
    );
    final bundle = await QixueTeachingEvidence.assemble(
      retriever: retriever,
      plan: planOf(),
      query: query,
      allowCloudTextbook: true,
    );
    expect(bundle.items, isEmpty);
    expect(
      bundle.isolated.map((e) => e['reason']),
      everyElement('not_locatable'),
    );
  });

  test('E3 授权关闭：不请求教材，且无教材证据', () async {
    final textbook = _FakeTextbook([hit()]);
    final retriever = QixueEvidenceRetriever(
      textbook: textbook,
      options: const QixueRetrievalOptions(),
    );
    final bundle = await QixueTeachingEvidence.assemble(
      retriever: retriever,
      plan: planOf(),
      query: query,
      allowCloudTextbook: false,
    );
    expect(textbook.searchCalls, 0);
    expect(bundle.textbookCount, 0);
  });

  test('E4 相关性不足的教材被隔离（教材在检索器内不做初筛）', () async {
    final textbook = _FakeTextbook([
      hit(title: '外科学', snippet: '胸部损伤 骨性胸廓'),
    ]);
    final retriever = QixueEvidenceRetriever(
      textbook: textbook,
      options: const QixueRetrievalOptions(),
    );
    final bundle = await QixueTeachingEvidence.assemble(
      retriever: retriever,
      plan: planOf(),
      query: query,
      allowCloudTextbook: true,
    );
    expect(bundle.items, isEmpty);
    expect(bundle.isolated.single['reason'], 'low_coverage');
  });

  test('E5 不凑满：达标条数少于上限时按实际取用', () async {
    // 两条必须落在不同页，否则去重键相同会被合并
    final textbook = _FakeTextbook([
      hit(pdfPage: 578),
      hit(title: '诊断学', snippet: '与本题无关的片段', pdfPage: 100),
    ]);
    final retriever = QixueEvidenceRetriever(
      textbook: textbook,
      options: const QixueRetrievalOptions(),
    );
    final bundle = await QixueTeachingEvidence.assemble(
      retriever: retriever,
      plan: planOf(textbookCap: 5),
      query: query,
      allowCloudTextbook: true,
    );
    expect(bundle.items.length, 1);
    expect(bundle.isolated.length, 1);
  });

  test('E6 条数是上限：达标条数多于上限时截断', () async {
    final textbook = _FakeTextbook([
      hit(pdfPage: 578),
      hit(title: '诊断学', snippet: '缺铁性贫血 转铁蛋白饱和度 鉴别', pdfPage: 100),
      hit(title: '血液病学', snippet: '缺铁性贫血 转铁蛋白饱和度 鉴别', pdfPage: 200),
    ]);
    final retriever = QixueEvidenceRetriever(
      textbook: textbook,
      options: const QixueRetrievalOptions(),
    );
    final bundle = await QixueTeachingEvidence.assemble(
      retriever: retriever,
      plan: planOf(textbookCap: 2),
      query: query,
      allowCloudTextbook: true,
    );
    expect(bundle.items.length, 2);
    expect(bundle.textbookCount, 2);
  });

  test('E7 题库证据缺来源 id 被隔离', () async {
    final retriever = QixueEvidenceRetriever(
      textbook: _FakeTextbook(const []),
      questionSearch: (kw) async => [
        {'id': '', 'title': '缺铁性贫血', 'explain': '缺铁性贫血 转铁蛋白饱和度 鉴别'},
      ],
      options: const QixueRetrievalOptions(),
    );
    final bundle = await QixueTeachingEvidence.assemble(
      retriever: retriever,
      plan: planOf(questionCap: 2),
      query: query,
      allowCloudTextbook: true,
    );
    expect(bundle.items, isEmpty);
    expect(bundle.isolated.single['reason'], 'no_source_id');
  });

  test('E8 无达标证据 → 空证据分支（不编造）', () async {
    final retriever = QixueEvidenceRetriever(
      textbook: _FakeTextbook(const []),
      questionSearch: (kw) async => const [],
      options: const QixueRetrievalOptions(),
    );
    final bundle = await QixueTeachingEvidence.assemble(
      retriever: retriever,
      plan: planOf(),
      query: query,
      allowCloudTextbook: true,
    );
    expect(bundle.isEmpty, isTrue);
    expect(bundle.evidence, isEmpty);
  });

  test('E9 题库证据保留检索初筛：低相关被丢弃', () async {
    final retriever = QixueEvidenceRetriever(
      textbook: _FakeTextbook(const []),
      questionSearch: (kw) async => [
        {'id': 'Q9', 'title': '骨折', 'explain': '完全无关的解析'},
      ],
      options: const QixueRetrievalOptions(),
    );
    final bundle = await QixueTeachingEvidence.assemble(
      retriever: retriever,
      plan: planOf(),
      query: query,
      allowCloudTextbook: true,
    );
    expect(bundle.items, isEmpty);
  });

  test('E10 教材来源缺许可元数据时标记 licenseUnknown', () async {
    final retriever = QixueEvidenceRetriever(
      textbook: _FakeTextbook([hit()]),
      options: const QixueRetrievalOptions(),
    );
    final bundle = await QixueTeachingEvidence.assemble(
      retriever: retriever,
      plan: planOf(),
      query: query,
      allowCloudTextbook: true,
    );
    expect(bundle.items.length, 1);
    expect(bundle.hasLicenseUnknown, isTrue);
    expect(bundle.relatedImplemented, isFalse);
  });

  test('E11 首期不做补充检索（不额外消耗教材配额）', () async {
    final textbook = _FakeTextbook([hit()]);
    final retriever = QixueEvidenceRetriever(
      textbook: textbook,
      options: const QixueRetrievalOptions(),
    );
    final bundle = await QixueTeachingEvidence.assemble(
      retriever: retriever,
      plan: planOf(textbookCap: 12),
      query: query,
      allowCloudTextbook: true,
    );
    expect(textbook.searchCalls, 1);
    expect(bundle.stats.supplementRounds, 0);
  });
}

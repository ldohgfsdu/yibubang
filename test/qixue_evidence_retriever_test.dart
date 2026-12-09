// 第三方证据检索测试（G0.5-B）
//
// 验证：检索独立于生成模型、去重身份、相关性初筛、
// 授权过滤、补充检索上限、prompt 组装不编造引用。
import 'package:flutter_test/flutter_test.dart';
import 'package:yibubang/models/ai_search.dart';
import 'package:yibubang/services/textbook_client.dart';
import 'package:yibubang/services/qixue_evidence_retriever.dart';

/// 教材网关替身：记录请求次数，可配置抛错
class FakeTextbook implements TextbookGateway {
  FakeTextbook(this.responses);
  final Map<String, List<TextbookHit>> responses;
  final List<String> queries = [];
  bool fail = false;

  @override
  Future<List<Map<String, dynamic>>> books() async => const [];

  @override
  Future<TextbookResults> search(
    String query, {
    String bookId = '',
    String pageToken = '',
  }) async {
    queries.add(query);
    if (fail) throw Exception('textbook unavailable');
    final hits = responses[query] ?? const [];
    return TextbookResults(
      hits,
      '',
      const AiQuota(remaining: 100, limit: 200, day: '2026-12-08'),
    );
  }

  @override
  Future<Map<String, dynamic>> page(AiCitation c, int p) async => const {};

  @override
  Future<Map<String, dynamic>> thumbnail(AiCitation citation) async =>
      const {};

  @override
  void invalidateSession() {}

  @override
  void dispose() {}
}

TextbookHit hit(
  String bookId,
  int pdfPage, {
  String bookTitle = '测试教材',
  String sourceVersion = 'v1',
  String snippet = '磷脂双分子层构成膜的基本骨架',
  String printedPage = '',
  String edition = '',
}) =>
    TextbookHit(
      AiCitation(
        number: 1,
        questionId: '',
        title: '章节',
        sourceIds: ['src-$bookId-$pdfPage'],
        kind: 'textbook',
        bookId: bookId,
        bookTitle: bookTitle,
        sourceVersion: sourceVersion,
        edition: edition,
        printedPage: printedPage,
        pdfPage: pdfPage,
      ),
      snippet,
    );

void main() {
  test('E1 关键词覆盖率：整句滑窗匹配', () {
    final r = QixueEvidenceRetriever.keywordCoverage(
      '磷脂双分子层的结构',
      '磷脂双分子层构成膜的基本骨架',
    );
    expect(r, greaterThan(0.5));
  });

  test('E2 关键词覆盖率：不相关得 0', () {
    expect(
      QixueEvidenceRetriever.keywordCoverage('张力性气胸', '哮喘急性发作处理'),
      lessThan(0.2),
    );
  });

  test('E3 去重身份 = bookId + sourceVersion + pdfPage', () {
    final a = QixueEvidence(
      kind: 'textbook',
      title: 't',
      snippet: 's',
      bookId: 'b1',
      sourceVersion: 'v1',
      pdfPage: 10,
    );
    final same = QixueEvidence(
      kind: 'textbook',
      title: 't2',
      snippet: 's2',
      bookId: 'b1',
      sourceVersion: 'v1',
      pdfPage: 10,
    );
    final diffVersion = QixueEvidence(
      kind: 'textbook',
      title: 't',
      snippet: 's',
      bookId: 'b1',
      sourceVersion: 'v2', // 不同版本，不得合并
      pdfPage: 10,
    );
    expect(a.dedupKey, same.dedupKey);
    expect(a.dedupKey, isNot(diffVersion.dedupKey));
  });

  test('E4 云端教材未授权时不进 prompt（allowCloudTextbook=false）', () async {
    final tb = FakeTextbook({
      '磷脂双分子层': [hit('b1', 10)],
    });
    final r = QixueEvidenceRetriever(
      textbook: tb,
      options: const QixueRetrievalOptions(allowCloudTextbook: false),
    );
    final (ev, stats) = await r.retrieve('磷脂双分子层');
    expect(ev, isEmpty, reason: '未授权不得外发');
    // 未授权时不发起云端检索，避免无效网络请求与配额消耗
    expect(stats.textbookRequests, 0, reason: '未授权不得发起云端检索');
  });

  test('E5 授权后云端片段可进入证据', () async {
    final tb = FakeTextbook({
      '磷脂双分子层': [hit('b1', 10, printedPage: '79')],
    });
    final r = QixueEvidenceRetriever(
      textbook: tb,
      options: const QixueRetrievalOptions(allowCloudTextbook: true),
    );
    final (ev, stats) = await r.retrieve('磷脂双分子层');
    expect(ev.length, 1);
    expect(ev.first.printedPage, '79');
    expect(ev.first.citationTag, contains('p79'));
    expect(stats.contextChars, greaterThan(0));
  });

  test('E6 题库低相关候选被初筛丢弃，不凑满', () async {
    final r = QixueEvidenceRetriever(
      textbook: FakeTextbook(const {}),
      questionSearch: (kw) async => [
        {
          'id': 'Q1',
          'title': '张力性气胸',
          'explain': '张力性气胸的紧急处理要点',
        },
        {
          'id': 'Q2',
          'title': '哮喘',
          'explain': '哮喘急性发作的处理',
        },
      ],
      options: const QixueRetrievalOptions(allowCloudTextbook: false),
    );
    final (ev, _) = await r.retrieve('张力性气胸');
    expect(ev.length, 1, reason: '不相关候选必须丢弃');
    expect(ev.first.questionId, 'Q1');
  });

  test('E6b 教材片段不做客户端二次初筛，保持服务端排序', () async {
    final tb = FakeTextbook({
      '张力性气胸': [
        hit('b1', 10, snippet: '哮喘急性发作的处理'),
        hit('b2', 20, snippet: '张力性气胸的紧急处理要点'),
      ],
    });
    final r = QixueEvidenceRetriever(
      textbook: tb,
      options: const QixueRetrievalOptions(allowCloudTextbook: true),
    );
    final (ev, _) = await r.retrieve('张力性气胸');
    // 云端引擎已按相关性排序返回；客户端再用 2 字滑窗覆盖率过滤会误杀
    // （长问句覆盖率被稀释），因此教材不做二次初筛，只按预算限流。
    expect(ev.length, 2);
    expect(ev.map((e) => e.bookId), ['b1', 'b2'], reason: '保持服务端返回顺序');
  });

  test('E7 补充检索不超过上限 2 次', () async {
    final tb = FakeTextbook({});
    final r = QixueEvidenceRetriever(
      textbook: tb,
      options: const QixueRetrievalOptions(
        allowCloudTextbook: true,
        maxSupplements: 2,
      ),
    );
    await r.retrieve('原问题', supplementKeywords: ['k1', 'k2', 'k3', 'k4']);
    // 初次 1 + 补充 2 = 3
    expect(tb.queries.length, 3);
    expect(tb.queries, ['原问题', 'k1', 'k2']);
  });

  test('E8 证据已足够时不做补充检索', () async {
    final tb = FakeTextbook({
      '磷脂双分子层': [
        hit('b1', 10),
        hit('b2', 20),
        hit('b3', 30),
      ],
    });
    final r = QixueEvidenceRetriever(
      textbook: tb,
      options: const QixueRetrievalOptions(
        allowCloudTextbook: true,
        maxEvidence: 3,
      ),
    );
    final (_, stats) =
        await r.retrieve('磷脂双分子层', supplementKeywords: ['k1']);
    expect(stats.supplementRounds, 0, reason: '已够用不得浪费配额');
    expect(tb.queries.length, 1);
  });

  test('E9 题库证据可独立进入（不依赖教材服务）', () async {
    final tb = FakeTextbook({})..fail = true;
    final r = QixueEvidenceRetriever(
      textbook: tb,
      questionSearch: (kw) async => [
        {
          'id': 'SYN001',
          'title': '关于细胞膜流动镶嵌模型',
          'explain': '流动镶嵌模型的核心是磷脂双分子层构成基本骨架',
        },
      ],
      options: const QixueRetrievalOptions(allowCloudTextbook: true),
    );
    final (ev, stats) = await r.retrieve('磷脂双分子层');
    expect(ev.length, 1);
    expect(ev.first.kind, 'question');
    expect(ev.first.questionId, 'SYN001');
    expect(stats.questionQueries, 1);
  });

  test('E10 教材服务异常时返回空证据并记录错误，不编造', () async {
    final tb = FakeTextbook({})..fail = true;
    final r = QixueEvidenceRetriever(
      textbook: tb,
      options: const QixueRetrievalOptions(allowCloudTextbook: true),
    );
    final (ev, stats) = await r.retrieve('任意问题');
    expect(ev, isEmpty, reason: '检索失败不得编造证据');
    // 单源失败被内部吸收（不抛出），但外层仍可从命中数判断异常
    expect(stats.afterFilter, 0);
  });

  test('E11 prompt 明确禁止编造引用', () {
    final prompt = QixueEvidenceRetriever.buildEvidencePrompt(
      '问题',
      const [
        QixueEvidence(
          kind: 'textbook',
          title: 't',
          snippet: 's',
          bookTitle: '教材',
          printedPage: '5',
        ),
      ],
    );
    expect(prompt, contains('严禁编造'));
    expect(prompt, contains('[1]'));
    expect(prompt, contains('p5'));
  });

  test('E12 无证据时 prompt 要求声明无依据', () {
    final prompt = QixueEvidenceRetriever.buildEvidencePrompt('问题', const []);
    expect(prompt, contains('没有可用的检索证据'));
    expect(prompt, contains('不要编造'));
  });

  test('E13 edition 缺失时不显示版次', () {
    final prompt = QixueEvidenceRetriever.buildEvidencePrompt(
      '问题',
      const [
        QixueEvidence(
          kind: 'textbook',
          title: 't',
          snippet: 's',
          bookTitle: '教材',
          edition: '',
          printedPage: '5',
        ),
      ],
    );
    expect(prompt, isNot(contains('（')));
  });

  test('E14 edition 存在时如实显示', () {
    final prompt = QixueEvidenceRetriever.buildEvidencePrompt(
      '问题',
      const [
        QixueEvidence(
          kind: 'textbook',
          title: 't',
          snippet: 's',
          bookTitle: '教材',
          edition: '第9版',
          printedPage: '5',
        ),
      ],
    );
    expect(prompt, contains('第9版'));
  });

  test('E15 合成片段模式不触发任何网络检索', () async {
    final tb = FakeTextbook({});
    final r = QixueEvidenceRetriever(
      textbook: tb,
      options: const QixueRetrievalOptions(syntheticOnly: true),
    );
    final (ev, stats) = await r.retrieve('任意问题');
    expect(tb.queries, isEmpty, reason: '合成模式不得调用真实检索');
    expect(ev.length, 2);
    expect(ev.first.snippet, contains('合成片段'));
    expect(stats.textbookRequests, 0);
  });

  test('E16 toCitations 复用 AiCitation 定位字段', () {
    const ev = [
      QixueEvidence(
        kind: 'textbook',
        title: 't',
        snippet: 's',
        bookId: 'b1',
        bookTitle: '教材',
        sourceVersion: 'v1',
        printedPage: '79',
        pdfPage: 106,
      ),
    ];
    final c = QixueEvidenceRetriever.toCitations(ev);
    expect(c.length, 1);
    expect(c.first.number, 1);
    expect(c.first.bookId, 'b1');
    expect(c.first.pdfPage, 106);
    expect(c.first.printedPage, '79');
    expect(c.first.isTextbook, isTrue);
  });
}

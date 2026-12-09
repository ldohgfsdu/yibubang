// G0.5-B 教材引用、原文定位与证据预算对齐测试
//
// 对齐目标（内置 AI 既有能力）：
//   1 教材检索与引用默认开启，不再硬编码关闭
//   2 引用必须带 imageKey / pageCount，否则 TextbookGateway._validatePage
//     会抛「教材页码无效」，点击教材引用打不开原文
//   3 证据预算对齐内置 textbook_count / result_count，按来源分别限流
//   4 预算按需取用，不强制凑满
//   5 外发授权由用户设置控制，默认开启，可关闭

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:yibubang/models/ai_search.dart';
import 'package:yibubang/services/qixue_evidence_retriever.dart';
import 'package:yibubang/services/textbook_client.dart';

/// 带完整定位字段的教材命中
TextbookHit _hit({
  int n = 1,
  int page = 102,
  int pageCount = 466,
  String bookId = 'tb_f1f3a0100524',
  String version = '9d6423f99687a487',
  String printed = '75',
}) =>
    TextbookHit(
      AiCitation(
        number: n,
        questionId: '',
        title: '生理学 · PDF第$page页',
        sourceIds: ['${bookId}_$version'],
        kind: 'textbook',
        bookId: bookId,
        bookTitle: '生理学',
        sourceVersion: version,
        edition: '',
        printedPage: printed,
        imageKey: 'textbooks/$bookId/$version/pages/'
            '${page.toString().padLeft(4, '0')}.webp',
        pdfPage: page,
        pageCount: pageCount,
        needsReview: false,
      ),
      '第三章 血 液 （二）凝血过程 血液凝固是由凝血因子按一定顺序相继激活'
      '而生成的凝血酶（thrombin）最终使纤维蛋白原变为纤维蛋白。',
    );

class _FakeTextbook implements TextbookGateway {
  _FakeTextbook(this.items);
  final List<TextbookHit> items;
  int calls = 0;

  @override
  Future<List<Map<String, dynamic>>> books() async => const [];

  @override
  Future<TextbookResults> search(
    String q, {
    String bookId = '',
    String pageToken = '',
  }) async {
    calls++;
    return TextbookResults(
      items,
      'next',
      const AiQuota(remaining: 199, limit: 200, day: '2026-12-09'),
    );
  }

  @override
  Future<Map<String, dynamic>> page(AiCitation c, int p) async => const {};
  @override
  Future<Map<String, dynamic>> thumbnail(AiCitation c) async => const {};
  @override
  void invalidateSession() {}
  @override
  void dispose() {}
}

/// 与 TextbookClient._validatePage 同口径的校验复刻
bool _passesValidatePage(AiCitation c, int page) =>
    RegExp(r'^tb_[a-f0-9]{12}$').hasMatch(c.bookId) &&
    RegExp(r'^[a-f0-9]{16}$').hasMatch(c.sourceVersion) &&
    page >= 1 &&
    page <= c.pageCount;

void main() {
  group('教材引用字段与原文定位', () {
    test('T1 教材证据默认开启，且透传全部定位字段', () async {
      final tb = _FakeTextbook([_hit()]);
      final r = QixueEvidenceRetriever(
        textbook: tb,
        options: const QixueRetrievalOptions(),
      );
      final (ev, st) = await r.retrieve('内源性与外源性凝血途径');

      expect(tb.calls, 1, reason: '默认开启教材检索');
      expect(st.textbookRequests, 1);
      expect(ev, isNotEmpty);

      final c = ev.first.toCitation(1);
      expect(c.kind, 'textbook');
      expect(c.bookId, 'tb_f1f3a0100524');
      expect(c.sourceVersion, '9d6423f99687a487');
      expect(c.pdfPage, 102);
      expect(c.pageCount, 466, reason: '缺 pageCount 会让原文定位失败');
      expect(c.printedPage, '75');
      expect(c.imageKey, contains('pages/0102.webp'));
      expect(c.bookTitle, '生理学');
    });

    test('T2 教材引用可通过原文页码校验（可打开原页）', () async {
      final tb = _FakeTextbook([_hit()]);
      final r = QixueEvidenceRetriever(textbook: tb);
      final (ev, _) = await r.retrieve('凝血途径');
      final c = ev.first.toCitation(1);

      expect(_passesValidatePage(c, c.pdfPage), isTrue,
          reason: '不通过就会抛「教材页码无效」，引用点不开');
    });

    test('T3 去重身份仍按 bookId+sourceVersion+pdfPage', () async {
      final tb = _FakeTextbook([
        _hit(page: 102),
        _hit(page: 102), // 同页重复
        _hit(page: 103),
      ]);
      final r = QixueEvidenceRetriever(textbook: tb);
      final (ev, st) = await r.retrieve('凝血');
      final keys = ev.map((e) => e.dedupKey).toSet();
      expect(keys.length, ev.length, reason: '同页不得重复进 prompt');
      expect(st.afterDedup, lessThanOrEqualTo(3));
    });
  });

  group('证据预算对齐内置', () {
    test('T4 按来源分别限流：教材 8 / 题目 4 / 总 12', () async {
      final tb = _FakeTextbook(
        List.generate(20, (i) => _hit(page: 100 + i)),
      );
      final r = QixueEvidenceRetriever(
        textbook: tb,
        questionSearch: (kw) async => List.generate(
          20,
          (i) => {
            'id': 'Q$i',
            'title': '凝血相关题目 $i 凝血途径',
            'explain': '凝血途径解析 $i 内源性凝血与外源性凝血',
          },
        ),
        options: const QixueRetrievalOptions(),
      );
      final (ev, st) = await r.retrieve('内源性与外源性凝血途径');

      final tbCount = ev.where((e) => e.kind == 'textbook').length;
      final qCount = ev.where((e) => e.kind == 'question').length;
      expect(tbCount, lessThanOrEqualTo(8));
      expect(qCount, lessThanOrEqualTo(4));
      expect(ev.length, lessThanOrEqualTo(12));
      expect(st.afterFilter, ev.length);
    });

    test('T5 证据不足时按需取用，不凑满', () async {
      final tb = _FakeTextbook([_hit()]);
      final r = QixueEvidenceRetriever(textbook: tb);
      final (ev, _) = await r.retrieve('凝血途径');
      expect(ev.length, lessThan(12), reason: '只有 1 条命中就只取 1 条');
    });

    test('T6 预算可按设置收紧', () async {
      final tb = _FakeTextbook(List.generate(20, (i) => _hit(page: 100 + i)));
      final r = QixueEvidenceRetriever(
        textbook: tb,
        options: const QixueRetrievalOptions(
          maxEvidence: 5,
          maxTextbookEvidence: 2,
        ),
      );
      final (ev, _) = await r.retrieve('凝血途径');
      expect(ev.where((e) => e.kind == 'textbook').length,
          lessThanOrEqualTo(2));
      expect(ev.length, lessThanOrEqualTo(5));
    });
  });

  group('外发授权', () {
    test('T7 授权关闭时不发起任何云端教材检索', () async {
      final tb = _FakeTextbook([_hit()]);
      final r = QixueEvidenceRetriever(
        textbook: tb,
        questionSearch: (kw) async => [
          {
            'id': 'SYN001',
            'title': '凝血相关题',
            'explain': '凝血途径解析',
          }
        ],
        options: const QixueRetrievalOptions(allowCloudTextbook: false),
      );
      final (ev, st) = await r.retrieve('凝血途径');

      expect(tb.calls, 0, reason: '关闭授权不得发起云端检索，不消耗配额');
      expect(st.textbookRequests, 0);
      expect(ev.every((e) => e.kind == 'question'), isTrue,
          reason: '题库证据不受教材授权影响');
    });

    test('T8 默认开启授权', () {
      const o = QixueRetrievalOptions();
      expect(o.allowCloudTextbook, isTrue);
      expect(o.maxEvidence, 12);
      expect(o.maxTextbookEvidence, 8);
      expect(o.maxQuestionEvidence, 4);
    });

    test('T9 withOptions 保留 settingsManaged 与回调', () async {
      final tb = _FakeTextbook([_hit()]);
      final base = QixueEvidenceRetriever(
        textbook: tb,
        questionSearch: (kw) async => const [],
        settingsManaged: true,
      );
      final next = base.withOptions(
        const QixueRetrievalOptions(allowCloudTextbook: false),
      );
      expect(next.settingsManaged, isTrue);
      expect(next.questionSearch, isNotNull);
      expect(identical(next.textbook, tb), isTrue, reason: '复用同一教材网关');
      expect(next.options.allowCloudTextbook, isFalse);
    });
  });

  group('设置驱动（生产装配）', () {
    test('T10 设置关闭教材外发 → 本轮不检索教材', () async {
      SharedPreferences.setMockInitialValues({
        'ai_third_party_textbook_share': false,
      });
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('ai_third_party_textbook_share'), isFalse);

      final tb = _FakeTextbook([_hit()]);
      final r = QixueEvidenceRetriever(
        textbook: tb,
        settingsManaged: true,
      ).withOptions(QixueRetrievalOptions(
        allowCloudTextbook:
            prefs.getBool('ai_third_party_textbook_share') ?? true,
      ));
      await r.retrieve('凝血途径');
      expect(tb.calls, 0);
    });

    test('T11 设置的证据预算生效', () async {
      SharedPreferences.setMockInitialValues({
        'ai_search_result_count': 6,
        'ai_search_textbook_count': 2,
      });
      final prefs = await SharedPreferences.getInstance();
      final total = prefs.getInt('ai_search_result_count') ?? 12;
      final books = prefs.getInt('ai_search_textbook_count') ?? 8;

      final tb = _FakeTextbook(List.generate(20, (i) => _hit(page: 100 + i)));
      final r = QixueEvidenceRetriever(textbook: tb).withOptions(
        QixueRetrievalOptions(
          maxEvidence: total,
          maxTextbookEvidence: books,
          maxQuestionEvidence: total - books,
        ),
      );
      final (ev, _) = await r.retrieve('凝血途径');
      expect(ev.where((e) => e.kind == 'textbook').length,
          lessThanOrEqualTo(2));
      expect(ev.length, lessThanOrEqualTo(6));
    });
  });
}

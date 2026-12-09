// 生产装配断言（G0.5-B）
//
// 之前 57 项测试全绿但真机无证据：所有测试都注入了 questionSearch 回调，
// 没有一处断言「生产默认构造的 retriever 是否真的带回调」。
// 本文件只锁这一条：controller 默认构造的检索器必须能检索本地题库。

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:yibubang/services/ai_search_controller.dart';
import 'package:yibubang/services/openai_compatible_client.dart';
import 'package:yibubang/models/ai_search.dart';
import 'package:yibubang/services/qixue_evidence_retriever.dart';
import 'package:yibubang/services/textbook_client.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('W1 controller 默认构造的检索器带题库回调', () {
    final c = AiSearchController();
    final g = c.gateway;
    expect(g, isA<AiRouterGateway>());
    final r = (g as AiRouterGateway).thirdParty;
    expect(r, isA<OpenAiCompatibleClient>());
    final retriever = (r as OpenAiCompatibleClient).retriever;
    expect(retriever, isNotNull, reason: '默认构造必须装配检索器');
    expect(
      retriever!.questionSearch,
      isNotNull,
      reason: '生产检索器必须带题库回调，否则本地题库证据永远为空',
    );
  });

  test('W2 AiRouterGateway() 无参构造的检索器同样带题库回调', () {
    final router = AiRouterGateway();
    final r = (router.thirdParty as OpenAiCompatibleClient).retriever;
    expect(r, isNotNull);
    expect(
      r!.questionSearch,
      isNotNull,
      reason: '无参构造是另一条生产入口，不能只有一半接好',
    );
  });

  test('W3 传入自定义 retriever 时回调不会被 router 覆盖丢失', () {
    // 复现 r9 缺陷：controller 传入非 null retriever，
    // router 的 retriever==null 判断不成立，题库回调接不上。
    final custom = QixueEvidenceRetriever(
      textbook: _NoTextbook(),
      options: const QixueRetrievalOptions(allowCloudTextbook: false),
    );
    final router = AiRouterGateway(evidenceRetriever: custom);
    final r = (router.thirdParty as OpenAiCompatibleClient).retriever;
    expect(r, isNotNull);
    // 缺回调时 router 会重建检索器（保留 textbook/options），
    // 因此不要求同一实例，只要求最终具备题库检索能力。
    expect(
      r!.questionSearch,
      isNotNull,
      reason: '显式传入的检索器也必须具备题库检索能力',
    );
    expect(r.options.allowCloudTextbook, isFalse,
        reason: '补全时必须保留原有授权设置');
  });

  test('W5 未授权时不发起任何云端教材检索（零无效请求）', () async {
    final spy = _SpyTextbook();
    final r = QixueEvidenceRetriever(
      textbook: spy,
      questionSearch: (kw) async => [
        {
          'id': 'SYN001',
          'title': '膜流动镶嵌模型',
          'explain': '磷脂双分子层构成膜的基本骨架',
        },
      ],
      options: const QixueRetrievalOptions(allowCloudTextbook: false),
    );
    final (ev, stats) = await r.retrieve('磷脂');
    expect(spy.queries, isEmpty, reason: '未授权不得发起云端检索');
    expect(stats.textbookRequests, 0);
    expect(stats.questionQueries, 1);
    expect(ev.length, 1, reason: '本地题库证据仍应产出');
    expect(ev.first.questionId, 'SYN001');
  });

  test('W6 授权后才发起云端教材检索', () async {
    final spy = _SpyTextbook();
    final r = QixueEvidenceRetriever(
      textbook: spy,
      options: const QixueRetrievalOptions(allowCloudTextbook: true),
    );
    await r.retrieve('磷脂');
    expect(spy.queries.length, 1);
  });

  test('W4 生产检索器由设置托管：默认允许教材外发', () {
    final c = AiSearchController();
    final r = ((c.gateway as AiRouterGateway).thirdParty
            as OpenAiCompatibleClient)
        .retriever!;
    expect(r.settingsManaged, isTrue, reason: '生产装配必须由用户设置驱动');
    expect(r.options.allowCloudTextbook, isTrue,
        reason: '教材检索与引用默认开启');
  });
}

/// 不触发任何网络检索的教材网关
class _NoTextbook implements TextbookGateway {
  @override
  Future<List<Map<String, dynamic>>> books() async => const [];
  @override
  Future<TextbookResults> search(String q,
          {String bookId = '', String pageToken = ''}) async =>
      TextbookResults(const [], '',
          const AiQuota(remaining: 0, limit: 0, day: 'd'));
  @override
  Future<Map<String, dynamic>> page(AiCitation c, int p) async => const {};
  @override
  Future<Map<String, dynamic>> thumbnail(AiCitation c) async => const {};
  @override
  void invalidateSession() {}
  @override
  void dispose() {}
}


/// 记录调用次数的教材网关
class _SpyTextbook implements TextbookGateway {
  final List<String> queries = [];
  @override
  Future<List<Map<String, dynamic>>> books() async => const [];
  @override
  Future<TextbookResults> search(String q,
      {String bookId = '', String pageToken = ''}) async {
    queries.add(q);
    return TextbookResults(const [], '',
        const AiQuota(remaining: 1, limit: 200, day: 'd'));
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

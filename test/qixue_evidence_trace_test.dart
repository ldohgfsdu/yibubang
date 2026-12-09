// G0.5-B 断点定位：端到端追踪同一证据 ID
//
// 区分三种状态：
//   已检索（retrieved）  —— 检索层产出了候选
//   已注入（injected）   —— 候选进入 prompt
//   已引用（cited）      —— 候选变成 citations 事件并可点击定位
//
// 只有真正进入 prompt 的才算回答依据；候选不等于依据。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:yibubang/models/ai_search.dart';
import 'package:yibubang/services/openai_compatible_client.dart';
import 'package:yibubang/services/qixue_evidence_retriever.dart';
import 'package:yibubang/services/textbook_client.dart';

class MemKeys implements AiKeyStore {
  final Map<String, String> d = {};
  @override
  Future<String?> read(String k) async => d[k];
  @override
  Future<void> write(String k, String v) async => d[k] = v;
  @override
  Future<void> delete(String k) async => d.remove(k);
}

class NoTextbook implements TextbookGateway {
  @override
  Future<List<Map<String, dynamic>>> books() async => const [];
  @override
  Future<TextbookResults> search(String q,
          {String bookId = '', String pageToken = ''}) async =>
      TextbookResults(const [], '',
          const AiQuota(remaining: 0, limit: 200, day: 'd'));
  @override
  Future<Map<String, dynamic>> page(AiCitation c, int p) async => const {};
  @override
  Future<Map<String, dynamic>> thumbnail(AiCitation c) async => const {};
  @override
  void invalidateSession() {}
  @override
  void dispose() {}
}

String frame(String c) => jsonEncode({
      'choices': [
        {
          'delta': {'content': c},
          'index': 0,
        }
      ],
    });

void main() {
  late AiModelRegistry reg;

  setUp(() {
    // 本文件验证「初次检索」的证据链路，关闭问题改写以固定为单轮检索；
    // 补充检索行为由 qixue_third_party_alignment_test.dart 的 A5/A6 覆盖。
    SharedPreferences.setMockInitialValues({'ai_search_rephrase': false});
    reg = AiModelRegistry.withKeyStore(MemKeys());
  });

  Future<(HttpServer, List<String>)> serve(List<String> frames) async {
    final captured = <String>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((HttpRequest req) async {
      captured.add(await utf8.decoder.bind(req).join());
      req.response.statusCode = 200;
      req.response.headers.set('Content-Type', 'text/event-stream');
      for (final f in frames) {
        req.response.write('data: $f\n\n');
        await req.response.flush();
      }
      req.response.write('data: [DONE]\n\n');
      await req.response.close();
    });
    await reg.saveAtomically(
      CustomAiModel(
        id: 'custom-1',
        displayName: 'gw',
        baseUrl: 'http://127.0.0.1:${server.port}/v1',
        modelId: 'm',
      ),
      'sk',
    );
    return (server, captured);
  }

  /// 已知必命中的合成题库（与本机 g0_synthetic 同构）
  Future<List<Map<String, String>>> hitQuestions(String kw) async => [
        {
          'id': 'SYN001',
          'title': '【合成】关于细胞膜流动镶嵌模型，下列说法正确的是',
          'explain': '流动镶嵌模型的核心是磷脂双分子层构成基本骨架，'
              '蛋白质镶嵌其中并可移动。',
        },
      ];

  test('D1 同一证据 ID 从检索贯通到引用事件', () async {
    final (server, captured) = await serve([frame('answer[1]')]);

    final retriever = QixueEvidenceRetriever(
      textbook: NoTextbook(),
      questionSearch: hitQuestions,
      options: const QixueRetrievalOptions(allowCloudTextbook: false),
    );
    final client = OpenAiCompatibleClient(registry: reg, retriever: retriever)
      ..selectedCustomId = 'custom-1';

    final events = await client
        .search('磷脂双分子层', const [], 'r1')
        .toList();
    await server.close(force: true);

    // ---- 状态 1：已检索 ----
    final st = events.firstWhere((e) => e.type == 'retrieval').data;
    expect(st['question_queries'], 1, reason: '题库检索已执行');
    expect(st['raw_hits'], greaterThan(0), reason: '检索有候选');
    expect(st['after_dedup'], greaterThan(0));
    expect(st['after_filter'], 1, reason: '筛选后保留有效证据');

    // ---- 状态 2：已注入 ----
    final body = jsonDecode(captured.first) as Map;
    final prompt = (body['messages'] as List).last['content'] as String;
    expect(prompt, contains('SYN001'), reason: '证据 ID 进入 prompt');
    expect(prompt, contains('磷脂双分子层构成基本骨架'),
        reason: '证据正文进入 prompt');
    expect(prompt, contains('[1]'), reason: '带引用编号');

    // ---- 状态 3：已引用 ----
    final cit = events.firstWhere((e) => e.type == 'citations');
    final items = (cit.data['items'] as List).cast<Map>();
    expect(items.length, 1);
    expect(items.first['question_id'], 'SYN001',
        reason: '引用 ID 与注入的证据 ID 一致');
    expect(items.first['kind'], 'question');
    expect(items.first['number'], 1);
    // 引用可定位所需字段齐全
    expect(items.first['source_ids'], isA<List>());
  });

  test('D2 检索命中但被授权过滤 → 不注入不引用', () async {
    final (server, captured) = await serve([frame('x')]);

    // 教材命中但未授权
    final retriever = QixueEvidenceRetriever(
      textbook: _OneHitTextbook(),
      options: const QixueRetrievalOptions(allowCloudTextbook: false),
    );
    final client = OpenAiCompatibleClient(registry: reg, retriever: retriever)
      ..selectedCustomId = 'custom-1';
    final events = await client.search('磷脂双分子层', const [], 'r1').toList();
    await server.close(force: true);

    final st = events.firstWhere((e) => e.type == 'retrieval').data;
    // 未授权时直接不检索（不消耗配额），而非检索后再过滤
    expect(st['textbook_requests'], 0, reason: '未授权不得发起云端检索');
    expect(st['raw_hits'], 0);
    expect(st['after_filter'], 0, reason: '无证据可作依据');

    // 不注入证据：无证据时要求模型声明无依据、禁止编造引用
    final body = jsonDecode(captured.first) as Map;
    final prompt = (body['messages'] as List).last['content'] as String;
    expect(prompt, contains('磷脂双分子层'));
    expect(prompt, contains('没有可用的检索证据'),
        reason: '无证据时必须声明无依据');
    expect(prompt, isNot(contains('[1]')));

    // 不引用
    expect(events.any((e) => e.type == 'citations'), isFalse);
  });

  test('D3 低相关候选被筛掉 → 检索有命中但不引用', () async {
    final (server, captured) = await serve([frame('x')]);

    final retriever = QixueEvidenceRetriever(
      textbook: NoTextbook(),
      questionSearch: (kw) async => [
        {
          'id': 'SYN999',
          'title': '哮喘急性发作',
          'explain': '糖皮质激素与支气管扩张剂的应用',
        },
      ],
      options: const QixueRetrievalOptions(allowCloudTextbook: false),
    );
    final client = OpenAiCompatibleClient(registry: reg, retriever: retriever)
      ..selectedCustomId = 'custom-1';
    final events = await client.search('张力性气胸', const [], 'r1').toList();
    await server.close(force: true);

    final st = events.firstWhere((e) => e.type == 'retrieval').data;
    expect(st['raw_hits'], 1, reason: '检索到了候选');
    expect(st['after_filter'], 0, reason: '但相关性不足，不作为依据');
    expect(events.any((e) => e.type == 'citations'), isFalse);
  });

  test('D4 多条证据时引用编号连续且与 prompt 一致', () async {
    final (server, captured) = await serve([frame('x')]);

    final retriever = QixueEvidenceRetriever(
      textbook: NoTextbook(),
      questionSearch: (kw) async => [
        {
          'id': 'SYN001',
          'title': '膜流动镶嵌模型',
          'explain': '磷脂双分子层构成膜的基本骨架',
        },
        {
          'id': 'SYN002',
          'title': '跨膜运输方式',
          'explain': '磷脂双分子层与跨膜运输的关系',
        },
      ],
      options: const QixueRetrievalOptions(allowCloudTextbook: false),
    );
    final client = OpenAiCompatibleClient(registry: reg, retriever: retriever)
      ..selectedCustomId = 'custom-1';
    final events = await client.search('磷脂双分子层', const [], 'r1').toList();
    await server.close(force: true);

    final body = jsonDecode(captured.first) as Map;
    final prompt = (body['messages'] as List).last['content'] as String;
    final items = (events.firstWhere((e) => e.type == 'citations').data['items']
            as List)
        .cast<Map>();

    expect(items.length, 2);
    expect(items.map((i) => i['number']).toList(), [1, 2]);
    for (final it in items) {
      expect(prompt, contains('[${it['number']}]'));
      expect(prompt, contains(it['question_id'] as String),
          reason: '每个引用编号都对应 prompt 中的同一证据 ID');
    }
  });

  test('D5 统计字段完整，可写入调试日志', () async {
    final (server, _) = await serve([frame('x')]);
    final retriever = QixueEvidenceRetriever(
      textbook: NoTextbook(),
      questionSearch: hitQuestions,
      options: const QixueRetrievalOptions(allowCloudTextbook: false),
    );
    final client = OpenAiCompatibleClient(registry: reg, retriever: retriever)
      ..selectedCustomId = 'custom-1';
    final events = await client.search('磷脂双分子层', const [], 'r1').toList();
    await server.close(force: true);

    final st = events.firstWhere((e) => e.type == 'retrieval').data;
    for (final k in [
      'textbook_requests',
      'question_queries',
      'supplement_rounds',
      'raw_hits',
      'after_dedup',
      'after_filter',
      'context_chars',
      'elapsed_ms',
    ]) {
      expect(st.containsKey(k), isTrue, reason: '缺少统计字段 $k');
    }
    // 脱敏：不含证据正文
    final dump = jsonEncode(st);
    expect(dump, isNot(contains('流动镶嵌')));
    expect(dump.length, lessThan(500), reason: '统计应精简，不含大段正文');
  });
}

class _OneHitTextbook implements TextbookGateway {
  @override
  Future<List<Map<String, dynamic>>> books() async => const [];
  @override
  Future<TextbookResults> search(String q,
      {String bookId = '', String pageToken = ''}) async {
    return TextbookResults(
      [
        TextbookHit(
          const AiCitation(
            number: 1,
            questionId: '',
            title: '细胞膜',
            sourceIds: ['tb-1'],
            kind: 'textbook',
            bookId: 'b1',
            bookTitle: '细胞生物学',
            sourceVersion: 'v1',
            printedPage: '79',
            pdfPage: 106,
          ),
          '磷脂双分子层构成膜的基本骨架',
        ),
      ],
      '',
      const AiQuota(remaining: 1, limit: 200, day: 'd'),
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

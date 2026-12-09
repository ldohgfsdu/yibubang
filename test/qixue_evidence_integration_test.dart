// 第三方证据注入集成测试（G0.5-B）
//
// 用合成片段验证「检索 → 组装 → 注入 prompt → 产出引用」全链路。
// 云端教材授权未确认，测试不接触真实教材内容。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:yibubang/models/ai_search.dart';
import 'package:yibubang/services/openai_compatible_client.dart';
import 'package:yibubang/services/qixue_evidence_retriever.dart';
import 'package:yibubang/services/textbook_client.dart';

class MemKeyStore implements AiKeyStore {
  final Map<String, String> data = {};
  @override
  Future<String?> read(String k) async => data[k];
  @override
  Future<void> write(String k, String v) async => data[k] = v;
  @override
  Future<void> delete(String k) async => data.remove(k);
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

/// 测试服务器句柄
class _Srv {
  _Srv(this.server, this.captured);
  final HttpServer server;
  final List<String> captured;
  Future<void> close() => server.close(force: true);
}

String frame(String content) => jsonEncode({
      'choices': [
        {
          'delta': {'content': content},
          'index': 0,
        }
      ],
    });

String reasoningFrame(String text) => jsonEncode({
      'choices': [
        {
          'delta': {'reasoning_content': text},
          'index': 0,
        }
      ],
    });

String usageFrame(int p, int c) => jsonEncode({
      'choices': [
        {
          'delta': {'content': ''},
          'index': 0,
        }
      ],
      'usage': {
        'prompt_tokens': p,
        'completion_tokens': c,
        'total_tokens': p + c,
      },
    });

void main() {
  late AiModelRegistry reg;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    reg = AiModelRegistry.withKeyStore(MemKeyStore());
  });

  /// 起本机随机端口的 SSE 服务，并把模型 baseUrl 指向它
  Future<_Srv> serve(List<String> frames) async {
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
        displayName: 'test-gw',
        baseUrl: 'http://127.0.0.1:${server.port}/v1',
        modelId: 'test-model',
      ),
      'sk-test',
    );
    return _Srv(server, captured);
  }

  OpenAiCompatibleClient clientWith(QixueEvidenceRetriever? r) =>
      OpenAiCompatibleClient(registry: reg, retriever: r)
        ..selectedCustomId = 'custom-1';

  test('I1 合成证据注入 prompt，引用先于正文，可定位', () async {
    final srv = await serve([frame('answer [1]')]);
    final retriever = QixueEvidenceRetriever(
      textbook: NoTextbook(),
      options: const QixueRetrievalOptions(syntheticOnly: true),
    );
    final events =
        await clientWith(retriever).search('lipid bilayer', const [], 'r1')
            .toList();
    await srv.close();

    // prompt 含证据与引用规则
    expect(srv.captured.length, 1);
    final sent = jsonDecode(srv.captured.first) as Map;
    final content = (sent['messages'] as List).last['content'] as String;
    expect(content, contains('合成片段'));
    expect(content, contains('[1]'));
    expect(content, contains('严禁编造'));
    expect(content, contains('lipid bilayer'));

    // 引用事件先于正文
    final types = events.map((e) => e.type).toList();
    expect(types, contains('citations'));
    expect(types.indexOf('citations'), lessThan(types.indexOf('delta')));

    // 引用可定位
    final cit = events.firstWhere((e) => e.type == 'citations');
    final items = cit.data['items'] as List;
    expect(items.length, 2);
    expect((items.first as Map)['kind'], 'textbook');
    expect((items.first as Map)['pdf_page'], 20);

    // 检索统计
    final st = events.firstWhere((e) => e.type == 'retrieval');
    expect(st.data['textbook_requests'], 0, reason: '合成模式零网络检索');
    expect(st.data['after_filter'], 2);
    expect(st.data['context_chars'], greaterThan(0));

    expect(events.any((e) => e.type == 'delta'), isTrue);
    expect(events.last.type, 'done');
  });

  test('I2 无检索器时不注入证据、不产生引用', () async {
    final srv = await serve([frame('plain')]);
    final events =
        await clientWith(null).search('question', const [], 'r1').toList();
    await srv.close();

    expect(events.any((e) => e.type == 'citations'), isFalse);
    final sent = jsonDecode(srv.captured.first) as Map;
    expect((sent['messages'] as List).last['content'], 'question');
  });

  test('I3 未授权云端教材时只注入本地题库证据', () async {
    final srv = await serve([frame('x')]);
    final retriever = QixueEvidenceRetriever(
      textbook: NoTextbook(),
      questionSearch: (kw) async => [
        {
          'id': 'SYN001',
          'title': 'membrane',
          'explain': 'lipid bilayer forms the membrane skeleton',
        },
      ],
      options: const QixueRetrievalOptions(allowCloudTextbook: false),
    );
    final events =
        await clientWith(retriever).search('lipid bilayer', const [], 'r1')
            .toList();
    await srv.close();

    final cit = events.firstWhere((e) => e.type == 'citations');
    final items = cit.data['items'] as List;
    expect(items.every((i) => (i as Map)['kind'] == 'question'), isTrue);
    expect(items.length, 1);
  });

  test('I4 无证据时传原问题，统计记录为 0', () async {
    final srv = await serve([frame('x')]);
    final retriever = QixueEvidenceRetriever(
      textbook: NoTextbook(),
      options: const QixueRetrievalOptions(allowCloudTextbook: true),
    );
    final events =
        await clientWith(retriever).search('no evidence', const [], 'r1')
            .toList();
    await srv.close();

    expect(events.any((e) => e.type == 'citations'), isFalse);
    final sent = jsonDecode(srv.captured.first) as Map;
    expect((sent['messages'] as List).last['content'], 'no evidence');
    final st = events.firstWhere((e) => e.type == 'retrieval');
    expect(st.data['after_filter'], 0);
  });

  test('I5 usage 事件如实记录服务商返回', () async {
    final srv = await serve([frame('a'), usageFrame(120, 45)]);
    final events =
        await clientWith(null).search('question', const [], 'r1').toList();
    await srv.close();

    final usage = events.firstWhere((e) => e.type == 'usage');
    expect(usage.data['total_tokens'], 165);
    expect(usage.data['source'], 'provider');
  });

  test('I6 usage 未返回时不产生 usage 事件', () async {
    final srv = await serve([frame('a')]);
    final events =
        await clientWith(null).search('question', const [], 'r1').toList();
    await srv.close();

    expect(events.any((e) => e.type == 'usage'), isFalse, reason: '不得编造用量');
  });

  test('I7 只有 reasoning_content 时 delta 标记 kind=reasoning', () async {
    final srv = await serve([reasoningFrame('think first')]);
    final events =
        await clientWith(null).search('question', const [], 'r1').toList();
    await srv.close();

    final delta = events.firstWhere((e) => e.type == 'delta');
    expect(delta.data['kind'], 'reasoning');
    // 没有任何正式 content
    expect(
      events.any((e) => e.type == 'delta' && e.data['kind'] != 'reasoning'),
      isFalse,
    );
  });
}

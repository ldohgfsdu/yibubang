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
    final content = (sent['messages'] as List).last['content'] as String;
    // 无证据时必须要求模型声明无依据，禁止编造引用与页码
    expect(content, contains('question'));
    expect(content, contains('没有可用的检索证据'));
    expect(content, contains('不要编造'));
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

  test('I4 无证据时要求声明无依据，统计记录为 0', () async {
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
    final content = (sent['messages'] as List).last['content'] as String;
    // 不再把裸问题丢给模型：必须明确要求声明无依据、禁止编造
    expect(content, contains('no evidence'));
    expect(content, contains('没有可用的检索证据'));
    expect(content, contains('不要编造'));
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

  /// 返回指定状态码的失败服务
  Future<_Srv> serveFail(int status) async {
    final captured = <String>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((HttpRequest req) async {
      captured.add(await utf8.decoder.bind(req).join());
      req.response.statusCode = status;
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({
        'error': {'message': 'mock forced failure'},
      }));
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

  test('I8 第三方 HTTP 500：仍先声明实际模型，头部不回落内置品牌', () async {
    final srv = await serveFail(500);
    final events =
        await clientWith(null).search('question', const [], 'r1').toList();
    await srv.close();

    final types = events.map((e) => e.type).toList();
    expect(types, contains('model'), reason: '失败分支也必须声明实际模型');
    expect(types.indexOf('model'), lessThan(types.indexOf('error')));

    final model = events.firstWhere((e) => e.type == 'model');
    expect(model.data['config_id'], 'custom-1');
    expect(model.data['label'], 'test-gw');
    expect(model.data['id'], 'test-model');

    final err = events.firstWhere((e) => e.type == 'error');
    expect(err.data['status'], 500);
    expect(events.any((e) => e.type == 'delta'), isFalse,
        reason: '失败不得产生任何正文');
  });

  test('I9 连接失败：同样先声明实际模型', () async {
    final probe = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final port = probe.port;
    await probe.close(force: true);
    await reg.saveAtomically(
      CustomAiModel(
        id: 'custom-1',
        displayName: 'test-gw',
        baseUrl: 'http://127.0.0.1:$port/v1',
        modelId: 'test-model',
      ),
      'sk-test',
    );

    final events =
        await clientWith(null).search('question', const [], 'r1').toList();
    final types = events.map((e) => e.type).toList();
    expect(types, contains('model'));
    expect(types.indexOf('model'), lessThan(types.indexOf('error')));
  });

  test('I10 未选择第三方模型：声明通用第三方标识，不回落内置品牌', () async {
    final client = OpenAiCompatibleClient(registry: reg, retriever: null);
    // 不设置 selectedCustomId
    final events = await client.search('question', const [], 'r1').toList();

    final types = events.map((e) => e.type).toList();
    expect(types, contains('model'));
    expect(types.indexOf('model'), lessThan(types.indexOf('error')));

    final model = events.firstWhere((e) => e.type == 'model');
    expect(model.data['config_id'], 'unknown');
    expect(model.data['label'], '第三方模型');

    final err = events.firstWhere((e) => e.type == 'error');
    expect(err.data['message'], contains('未选择第三方模型'));
  });

  test('I11 配置已删除：带原 config_id 声明来源', () async {
    final client = OpenAiCompatibleClient(registry: reg, retriever: null)
      ..selectedCustomId = 'custom-gone';
    final events = await client.search('question', const [], 'r1').toList();

    final types = events.map((e) => e.type).toList();
    expect(types.indexOf('model'), lessThan(types.indexOf('error')));

    final model = events.firstWhere((e) => e.type == 'model');
    expect(model.data['config_id'], 'custom-gone');
    expect(model.data['label'], '第三方模型');
  });

  test('I12 Key 缺失：带真实配置名与模型 id', () async {
    await reg.saveAtomically(
      CustomAiModel(
        id: 'custom-nokey',
        displayName: 'nokey-gw',
        baseUrl: 'http://127.0.0.1:1/v1',
        modelId: 'nk-model',
      ),
      '',
    );
    final client = OpenAiCompatibleClient(registry: reg, retriever: null)
      ..selectedCustomId = 'custom-nokey';
    final events = await client.search('question', const [], 'r1').toList();

    final types = events.map((e) => e.type).toList();
    expect(types.indexOf('model'), lessThan(types.indexOf('error')));

    final model = events.firstWhere((e) => e.type == 'model');
    expect(model.data['config_id'], 'custom-nokey');
    expect(model.data['label'], 'nokey-gw');
    expect(model.data['id'], 'nk-model');

    final err = events.firstWhere((e) => e.type == 'error');
    expect(err.data['message'], contains('API Key'));
  });
}

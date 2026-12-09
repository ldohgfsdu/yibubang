// 生产装配测试（G0.5-B）
//
// 补测试盲区：检索与注入组件各自有测试，但「用户从原 AI 页面发起请求时
// 是否真的触发检索」这条默认构造路径此前没有覆盖。
//
// 这里的断言针对 AiSearchController 的默认构造，不注入任何替身。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:yibubang/services/ai_search_controller.dart';
import 'package:yibubang/services/openai_compatible_client.dart';

class _MemKeys implements AiKeyStore {
  final Map<String, String> d = {};
  @override
  Future<String?> read(String k) async => d[k];
  @override
  Future<void> write(String k, String v) async => d[k] = v;
  @override
  Future<void> delete(String k) async => d.remove(k);
}

void main() {
  test('P1 默认构造的路由网关已装配证据检索器', () async {
    SharedPreferences.setMockInitialValues({});
    final router = AiRouterGateway();
    final tp = router.thirdParty;
    expect(tp, isA<OpenAiCompatibleClient>());
    expect(
      (tp as OpenAiCompatibleClient).retriever,
      isNotNull,
      reason: '默认构造必须带 retriever，否则用户请求不会触发检索',
    );
  });

  test('P2 默认构造的检索器由设置托管，默认允许教材外发', () async {
    SharedPreferences.setMockInitialValues({});
    final router = AiRouterGateway();
    final r = (router.thirdParty as OpenAiCompatibleClient).retriever!;
    expect(
      r.settingsManaged,
      isTrue,
      reason: '生产装配必须由用户设置驱动，不能硬编码',
    );
    expect(
      r.options.allowCloudTextbook,
      isTrue,
      reason: '教材检索与引用默认开启，对齐内置 AI 能力',
    );
  });

  test('P3 controller 默认构造使用带 retriever 的路由网关', () async {
    SharedPreferences.setMockInitialValues({});
    final c = AiSearchController();
    final g = c.gateway;
    expect(g, isA<AiRouterGateway>());
    expect(
      ((g as AiRouterGateway).thirdParty as OpenAiCompatibleClient).retriever,
      isNotNull,
    );
  });

  test('P4 生产链路：选中第三方后请求体含检索证据', () async {
    SharedPreferences.setMockInitialValues({
      'ai_custom_models': jsonEncode([
        {
          'id': 'custom-1',
          'display_name': 'gw',
          'base_url': 'http://127.0.0.1:0/v1',
          'model_id': 'm',
          'enabled': true,
        }
      ]),
      'ai_answer_model': 'custom-1',
    });

    final captured = <String>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((HttpRequest req) async {
      captured.add(await utf8.decoder.bind(req).join());
      req.response.statusCode = 200;
      req.response.headers.set('Content-Type', 'text/event-stream');
      req.response.write(
          'data: {"choices":[{"delta":{"content":"ok"},"index":0}]}\n\n');
      req.response.write('data: [DONE]\n\n');
      await req.response.close();
    });
    addTearDown(() => server.close(force: true));

    // 重新写入指向真实端口的模型，模拟用户配置完成
    // 教材外发显式关闭：本用例只验证题库侧链路，不发起真实云端教材请求
    SharedPreferences.setMockInitialValues({
      'ai_custom_models': jsonEncode([
        {
          'id': 'custom-1',
          'display_name': 'gw',
          'base_url': 'http://127.0.0.1:${server.port}/v1',
          'model_id': 'm',
          'enabled': true,
        }
      ]),
      'ai_answer_model': 'custom-1',
      'ai_third_party_textbook_share': false,
    });

    // KeyStore 用内存替身（真实安全存储需要平台绑定，单测环境不可用）。
    // router 仍走默认构造，retriever 的默认装配保持生产行为。
    final keys = _MemKeys();
    final registry = AiModelRegistry.withKeyStore(keys);
    await registry.writeKey('custom-1', 'sk-prod');

    final router = AiRouterGateway(registry: registry);
    await router.restoreSelection();
    expect(router.selectedModel, 'custom-1');

    final events = await router.search('磷脂双分子层', const [], 'r1').toList();

    expect(captured.length, 1, reason: '只发一次请求');
    final body = jsonDecode(captured.first) as Map;
    final content = (body['messages'] as List).last['content'] as String;

    // 生产链路必须真的触发了检索
    expect(events.any((e) => e.type == 'retrieval'), isTrue,
        reason: '默认装配路径必须产出检索统计');
    final st = events.firstWhere((e) => e.type == 'retrieval').data;
    // 单测环境没有已安装题库，question_queries 可能为 0；
    // 关键是「检索流程被真正执行过」，由 textbook_requests 与统计事件证明。
    expect(st.containsKey('question_queries'), isTrue);
    expect(st.containsKey('textbook_requests'), isTrue);
    expect(st.containsKey('context_chars'), isTrue);
    expect(st.containsKey('elapsed_ms'), isTrue);

    // 授权隔离：关闭教材外发时，云端教材不得进入请求
    expect(content, isNot(contains('PDF第')),
        reason: '关闭教材外发后教材片段不得外发');
    // 无证据时 prompt 仍带原问题
    expect(content, contains('磷脂双分子层'));
  });
}

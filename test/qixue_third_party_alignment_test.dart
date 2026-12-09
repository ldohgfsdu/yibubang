// G0.5-B 第三方路径与内置 AI 的协议/设置对齐测试
//
// 覆盖：
//   A1 非流式（streaming=false）一次性返回完整回答
//   A2 流式结束发 answer 帧（最终回答协议）
//   A3 上下文按 contextWindowTurns 轮数窗口
//   A4 上下文按 UTF-8 字节上限裁剪
//   A5/A6 问题改写开关控制补充检索
//   A7 额度未知时清空，不残留内置数字
//   A8 选中模型按 prefs 同步（不引入全局单例）
//   A9 streaming 设置真实作用于请求体

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:yibubang/models/ai_search.dart';
import 'package:yibubang/services/ai_search_controller.dart';
import 'package:yibubang/services/openai_compatible_client.dart';
import 'package:yibubang/services/qixue_evidence_retriever.dart';
import 'package:yibubang/services/textbook_client.dart';

class _MemKeys implements AiKeyStore {
  final Map<String, String> data = {};
  @override
  Future<String?> read(String k) async => data[k];
  @override
  Future<void> write(String k, String v) async => data[k] = v;
  @override
  Future<void> delete(String k) async => data.remove(k);
}

class _NoTextbook implements TextbookGateway {
  int calls = 0;
  @override
  Future<List<Map<String, dynamic>>> books() async => const [];
  @override
  Future<TextbookResults> search(String q,
          {String bookId = '', String pageToken = ''}) async {
    calls++;
    return TextbookResults(const [], '', const AiQuota(remaining: 0, limit: 200, day: 'd'));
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

class _HitTextbook implements TextbookGateway {
  int calls = 0;
  @override
  Future<List<Map<String, dynamic>>> books() async => const [];
  @override
  Future<TextbookResults> search(String q,
      {String bookId = '', String pageToken = ''}) async {
    calls++;
    return TextbookResults(
      [
        TextbookHit(
          AiCitation(
            number: 1,
            questionId: '',
            title: '生理学 · PDF第102页',
            kind: 'textbook',
            bookId: 'tb_f1f3a0100524',
            bookTitle: '生理学',
            sourceVersion: '9d6423f99687a487',
            printedPage: '75',
            imageKey:
                'textbooks/tb_f1f3a0100524/9d6423f99687a487/pages/0102.webp',
            pdfPage: 102,
            pageCount: 466,
          ),
          '第三章 血 液 （二）凝血过程 血液凝固是由凝血因子按一定顺序相继激活',
        ),
      ],
      '',
      const AiQuota(remaining: 199, limit: 200, day: 'd'),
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

class _FullTextbook implements TextbookGateway {
  int calls = 0;
  @override
  Future<List<Map<String, dynamic>>> books() async => const [];
  @override
  Future<TextbookResults> search(String q,
      {String bookId = '', String pageToken = ''}) async {
    calls++;
    return TextbookResults(
      List.generate(
        5,
        (i) => TextbookHit(
          AiCitation(
            number: i + 1,
            questionId: '',
            title: '生理学 · PDF第${100 + i}页',
            kind: 'textbook',
            bookId: 'tb_f1f3a0100524',
            bookTitle: '生理学',
            sourceVersion: '9d6423f99687a487',
            printedPage: '${75 + i}',
            imageKey:
                'textbooks/tb_f1f3a0100524/9d6423f99687a487/pages/'
                '${(100 + i).toString().padLeft(4, '0')}.webp',
            pdfPage: 100 + i,
            pageCount: 466,
          ),
          '第三章 血 液 （二）凝血过程 血液凝固是由凝血因子按一定顺序相继激活',
        ),
      ),
      '',
      const AiQuota(remaining: 199, limit: 200, day: 'd'),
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

class _Srv {
  _Srv(this.server, this.captured);
  final HttpServer server;
  final List<Map<String, dynamic>> captured;
  Future<void> close() => server.close(force: true);
}

AiTurn _turn(String q, String a) => AiTurn(
      id: 't_${q.hashCode}',
      question: q,
      answer: a,
      status: 'complete',
      createdAt: DateTime(2026, 12, 9),
    );

void main() {
  late AiModelRegistry reg;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    reg = AiModelRegistry.withKeyStore(_MemKeys());
  });

  /// SSE 服务：frames 逐条下发，结尾 [DONE]
  Future<_Srv> serveSse(List<String> frames) async {
    final captured = <Map<String, dynamic>>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((HttpRequest req) async {
      captured.add(Map<String, dynamic>.from(
          jsonDecode(await utf8.decoder.bind(req).join()) as Map));
      req.response.statusCode = 200;
      req.response.headers
          .set('Content-Type', 'text/event-stream; charset=utf-8');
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
    return _Srv(server, captured);
  }

  /// 非流式服务：一次性返回完整 JSON
  Future<_Srv> serveJson(Map<String, dynamic> body) async {
    final captured = <Map<String, dynamic>>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((HttpRequest req) async {
      captured.add(Map<String, dynamic>.from(
          jsonDecode(await utf8.decoder.bind(req).join()) as Map));
      req.response.statusCode = 200;
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode(body));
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
    return _Srv(server, captured);
  }

  OpenAiCompatibleClient client() =>
      OpenAiCompatibleClient(registry: reg, retriever: null)
        ..selectedCustomId = 'custom-1';

  group('流式与非流式', () {
    test('A1 streaming=false：一次拿完整回答并发 answer 帧', () async {
      SharedPreferences.setMockInitialValues({'ai_search_streaming': false});
      final srv = await serveJson({
        'choices': [
          {
            'message': {'content': '完整回答内容'},
            'index': 0,
          }
        ],
        'usage': {'prompt_tokens': 10, 'completion_tokens': 5, 'total_tokens': 15},
      });
      final events = await client().search('q', const [], 'r1').toList();
      await srv.close();

      // 请求体真实关闭流式
      expect(srv.captured.first['stream'], isFalse);
      expect(srv.captured.first.containsKey('stream_options'), isFalse);

      final types = events.map((e) => e.type).toList();
      expect(types, contains('delta'));
      expect(types, contains('answer'));
      expect(types, contains('usage'));
      expect(types.indexOf('answer'), lessThan(types.indexOf('done')));
      expect(events.firstWhere((e) => e.type == 'answer').data['text'],
          '完整回答内容');
    });

    test('A2 流式结束发 answer 帧，推理内容不进 answer', () async {
      final srv = await serveSse([
        jsonEncode({
          'choices': [
            {
              'delta': {'reasoning_content': '先想一想'},
              'index': 0,
            }
          ],
        }),
        jsonEncode({
          'choices': [
            {
              'delta': {'content': '正式答案'},
              'index': 0,
            }
          ],
        }),
      ]);
      final events = await client().search('q', const [], 'r1').toList();
      await srv.close();

      final answer = events.firstWhere((e) => e.type == 'answer');
      expect(answer.data['text'], '正式答案',
          reason: '推理内容不得作为结论落库');
      expect(events.map((e) => e.type), contains('done'));
    });

    test('A9 streaming 设置真实作用于请求体', () async {
      final srv = await serveSse([
        jsonEncode({
          'choices': [
            {
              'delta': {'content': 'x'},
              'index': 0,
            }
          ],
        }),
      ]);
      await client().search('q', const [], 'r1').toList();
      await srv.close();
      expect(srv.captured.first['stream'], isTrue);
      expect(srv.captured.first['stream_options'],
          {'include_usage': true});
    });
  });

  group('上下文窗口', () {
    test('A3 只带最近 contextWindowTurns 轮', () async {
      // 内置最小窗口为 5 轮，低于 5 会被 clamp
      SharedPreferences.setMockInitialValues({
        'ai_search_context_window_turns': 5,
      });
      final srv = await serveSse([
        jsonEncode({
          'choices': [
            {
              'delta': {'content': 'x'},
              'index': 0,
            }
          ],
        }),
      ]);
      final history = [
        _turn('q1', 'a1'),
        _turn('q2', 'a2'),
        _turn('q3', 'a3'),
        _turn('q4', 'a4'),
        _turn('q5', 'a5'),
        _turn('q6', 'a6'),
      ];
      await client().search('q7', history, 'r1').toList();
      await srv.close();

      final msgs = srv.captured.first['messages'] as List;
      // 5 轮历史 = 10 条消息 + 本轮 1 条
      expect(msgs.length, 11);
      expect(msgs[0]['content'], 'q2', reason: '最早一轮必须被窗口裁掉');
      expect(msgs[8]['content'], 'q6');
      expect(msgs.last['content'], contains('q7'));
    });

    test('A4 超字节预算时裁剪最早轮次', () async {
      final srv = await serveSse([
        jsonEncode({
          'choices': [
            {
              'delta': {'content': 'x'},
              'index': 0,
            }
          ],
        }),
      ]);
      // 单轮就远超 48000 字节预算
      final big = 'x' * 30000;
      final history = [
        _turn('q1', big),
        _turn('q2', big),
        _turn('q3', big),
      ];
      await client().search('q4', history, 'r1').toList();
      await srv.close();

      final msgs = srv.captured.first['messages'] as List;
      expect(msgs.length, lessThan(7), reason: '必须裁剪到预算内');
      expect(msgs.last['content'], contains('q4'));
    });
  });

  group('问题改写与补充检索', () {
    test('A5 改写关闭：不做补充检索', () async {
      SharedPreferences.setMockInitialValues({'ai_search_rephrase': false});
      final srv = await serveSse([
        jsonEncode({
          'choices': [
            {
              'delta': {'content': 'x'},
              'index': 0,
            }
          ],
        }),
      ]);
      final tb = _NoTextbook();
      final retriever = QixueEvidenceRetriever(
        textbook: tb,
        questionSearch: (kw) async => const [],
        options: const QixueRetrievalOptions(allowCloudTextbook: false),
      );
      final c = OpenAiCompatibleClient(registry: reg, retriever: retriever)
        ..selectedCustomId = 'custom-1';
      final events = await c.search('细胞膜流动镶嵌模型中，磷脂的作用', const [], 'r1').toList();
      await srv.close();

      final st = events.firstWhere((e) => e.type == 'retrieval').data;
      expect(st['supplement_rounds'], 0);
      expect(st['question_queries'], 1);
    });

    test('A6 改写开启：用子句做补充检索', () async {
      SharedPreferences.setMockInitialValues({'ai_search_rephrase': true});
      final srv = await serveSse([
        jsonEncode({
          'choices': [
            {
              'delta': {'content': 'x'},
              'index': 0,
            }
          ],
        }),
      ]);
      final asked = <String>[];
      final retriever = QixueEvidenceRetriever(
        textbook: _NoTextbook(),
        questionSearch: (kw) async {
          asked.add(kw);
          return const [];
        },
        options: const QixueRetrievalOptions(allowCloudTextbook: false),
      );
      final c = OpenAiCompatibleClient(registry: reg, retriever: retriever)
        ..selectedCustomId = 'custom-1';
      final events = await c
          .search('细胞膜流动镶嵌模型中，磷脂双分子层的作用是什么？', const [], 'r1')
          .toList();
      await srv.close();

      final st = events.firstWhere((e) => e.type == 'retrieval').data;
      expect(st['supplement_rounds'], greaterThan(0),
          reason: '改写开启必须触发补充检索');
      expect(asked.length, greaterThan(1));
      expect(asked.first, contains('细胞膜'));
      // 补充词是子句，不是整句
      expect(asked.skip(1).any((k) => k.length < 30), isTrue);
    });

    test('A6b 无标点问题也具备改写能力（补充词非空）', () {
      // 真机 r14 实测：这句话无标点，标点子句为空导致补充词列表为空，
      // 改写设置形同未生效。修复后必须退回 3 字滑窗。
      //
      // 注意：具备改写能力 ≠ 一定发生补充检索。首次检索已充分时
      // supplement_rounds=0 完全合理，不作为缺陷。
      final kws = QixueEvidenceRetriever.supplementKeywordsFor(
        '内源性与外源性凝血途径的启动差异',
      );
      expect(kws, isNotEmpty);
      expect(kws.length, lessThanOrEqualTo(2));
      expect(kws.every((k) => k.length >= 3), isTrue);
    });

    test('A10 证据充分时不补检索（不浪费配额）', () async {
      SharedPreferences.setMockInitialValues({'ai_search_rephrase': true});
      final srv = await serveSse([
        jsonEncode({
          'choices': [
            {
              'delta': {'content': 'x'},
              'index': 0,
            }
          ],
        }),
      ]);
      // 教材一次给满预算 → _effective >= maxEvidence → 不补检索
      final tb = _FullTextbook();
      final retriever = QixueEvidenceRetriever(
        textbook: tb,
        questionSearch: (kw) async => const [],
        options: const QixueRetrievalOptions(
          allowCloudTextbook: true,
          maxEvidence: 3,
          maxTextbookEvidence: 3,
        ),
      );
      final c = OpenAiCompatibleClient(registry: reg, retriever: retriever)
        ..selectedCustomId = 'custom-1';
      final events = await c
          .search('细胞膜流动镶嵌模型中，磷脂双分子层的作用', const [], 'r1')
          .toList();
      await srv.close();

      final st = events.firstWhere((e) => e.type == 'retrieval').data;
      expect(tb.calls, 1, reason: '证据充分时不得重复检索');
      expect(st['textbook_requests'], 1);
      expect(st['supplement_rounds'], 0,
          reason: '首次已充分时补检索为 0 是合理行为');
    });

    test('A11 证据不足时允许有限补检索', () async {
      SharedPreferences.setMockInitialValues({'ai_search_rephrase': true});
      final srv = await serveSse([
        jsonEncode({
          'choices': [
            {
              'delta': {'content': 'x'},
              'index': 0,
            }
          ],
        }),
      ]);
      // 教材只给 1 条，预算 12 → 证据不足 → 允许有限补检索
      final tb = _HitTextbook();
      final retriever = QixueEvidenceRetriever(
        textbook: tb,
        questionSearch: (kw) async => const [],
        options: const QixueRetrievalOptions(allowCloudTextbook: true),
      );
      final c = OpenAiCompatibleClient(registry: reg, retriever: retriever)
        ..selectedCustomId = 'custom-1';
      final events = await c
          .search('细胞膜流动镶嵌模型中，磷脂双分子层的作用', const [], 'r1')
          .toList();
      await srv.close();

      final st = events.firstWhere((e) => e.type == 'retrieval').data;
      expect(st['supplement_rounds'], greaterThan(0),
          reason: '证据不足时必须允许补检索');
      expect(st['supplement_rounds'], lessThanOrEqualTo(2),
          reason: '补检索有上限，不得无限追加');
      expect(tb.calls, greaterThan(1));
    });
  });

  group('额度与选中态', () {
    test('A7 第三方额度未知时清空，不残留内置数字', () async {
      final c = AiSearchController(
        gateway: OpenAiCompatibleClient(registry: reg, retriever: null),
      );
      await c.refreshQuota();
      expect(c.quota, isNull, reason: '第三方额度未知时不得残留');
    });

    test('A8 选中模型按 prefs 同步，无需全局单例', () async {
      SharedPreferences.setMockInitialValues({
        'ai_custom_models': jsonEncode([
          {
            'id': 'custom-1',
            'display_name': 'gw',
            'base_url': 'http://127.0.0.1:1/v1',
            'model_id': 'm',
            'enabled': true,
          }
        ]),
        'ai_answer_model': 'stable',
      });
      final router = AiRouterGateway(registry: reg);
      expect(router.selectedModel, 'stable');

      // 模拟设置页在另一个实例上改了选择
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('ai_answer_model', 'custom-1');

      // 聊天页实例在下一轮 search 时必须对齐
      await router.search('q', const [], 'r1').drain<void>();
      expect(router.selectedModel, 'custom-1');
    });
  });
}

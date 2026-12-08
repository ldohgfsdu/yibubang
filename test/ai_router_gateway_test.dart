// AiRouterGateway 路由与单选互斥测试（G0.5-A）
//
// 锁定任务书四条语义：
//   1 第三方模型与内置模型同目录、严格单选互斥
//   2 任意时刻只有一个回答模型生效
//   3 选中第三方后完全替换内置生成路径，不双调、不静默回退
//   4 选择状态可持久化并恢复
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:yibubang/models/ai_search.dart';
import 'package:yibubang/services/ai_search_client.dart';
import 'package:yibubang/services/openai_compatible_client.dart';

class FakeKeyStore implements AiKeyStore {
  final Map<String, String> data = {};
  @override
  Future<String?> read(String k) async => data[k];
  @override
  Future<void> write(String k, String v) async => data[k] = v;
  @override
  Future<void> delete(String k) async => data.remove(k);
}

/// 记录调用次数的内置网关替身
class SpyBuiltin implements AiSearchGateway, AiModelGateway {
  int searchCalls = 0;
  int modelCalls = 0;
  String selected = 'stable';

  @override
  String get selectedModel => selected;

  @override
  Future<AiModelCatalog> models({bool refresh = false}) async {
    modelCalls++;
    return AiModelCatalog(
      models: const [
        AiAnswerModel(
          id: 'stable',
          label: '自动（稳定版）',
          resolvedModel: 'stable',
          contextWindow: '128K',
        ),
        AiAnswerModel(
          id: 'gemini-flash',
          label: 'Gemini Flash',
          resolvedModel: 'gemini-flash',
          contextWindow: '128K',
        ),
      ],
      sourceUrl: 'test',
      fetchedAt: DateTime.fromMillisecondsSinceEpoch(0),
    );
  }

  @override
  Future<void> selectModel(String model) async => selected = model;

  @override
  Future<AiQuota> quota() async =>
      const AiQuota(remaining: 10, limit: 200, day: '2026-12-08');

  @override
  Stream<AiStreamEvent> search(String q, List<AiTurn> h, String id) async* {
    searchCalls++;
    yield const AiStreamEvent('delta', {'text': 'builtin'});
    yield const AiStreamEvent('done', {});
  }

  @override
  void cancel() {}
  @override
  void dispose() {}
}

/// 记录调用次数的第三方替身
class SpyThirdParty implements AiSearchGateway {
  int searchCalls = 0;
  String? selectedCustomId;
  List<AiStreamEvent> events = const [];

  @override
  Future<AiQuota> quota() async =>
      const AiQuota(remaining: -1, limit: -1, day: '');

  @override
  Stream<AiStreamEvent> search(String q, List<AiTurn> h, String id) async* {
    searchCalls++;
    for (final e in events) {
      yield e;
    }
  }

  @override
  void cancel() {}
  @override
  void dispose() {}
}

void main() {
  late FakeKeyStore keys;
  late AiModelRegistry reg;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    keys = FakeKeyStore();
    reg = AiModelRegistry.withKeyStore(keys);
  });

  Future<void> addCustom(String id, {String modelId = 'deepseek-chat'}) async {
    await reg.saveAtomically(
      CustomAiModel(
        id: id,
        displayName: '自定义 $id',
        baseUrl: 'https://api.example.com/v1',
        modelId: modelId,
      ),
      'sk-$id',
    );
  }

  test('S1 目录同时包含内置与第三方，且 id 不重复', () async {
    await addCustom('custom-1');
    final router = AiRouterGateway(
      builtin: SpyBuiltin(),
      thirdParty: SpyThirdParty(),
      registry: reg,
    );
    final catalog = await router.models();
    final ids = catalog.models.map((m) => m.id).toList();
    expect(ids, containsAll(['stable', 'gemini-flash', 'custom-1']));
    expect(ids.toSet().length, ids.length, reason: 'id 不得重复');
  });

  test('S2 选中第三方 → 只走第三方，内置 search 零调用', () async {
    await addCustom('custom-1');
    final builtin = SpyBuiltin();
    final third = SpyThirdParty();
    final router = AiRouterGateway(
      builtin: builtin,
      thirdParty: third,
      registry: reg,
    );
    await router.selectModel('custom-1');
    await router.search('q', const [], 'r1').toList();

    expect(third.searchCalls, 1);
    expect(builtin.searchCalls, 0, reason: '不得同时调用内置生成');
  });

  test('S3 选中内置 → 只走内置，第三方零调用', () async {
    await addCustom('custom-1');
    final builtin = SpyBuiltin();
    final third = SpyThirdParty();
    final router = AiRouterGateway(
      builtin: builtin,
      thirdParty: third,
      registry: reg,
    );
    await router.selectModel('gemini-flash');
    await router.search('q', const [], 'r1').toList();

    expect(builtin.searchCalls, 1);
    expect(third.searchCalls, 0);
  });

  test('S4 第三方失败不静默回退内置', () async {
    await addCustom('custom-1');
    final builtin = SpyBuiltin();
    final third = SpyThirdParty()
      ..events = const [AiStreamEvent('error', {'message': 'Key 无效'})];
    final router = AiRouterGateway(
      builtin: builtin,
      thirdParty: third,
      registry: reg,
    );
    await router.selectModel('custom-1');
    final got = await router.search('q', const [], 'r1').toList();

    expect(got.any((e) => e.type == 'error'), isTrue);
    expect(builtin.searchCalls, 0, reason: '失败后也不得回退内置');
  });

  test('S5 切换模型后只有一个生效（再次查询目录仍完整）', () async {
    await addCustom('custom-1');
    await addCustom('custom-2');
    final builtin = SpyBuiltin();
    final third = SpyThirdParty();
    final router = AiRouterGateway(
      builtin: builtin,
      thirdParty: third,
      registry: reg,
    );
    await router.selectModel('custom-1');
    expect(router.selectedModel, 'custom-1');
    await router.selectModel('stable');
    expect(router.selectedModel, 'stable');
    expect((await router.models()).models.length, 4);
  });

  test('S6 选择状态持久化并可恢复', () async {
    await addCustom('custom-1');
    final r1 = AiRouterGateway(
      builtin: SpyBuiltin(),
      thirdParty: SpyThirdParty(),
      registry: reg,
    );
    await r1.selectModel('custom-1');

    final r2 = AiRouterGateway(
      builtin: SpyBuiltin(),
      thirdParty: SpyThirdParty(),
      registry: reg,
    );
    await r2.restoreSelection();
    expect(r2.selectedModel, 'custom-1');
  });

  test('S7 已删除的第三方被恢复选中时，路由仍不落到内置', () async {
    final builtin = SpyBuiltin();
    final third = SpyThirdParty()
      ..events = const [AiStreamEvent('error', {'message': '配置已删除'})];
    final router = AiRouterGateway(
      builtin: builtin,
      thirdParty: third,
      registry: reg,
    );
    // 直接写入一个不存在的 id
    await router.selectModel('custom-gone');
    await router.search('q', const [], 'r1').toList();
    expect(builtin.searchCalls, 0, reason: '不存在的第三方也必须报错而非回退');
  });

  test('S8 停用的第三方不出现在目录中', () async {
    await reg.saveAtomically(
      const CustomAiModel(
        id: 'custom-off',
        displayName: '停用',
        baseUrl: 'https://api.example.com/v1',
        modelId: 'm',
        enabled: false,
      ),
      'sk',
    );
    final router = AiRouterGateway(
      builtin: SpyBuiltin(),
      thirdParty: SpyThirdParty(),
      registry: reg,
    );
    final ids = (await router.models()).models.map((m) => m.id);
    expect(ids.contains('custom-off'), isFalse);
  });
}

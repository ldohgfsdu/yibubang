// AiModelRegistry 持久化与回滚单元测试（G0.5-A）
//
// 覆盖 widget 测试不便于验证的部分：原子保存的补偿回滚、
// 不完整配置识别、删除级联清理 Key。
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:yibubang/services/openai_compatible_client.dart';

class FakeKeyStore implements AiKeyStore {
  final Map<String, String> data = {};
  bool failWrite = false;
  bool failDelete = false;

  @override
  Future<String?> read(String key) async => data[key];

  @override
  Future<void> write(String key, String value) async {
    if (failWrite) throw Exception('keystore unavailable');
    data[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    if (failDelete) throw Exception('delete failed');
    data.remove(key);
  }
}

CustomAiModel model(String id, {String modelId = 'm'}) => CustomAiModel(
      id: id,
      displayName: 'name-$id',
      baseUrl: 'https://api.example.com/v1',
      modelId: modelId,
    );

void main() {
  late FakeKeyStore keys;
  late AiModelRegistry reg;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    keys = FakeKeyStore();
    reg = AiModelRegistry.withKeyStore(keys);
  });

  test('R1 空表首次 upsert 不抛异常（不可变列表回归）', () async {
    expect(await reg.list(), isEmpty);
    await reg.upsert(model('custom-1'));
    expect((await reg.list()).length, 1);
  });

  test('R2 多次 upsert 同一 id 为更新而非追加', () async {
    await reg.upsert(model('custom-1', modelId: 'a'));
    await reg.upsert(model('custom-1', modelId: 'b'));
    final all = await reg.list();
    expect(all.length, 1);
    expect(all.first.modelId, 'b');
  });

  test('R3 原子保存成功：配置与 Key 同时存在', () async {
    await reg.saveAtomically(model('custom-1'), 'sk-1');
    expect((await reg.list()).length, 1);
    expect(await reg.readKey('custom-1'), 'sk-1');
  });

  test('R4 Key 写失败 → 配置回滚，不留残留', () async {
    keys.failWrite = true;
    await expectLater(
      reg.saveAtomically(model('custom-1'), 'sk-1'),
      throwsA(isA<AiModelSaveException>()
          .having((e) => e.step, 'step', 'key')),
    );
    expect(await reg.list(), isEmpty, reason: '新增失败不得留下配置');
    expect(keys.data, isEmpty);
  });

  test('R5 编辑时 Key 写失败 → 恢复旧配置与旧 Key', () async {
    await reg.saveAtomically(model('custom-1', modelId: 'old'), 'sk-old');

    keys.failWrite = true;
    await expectLater(
      reg.saveAtomically(model('custom-1', modelId: 'new'), 'sk-new'),
      throwsA(isA<AiModelSaveException>()),
    );

    final all = await reg.list();
    expect(all.length, 1);
    expect(all.first.modelId, 'old', reason: '必须恢复旧配置');
    expect(await reg.readKey('custom-1'), 'sk-old', reason: '必须恢复旧 Key');
  });

  test('R6 remove 同时删除配置与 Key', () async {
    await reg.saveAtomically(model('custom-1'), 'sk-1');
    await reg.remove('custom-1');
    expect(await reg.list(), isEmpty);
    expect(await reg.readKey('custom-1'), isNull);
  });

  test('R7 findIncomplete 识别有配置无 Key', () async {
    // 只写配置不写 Key，模拟保存中途中断
    await reg.upsert(model('custom-1'));
    final bad = await reg.findIncomplete();
    expect(bad.length, 1);
    expect(bad.first.id, 'custom-1');
  });

  test('R8 probeSecureStorage 可用时返回 null', () async {
    expect(await reg.probeSecureStorage(), isNull);
    expect(keys.data.containsKey('__qixue_secure_probe__'), isFalse,
        reason: '探针键必须清理');
  });

  test('R9 probeSecureStorage 写入失败时返回原因', () async {
    keys.failWrite = true;
    expect(await reg.probeSecureStorage(), isNotNull);
  });

  test('R10 损坏的 JSON 按空表启动，但保留原文不静默覆盖', () async {
    SharedPreferences.setMockInitialValues({'ai_custom_models': 'not-json'});
    final r2 = AiModelRegistry.withKeyStore(FakeKeyStore());

    expect(await r2.list(), isEmpty, reason: '界面需能正常启动');
    expect(await r2.corruptBackup(), 'not-json', reason: '必须保留损坏原文供恢复');

    // 覆盖后备份仍在
    await r2.upsert(model('custom-1'));
    expect((await r2.list()).length, 1);
    expect(await r2.corruptBackup(), 'not-json', reason: '新数据不得冲掉备份');

    // 用户确认丢弃后才清除
    await r2.clearCorruptBackup();
    expect(await r2.corruptBackup(), isNull);
  });
}

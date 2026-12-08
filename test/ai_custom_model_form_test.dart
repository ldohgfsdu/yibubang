// 自定义模型表单 · Widget 回归测试（G0.5-A）
//
// 目的：把 F-11（保存静默失败）、F-12（保存按钮恒禁用）这类
// 基础交互缺陷挡在打包之前。
//
// 不依赖平台 Keystore：通过 AiKeyStore 内存实现注入。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:yibubang/services/openai_compatible_client.dart';
import 'package:yibubang/widgets/ai_custom_model_dialog.dart';

/// 内存 KeyStore：可配置写入失败，用于验证回滚
class FakeKeyStore implements AiKeyStore {
  final Map<String, String> data = {};
  bool failWrite = false;
  int writeCount = 0;

  @override
  Future<String?> read(String key) async => data[key];

  @override
  Future<void> write(String key, String value) async {
    writeCount++;
    if (failWrite) throw Exception('keystore unavailable');
    data[key] = value;
  }

  @override
  Future<void> delete(String key) async => data.remove(key);
}

void main() {
  late FakeKeyStore keys;
  late AiModelRegistry registry;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    keys = FakeKeyStore();
    registry = AiModelRegistry.withKeyStore(keys);
  });

  Future<void> openEditor(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: AiCustomModelDialog(registry: registry)),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('新增模型'));
    await tester.pumpAndSettle();
  }

  /// 找到「保存」按钮是否可用
  bool saveEnabled(WidgetTester tester) {
    final btn = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, '保存'),
    );
    return btn.onPressed != null;
  }

  Future<void> fillRequired(
    WidgetTester tester, {
    String baseUrl = 'https://api.example.com/v1',
    String modelId = 'test-model',
    String key = 'sk-test',
  }) async {
    final fields = find.byType(TextField);
    await tester.enterText(fields.at(1), baseUrl); // Base URL
    await tester.enterText(fields.at(2), modelId); // 模型 ID
    await tester.enterText(fields.at(3), key); // API Key
    await tester.pump();
  }

  testWidgets('T1 空白表单禁止保存', (tester) async {
    await openEditor(tester);
    expect(saveEnabled(tester), isFalse);
  });

  testWidgets('T2 必填字段全部有效 → 允许保存', (tester) async {
    await openEditor(tester);
    await fillRequired(tester);
    expect(saveEnabled(tester), isTrue, reason: 'F-12：填满后必须可点');
  });

  testWidgets('T3 清空必填字段 → 重新禁用', (tester) async {
    await openEditor(tester);
    await fillRequired(tester);
    expect(saveEnabled(tester), isTrue);

    await tester.enterText(find.byType(TextField).at(3), ''); // 清空 Key
    await tester.pump();
    expect(saveEnabled(tester), isFalse, reason: '清空 Key 后应重新禁用');
  });

  testWidgets('T4 程序化 setText（模拟模型列表点选）→ 刷新保存状态', (tester) async {
    await openEditor(tester);
    final fields = find.byType(TextField);
    await tester.enterText(fields.at(1), 'https://api.example.com/v1');
    await tester.enterText(fields.at(3), 'sk-test');
    await tester.pump();
    // 此时缺模型 ID
    expect(saveEnabled(tester), isFalse);

    // 直接改 controller，模拟点选列表项（不走键盘输入）
    final idField = tester.widget<TextField>(fields.at(2));
    idField.controller!.text = 'picked-from-list';
    await tester.pump();
    expect(saveEnabled(tester), isTrue,
        reason: 'controller 监听必须覆盖程序化赋值');
  });

  testWidgets('T5 保存成功 → 配置与 Key 均持久化', (tester) async {
    await openEditor(tester);
    await fillRequired(tester, modelId: 'persist-model');
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();

    final list = await registry.list();
    expect(list.length, 1);
    expect(list.first.modelId, 'persist-model');
    expect(await registry.readKey(list.first.id), 'sk-test');
  });

  testWidgets('T6 保存失败 → 保留表单并显示错误', (tester) async {
    keys.failWrite = true;
    await openEditor(tester);
    await fillRequired(tester);
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();

    // 错误可见
    expect(find.textContaining('保存失败'), findsOneWidget);
    // 表单仍在（弹窗未关闭）
    expect(find.widgetWithText(FilledButton, '保存'), findsOneWidget);
    // 没有留下半成品配置
    expect(await registry.list(), isEmpty);
  });

  testWidgets('T7 连续点击保存 → 仅执行一次', (tester) async {
    await openEditor(tester);
    await fillRequired(tester);

    final before = keys.writeCount;
    final btn = find.widgetWithText(FilledButton, '保存');

    // 同一帧内连点两次：_saving 应阻断第二次
    await tester.tap(btn);
    await tester.tap(btn, warnIfMissed: false);
    await tester.pumpAndSettle();

    expect(keys.writeCount - before, 1, reason: 'Key 只应写一次');
    expect((await registry.list()).length, 1);
  });
}

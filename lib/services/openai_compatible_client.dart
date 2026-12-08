// 第三方模型接入（G0.5-A）
//
// 设计原则：
//   1 只实现 OpenAI-compatible 协议，不引入 SDK
//   2 产出与内置后端**完全相同**的 AiStreamEvent 序列（phase/model/delta/answer/done/error），
//     上层 controller 与 UI 零改动
//   3 API Key 只进 flutter_secure_storage，不进日志、不进普通 prefs、不进备份
//   4 第三方失败一律产出 error 事件，**不回退内置模型、不重试**
//   5 非敏感配置（显示名、Base URL、模型 ID）存 SharedPreferences
import 'dart:async';
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../models/ai_search.dart';
import 'ai_search_client.dart';

/// 一个用户自建的 OpenAI-compatible 模型配置。
///
/// [id] 是本地唯一标识，与 [modelId]（服务商侧的模型名）分开，
/// 便于同一服务商下挂多个模型而不互相覆盖。
class CustomAiModel {
  const CustomAiModel({
    required this.id,
    required this.displayName,
    required this.baseUrl,
    required this.modelId,
    this.enabled = true,
    this.temperature,
  });

  final String id;
  final String displayName;

  /// 形如 `https://api.example.com/v1`，末尾斜杠会被规范化掉
  final String baseUrl;
  final String modelId;
  final bool enabled;
  final double? temperature;

  String get normalizedBaseUrl =>
      baseUrl.endsWith('/') ? baseUrl.substring(0, baseUrl.length - 1) : baseUrl;

  CustomAiModel copyWith({
    String? displayName,
    String? baseUrl,
    String? modelId,
    bool? enabled,
    double? temperature,
  }) =>
      CustomAiModel(
        id: id,
        displayName: displayName ?? this.displayName,
        baseUrl: baseUrl ?? this.baseUrl,
        modelId: modelId ?? this.modelId,
        enabled: enabled ?? this.enabled,
        temperature: temperature ?? this.temperature,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'display_name': displayName,
        'base_url': baseUrl,
        'model_id': modelId,
        'enabled': enabled,
        if (temperature != null) 'temperature': temperature,
      };

  factory CustomAiModel.fromJson(Map<String, dynamic> j) => CustomAiModel(
        id: j['id'] as String,
        displayName: j['display_name'] as String? ?? '',
        baseUrl: j['base_url'] as String? ?? '',
        modelId: j['model_id'] as String? ?? '',
        enabled: j['enabled'] != false,
        temperature: (j['temperature'] as num?)?.toDouble(),
      );

  /// 转成模型目录项，让设置页的原列表直接渲染
  AiAnswerModel toCatalogModel() => AiAnswerModel(
        id: id,
        label: displayName.isEmpty ? modelId : displayName,
        resolvedModel: modelId,
        contextWindow: '',
        availability: 'custom',
      );
}

/// 自定义模型的持久化：配置走 prefs，Key 走安全存储。
class AiModelRegistry {
  AiModelRegistry._();
  static final AiModelRegistry instance = AiModelRegistry._();

  static const String _prefsKey = 'ai_custom_models';
  static const String _keyPrefix = 'ai_custom_apikey_';

  static const FlutterSecureStorage _secure = FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
  );

  Future<List<CustomAiModel>> list() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_prefsKey);
    if (raw == null || raw.isEmpty) return const [];
    try {
      final arr = jsonDecode(raw) as List;
      return arr
          .map((e) => CustomAiModel.fromJson(Map<String, dynamic>.from(e as Map)))
          .toList();
    } catch (_) {
      return const [];
    }
  }

  Future<void> _saveAll(List<CustomAiModel> models) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _prefsKey,
      jsonEncode(models.map((m) => m.toJson()).toList()),
    );
  }

  Future<void> upsert(CustomAiModel model) async {
    final all = await list();
    final idx = all.indexWhere((m) => m.id == model.id);
    if (idx >= 0) {
      all[idx] = model;
    } else {
      all.add(model);
    }
    await _saveAll(all);
  }

  Future<void> remove(String id) async {
    final all = await list();
    all.removeWhere((m) => m.id == id);
    await _saveAll(all);
    await deleteKey(id);
  }

  Future<CustomAiModel?> byId(String id) async {
    for (final m in await list()) {
      if (m.id == id) return m;
    }
    return null;
  }

  // ---- API Key：只走安全存储 ----

  Future<String?> readKey(String modelId) async {
    try {
      return await _secure.read(key: '$_keyPrefix$modelId');
    } catch (_) {
      return null;
    }
  }

  Future<void> writeKey(String modelId, String key) async {
    await _secure.write(key: '$_keyPrefix$modelId', value: key);
  }

  Future<void> deleteKey(String modelId) async {
    try {
      await _secure.delete(key: '$_keyPrefix$modelId');
    } catch (_) {
      // 安全存储不可用时不阻断删除配置
    }
  }

  /// 生成不与现有配置冲突的本地 id
  Future<String> newId() async {
    final all = await list();
    var n = all.length + 1;
    while (all.any((m) => m.id == 'custom-$n')) {
      n++;
    }
    return 'custom-$n';
  }
}

/// OpenAI-compatible 客户端。
///
/// 只做协议转换 + 错误映射，不承担任何业务规则。
class OpenAiCompatibleClient implements AiSearchGateway {
  OpenAiCompatibleClient({
    required this.registry,
    http.Client Function()? clientFactory,
  }) : _clientFactory = clientFactory ?? http.Client.new;

  final AiModelRegistry registry;
  final http.Client Function() _clientFactory;

  http.Client? _active;
  int _cancellation = 0;
  bool _disposed = false;

  /// 当前选中的自定义模型 id（由 AiRouterGateway 维护）
  String? selectedCustomId;

  @override
  Future<AiQuota> quota() async {
    // 第三方额度由服务商掌握，应用侧不编造数字
    return AiQuota(remaining: -1, limit: -1, day: '');
  }

  String _mapHttpError(int code, String body) {
    String detail = '';
    try {
      final j = jsonDecode(body);
      if (j is Map) {
        final e = j['error'];
        if (e is Map && e['message'] is String) {
          detail = e['message'] as String;
        } else if (j['message'] is String) {
          detail = j['message'] as String;
        }
      }
    } catch (_) {
      // 非 JSON 响应体不解析
    }
    final suffix = detail.isEmpty ? '' : '：$detail';
    switch (code) {
      case 401:
      case 403:
        return 'API Key 无效或没有权限$suffix';
      case 404:
        return '模型或端点不存在，请检查 Base URL 与模型 ID$suffix';
      case 429:
        return '请求过于频繁或额度不足$suffix';
      case 400:
        return '请求被拒绝，请检查模型 ID 与参数$suffix';
      default:
        if (code >= 500) return '服务商服务异常（$code）$suffix';
        return '请求失败（$code）$suffix';
    }
  }

  @override
  Stream<AiStreamEvent> search(
    String question,
    List<AiTurn> history,
    String requestId,
  ) async* {
    final cancellation = _cancellation;
    final id = selectedCustomId;
    if (id == null) {
      yield const AiStreamEvent('error', {'message': '未选择第三方模型'});
      return;
    }
    final model = await registry.byId(id);
    if (model == null) {
      yield const AiStreamEvent('error', {'message': '模型配置已删除，请重新选择'});
      return;
    }
    final key = await registry.readKey(id);
    if (key == null || key.isEmpty) {
      yield const AiStreamEvent('error', {'message': '该模型未配置 API Key'});
      return;
    }
    if (_disposed || cancellation != _cancellation) return;

    final messages = <Map<String, String>>[];
    for (final t in history.where((t) => t.status == 'complete')) {
      if (t.question.trim().isEmpty || t.answer.trim().isEmpty) continue;
      messages.add({'role': 'user', 'content': t.question});
      messages.add({'role': 'assistant', 'content': t.answer});
    }
    // 与内置路径一致的上下文裁剪：按字符预算截断最早轮次
    while (messages.length > 2 &&
        messages.fold<int>(0, (s, m) => s + (m['content']?.length ?? 0)) >
            48000) {
      messages.removeRange(0, 2);
    }
    messages.add({'role': 'user', 'content': question});

    final body = <String, dynamic>{
      'model': model.modelId,
      'messages': messages,
      'stream': true,
      'stream_options': {'include_usage': true},
    };
    if (model.temperature != null) body['temperature'] = model.temperature;

    final client = _clientFactory();
    _active = client;
    try {
      final request =
          http.Request('POST', Uri.parse('${model.normalizedBaseUrl}/chat/completions'))
            ..headers.addAll({
              'Content-Type': 'application/json',
              'Authorization': 'Bearer $key',
              'Accept': 'text/event-stream',
            })
            ..body = jsonEncode(body);

      final response =
          await client.send(request).timeout(const Duration(seconds: 30));
      if (response.statusCode != 200) {
        final text = await response.stream.bytesToString();
        yield AiStreamEvent('error', {
          'message': _mapHttpError(response.statusCode, text),
          'status': response.statusCode,
        });
        return;
      }

      yield AiStreamEvent('model', {'id': model.modelId});
      yield const AiStreamEvent('phase', {'message': '正在生成回答'});

      final buffer = StringBuffer();
      var sawDone = false;
      var usageReported = false;

      await for (final payload in _decodeSse(
        response.stream.timeout(const Duration(seconds: 120)),
      )) {
        if (_disposed || cancellation != _cancellation) return;
        if (payload == '[DONE]') {
          sawDone = true;
          break;
        }
        Map<String, dynamic> frame;
        try {
          frame = Map<String, dynamic>.from(jsonDecode(payload) as Map);
        } catch (_) {
          continue; // 忽略无法解析的心跳帧
        }
        if (frame['error'] is Map) {
          final msg = (frame['error'] as Map)['message'] as String? ?? '服务商返回错误';
          yield AiStreamEvent('error', {'message': msg});
          return;
        }
        final choices = frame['choices'];
        if (choices is List && choices.isNotEmpty) {
          final delta = (choices.first as Map)['delta'];
          if (delta is Map) {
            final text = delta['content'];
            if (text is String && text.isNotEmpty) {
              buffer.write(text);
              yield AiStreamEvent('delta', {'text': text});
            }
          }
        }
        final usage = frame['usage'];
        if (usage is Map && !usageReported) {
          usageReported = true;
          yield AiStreamEvent('usage', {
            'prompt_tokens': usage['prompt_tokens'],
            'completion_tokens': usage['completion_tokens'],
            'total_tokens': usage['total_tokens'],
            'source': 'provider',
          });
        }
      }

      if (!sawDone && buffer.isEmpty) {
        yield const AiStreamEvent('error', {'message': '连接中断，未收到任何内容'});
        return;
      }
      yield const AiStreamEvent('done', {});
    } on TimeoutException {
      yield const AiStreamEvent('error', {'message': '连接超时，请稍后重试'});
    } on http.ClientException {
      yield const AiStreamEvent('error', {'message': '连接失败，请检查网络'});
    } catch (e) {
      yield AiStreamEvent('error', {'message': '第三方模型调用失败：$e'});
    } finally {
      client.close();
      if (identical(_active, client)) _active = null;
    }
  }

  /// OpenAI SSE：`data: {json}` 逐行，结束为 `data: [DONE]`
  Stream<String> _decodeSse(Stream<List<int>> bytes) async* {
    final lines = bytes.transform(utf8.decoder).transform(const LineSplitter());
    await for (final line in lines) {
      if (line.isEmpty) continue;
      if (!line.startsWith('data:')) continue;
      final payload = line.substring(5).trim();
      if (payload.isEmpty) continue;
      yield payload;
    }
  }

  @override
  void cancel() {
    ++_cancellation;
    _active?.close();
    _active = null;
  }

  @override
  void dispose() {
    _disposed = true;
    cancel();
  }
}

/// 统一模型路由：内置走原路径，第三方走独立生成路径。
///
/// 只做分发，不做回退：第三方失败时把 error 事件原样交给上层。
class AiRouterGateway implements AiSearchGateway, AiModelGateway {
  AiRouterGateway({
    AiSearchClient? builtin,
    OpenAiCompatibleClient? thirdParty,
    AiModelRegistry? registry,
  })  : _registry = registry ?? AiModelRegistry.instance,
        builtin = builtin ?? AiSearchClient() {
    this.thirdParty = thirdParty ??
        OpenAiCompatibleClient(registry: _registry);
  }

  final AiModelRegistry _registry;
  final AiSearchClient builtin;
  late final OpenAiCompatibleClient thirdParty;

  String _selected = 'stable';

  bool get _isThirdParty => _selected.startsWith('custom-');

  /// 启动时从 prefs 恢复上次选中的模型（含第三方）
  Future<void> restoreSelection() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString('ai_answer_model');
    if (saved == null || saved.isEmpty) return;
    _selected = saved;
    thirdParty.selectedCustomId = saved.startsWith('custom-') ? saved : null;
    if (!_isThirdParty) {
      await builtin.selectModel(saved);
    }
  }

  @override
  String get selectedModel => _selected;

  @override
  Future<AiModelCatalog> models({bool refresh = false}) async {
    final base = await builtin.models(refresh: refresh);
    final customs = (await _registry.list())
        .where((m) => m.enabled)
        .map((m) => m.toCatalogModel())
        .toList();
    return AiModelCatalog(
      models: [...base.models, ...customs],
      sourceUrl: base.sourceUrl,
      fetchedAt: base.fetchedAt,
      stale: base.stale,
      catalogType: base.catalogType,
    );
  }

  @override
  Future<void> selectModel(String model) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('ai_answer_model', model);
    _selected = model;
    thirdParty.selectedCustomId = model.startsWith('custom-') ? model : null;
    // 内置选中态同步给原客户端，避免两条路径各存一份
    if (!_isThirdParty) {
      await builtin.selectModel(model);
    }
  }

  @override
  Future<AiQuota> quota() =>
      _isThirdParty ? thirdParty.quota() : builtin.quota();

  @override
  Stream<AiStreamEvent> search(
    String question,
    List<AiTurn> history,
    String requestId,
  ) {
    if (_isThirdParty) {
      thirdParty.selectedCustomId = _selected;
      return thirdParty.search(question, history, requestId);
    }
    return builtin.search(question, history, requestId);
  }

  @override
  void cancel() {
    builtin.cancel();
    thirdParty.cancel();
  }

  @override
  void dispose() {
    builtin.dispose();
    thirdParty.dispose();
  }
}

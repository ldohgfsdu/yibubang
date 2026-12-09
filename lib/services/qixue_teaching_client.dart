// 奇学个性化教学 · 生成客户端
//
// 复用 B 阶段第三方能力：模型注册表（AiModelRegistry）、API Key 安全存储、
// OpenAI 兼容协议与错误映射语义。教学调用只做一次非流式请求，失败不重试、
// 不回退内置（与 B 阶段一致）。
//
// 边界：
//   1 不写任何会话存储（不进 AiSearchSessions / AiSearchTurns）
//   2 不引入工具调用 / 结构化输出：请求体只有 model / messages / stream / temperature
//   3 模型输出不写权威数据，由调用方写入教学记录表
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'openai_compatible_client.dart' show AiModelRegistry, CustomAiModel;

class TeachingGeneration {
  const TeachingGeneration({
    required this.text,
    required this.modelConfigId,
    required this.modelId,
    this.promptTokens,
    this.completionTokens,
  });

  final String text;
  final String modelConfigId;
  final String modelId;
  final int? promptTokens;
  final int? completionTokens;
}

class TeachingUnavailable implements Exception {
  TeachingUnavailable(this.message);
  final String message;
  @override
  String toString() => 'TeachingUnavailable: $message';
}

/// 生成入口抽象：教学服务只依赖这个接口，便于注入替身做闭环测试
abstract class TeachingGenerator {
  Future<TeachingGeneration> generate({
    required List<Map<String, String>> messages,
  });
}

class QixueTeachingClient implements TeachingGenerator {
  QixueTeachingClient({
    AiModelRegistry? registry,
    http.Client Function()? clientFactory,
    this.connectTimeout = const Duration(seconds: 30),
    this.readTimeout = const Duration(seconds: 90),
  })  : _registry = registry ?? AiModelRegistry.instance,
        _clientFactory = clientFactory ?? http.Client.new;

  final AiModelRegistry _registry;
  final http.Client Function() _clientFactory;
  final Duration connectTimeout;
  final Duration readTimeout;

  /// 与 AiRouterGateway 相同的选中模型键
  static const String selectedModelKey = 'ai_answer_model';
  static const String thirdPartyPrefix = 'custom-';

  @override
  Future<TeachingGeneration> generate({
    required List<Map<String, String>> messages,
  }) async {
    final model = await _resolveModel();
    final key = await _registry.readKey(model.id);
    if (key == null || key.isEmpty) {
      throw TeachingUnavailable('第三方模型未配置 API Key');
    }

    final body = <String, dynamic>{
      'model': model.modelId,
      'messages': messages,
      'stream': false,
      if (model.temperature != null) 'temperature': model.temperature,
    };

    final client = _clientFactory();
    try {
      final request = http.Request(
        'POST',
        Uri.parse('${model.normalizedBaseUrl}/chat/completions'),
      )
        ..headers.addAll({
          'Content-Type': 'application/json',
          'Authorization': 'Bearer $key',
          'Accept': 'application/json',
        })
        ..body = jsonEncode(body);

      final response = await client.send(request).timeout(connectTimeout);
      final raw = await response.stream.bytesToString().timeout(readTimeout);

      if (response.statusCode != 200) {
        // 失败不重试、不回退内置
        throw TeachingUnavailable(mapHttpError(response.statusCode, raw));
      }

      Map<String, dynamic> json;
      try {
        json = Map<String, dynamic>.from(jsonDecode(raw) as Map);
      } catch (_) {
        throw TeachingUnavailable('服务商返回格式无法解析');
      }
      if (json['error'] is Map) {
        final msg = (json['error'] as Map)['message'];
        throw TeachingUnavailable(msg is String ? msg : '服务商返回错误');
      }

      final choices = json['choices'];
      var content = '';
      if (choices is List && choices.isNotEmpty) {
        final message = (choices.first as Map)['message'];
        if (message is Map) {
          final text = message['content'];
          if (text is String) content = text;
        }
      }
      if (content.isEmpty) {
        throw TeachingUnavailable('服务商未返回任何内容');
      }

      final usage = json['usage'];
      return TeachingGeneration(
        text: content,
        modelConfigId: model.id,
        modelId: model.modelId,
        promptTokens: usage is Map ? (usage['prompt_tokens'] as num?)?.toInt() : null,
        completionTokens:
            usage is Map ? (usage['completion_tokens'] as num?)?.toInt() : null,
      );
    } finally {
      client.close();
    }
  }

  Future<CustomAiModel> _resolveModel() async {
    final prefs = await SharedPreferences.getInstance();
    final selected = prefs.getString(selectedModelKey) ?? '';
    if (!selected.startsWith(thirdPartyPrefix)) {
      throw TeachingUnavailable(
        '未选择第三方模型：教学复用 B 阶段第三方生成路径，不回退内置',
      );
    }
    final model = await _registry.byId(selected);
    if (model == null) {
      throw TeachingUnavailable('第三方模型配置已删除');
    }
    if (!model.enabled) {
      throw TeachingUnavailable('第三方模型配置已停用');
    }
    return model;
  }

  /// 与 B 阶段一致的错误映射语义（教学侧不依赖客户端私有方法）
  static String mapHttpError(int code, String body) {
    var detail = '';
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
}

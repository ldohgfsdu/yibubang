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

import 'package:flutter/foundation.dart';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../models/ai_search.dart';
import '../models/ai_search_options.dart';
import 'ai_search_client.dart';
import 'qixue_evidence_retriever.dart';
import '../repositories/question_search_repository.dart';
import 'textbook_client.dart';

/// API Key 存储抽象。
///
/// 生产实现走 flutter_secure_storage；测试注入内存实现，
/// 避免 widget 测试依赖平台 Keystore。
abstract class AiKeyStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

class _SecureKeyStore implements AiKeyStore {
  static const FlutterSecureStorage _storage = FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
  );

  @override
  Future<String?> read(String key) => _storage.read(key: key);

  @override
  Future<void> write(String key, String value) =>
      _storage.write(key: key, value: value);

  @override
  Future<void> delete(String key) => _storage.delete(key: key);
}

/// 原子保存失败：区分「配置失败」与「Key 失败」，并带出回滚是否也失败。
class AiModelSaveException implements Exception {
  const AiModelSaveException({
    required this.step,
    required this.message,
    required this.cause,
    this.rollbackError,
  });

  /// 'config' | 'key'
  final String step;
  final String message;
  final Object cause;

  /// 非空表示回滚也失败了，数据可能处于不一致状态，必须明确告知用户
  final Object? rollbackError;

  bool get rollbackFailed => rollbackError != null;

  @override
  String toString() {
    final base = '$message（${_hint(cause)}）';
    if (rollbackError != null) {
      return '$base；回滚也失败（${_hint(rollbackError!)}），请到管理页检查并删除该配置';
    }
    return base;
  }

  static String _hint(Object e) {
    final s = e.toString();
    if (s.contains('InvalidKeyException') || s.contains('KeyStore')) {
      return '系统密钥库不可用';
    }
    if (s.contains('BAD_DECRYPT') || s.contains('decrypt')) {
      return '密钥库解密失败';
    }
    if (s.contains('MissingPluginException')) {
      return '安全存储插件未就绪';
    }
    return s;
  }
}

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
  AiModelRegistry._({AiKeyStore? keyStore}) : _keyStore = keyStore ?? _SecureKeyStore();
  static final AiModelRegistry instance = AiModelRegistry._();

  /// 测试用：构造一个使用内存 KeyStore 的独立实例
  @visibleForTesting
  factory AiModelRegistry.withKeyStore(AiKeyStore keyStore) =>
      AiModelRegistry._(keyStore: keyStore);

  static const String _prefsKey = 'ai_custom_models';
  static const String _keyPrefix = 'ai_custom_apikey_';

  /// 损坏配置的原文备份键。
  /// 解析失败时把原始字符串留在这里，界面按空表启动但**不销毁数据**，
  /// 用户或后续版本仍有机会恢复。
  static const String _corruptBackupKey = 'ai_custom_models_corrupt';

  final AiKeyStore _keyStore;

  Future<List<CustomAiModel>> list() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_prefsKey);
    if (raw == null || raw.isEmpty) return <CustomAiModel>[];
    try {
      final arr = jsonDecode(raw) as List;
      return arr
          .map((e) => CustomAiModel.fromJson(Map<String, dynamic>.from(e as Map)))
          .toList();
    } catch (_) {
      // 保留损坏原文（只备份一次，避免覆盖更早的真实备份）
      if (prefs.getString(_corruptBackupKey) == null) {
        await prefs.setString(_corruptBackupKey, raw);
      }
      return <CustomAiModel>[];
    }
  }

  /// 读取损坏配置的备份原文；无备份返回 null。
  Future<String?> corruptBackup() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_corruptBackupKey);
  }

  /// 清除损坏备份（用户确认丢弃后调用）。
  Future<void> clearCorruptBackup() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_corruptBackupKey);
  }

  Future<void> _saveAll(List<CustomAiModel> models) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _prefsKey,
      jsonEncode(models.map((m) => m.toJson()).toList()),
    );
  }

  Future<void> upsert(CustomAiModel model) async {
    // list() 可能来自 JSON 解析或空表，统一复制为可变列表，
    // 避免 Unsupported operation: Cannot add to an unmodifiable list
    final all = List<CustomAiModel>.of(await list());
    final idx = all.indexWhere((m) => m.id == model.id);
    if (idx >= 0) {
      all[idx] = model;
    } else {
      all.add(model);
    }
    await _saveAll(all);
  }

  /// 事务式保存：配置 + Key 两步都成功才算保存。
  ///
  /// 补偿策略（无事务数据库）：
  ///   1 先记录旧状态（新增时旧状态为 null）
  ///   2 写配置 → 写 Key
  ///   3 任一步失败：把配置恢复为旧状态，并删除本次写入的 Key
  ///   4 回滚本身失败：抛 [AiModelSaveException] 并带出两个错误，调用方必须显示
  Future<void> saveAtomically(CustomAiModel model, String apiKey) async {
    final before = await byId(model.id);
    final existed = before != null;
    final oldKey = existed ? await readKey(model.id) : null;

    try {
      await upsert(model);
    } catch (e) {
      throw AiModelSaveException(
        step: 'config',
        message: '配置保存失败',
        cause: e,
        rollbackError: null,
      );
    }

    try {
      await writeKey(model.id, apiKey);
    } catch (e) {
      // Key 写失败 → 配置回滚
      Object? rollbackError;
      try {
        if (existed) {
          await upsert(before);
        } else {
          await remove(model.id);
        }
        if (existed && oldKey != null) {
          await writeKey(model.id, oldKey);
        }
      } catch (re) {
        rollbackError = re;
      }
      throw AiModelSaveException(
        step: 'key',
        message: 'API Key 保存失败',
        cause: e,
        rollbackError: rollbackError,
      );
    }
  }

  /// 扫描「有配置无 Key」或「有 Key 无配置」的不完整状态。
  /// 用于进程在保存中途被杀后的重启自愈提示。
  Future<List<CustomAiModel>> findIncomplete() async {
    final all = await list();
    final bad = <CustomAiModel>[];
    for (final m in all) {
      final k = await readKey(m.id);
      if (k == null || k.isEmpty) bad.add(m);
    }
    return bad;
  }

  Future<void> remove(String id) async {
    final all = List<CustomAiModel>.of(await list());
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
      return await _keyStore.read('$_keyPrefix$modelId');
    } catch (_) {
      return null;
    }
  }

  Future<void> writeKey(String modelId, String key) async {
    await _keyStore.write('$_keyPrefix$modelId', key);
  }

  Future<void> deleteKey(String modelId) async {
    try {
      await _keyStore.delete('$_keyPrefix$modelId');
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

  /// 安全存储能力自检：写入 → 读回 → 删除，三步都通才算可用。
  ///
  /// 返回 null 表示可用；否则返回可读的失败原因。
  /// 用固定的探针键，不与真实 Key 混用，结束后立即删除。
  Future<String?> probeSecureStorage() async {
    const probeKey = '__qixue_secure_probe__';
    const probeValue = 'probe-ok';
    try {
      await _keyStore.write(probeKey, probeValue);
      final back = await _keyStore.read(probeKey);
      await _keyStore.delete(probeKey);
      if (back != probeValue) {
        return '读回不一致（期望 probe-ok，实际 ${back ?? 'null'}）';
      }
      return null;
    } catch (e) {
      return e.toString();
    }
  }
}

/// 第三方路径是否允许检索云端教材并把文本片段外发给服务商。
///
/// 默认开启：教材检索与引用是内置 AI 的既有能力，第三方替换必须对齐。
/// 外发范围限定为清洗后的**文本片段**（不含 PDF、页图、坐标明细）。
/// 用户可在设置页关闭，关闭后第三方回答只使用本地题库证据。
const String aiThirdPartyTextbookShareKey = 'ai_third_party_textbook_share';

/// OpenAI-compatible 客户端。
///
/// 只做协议转换 + 错误映射，不承担任何业务规则。
class OpenAiCompatibleClient implements AiSearchGateway {
  OpenAiCompatibleClient({
    required this.registry,
    this.retriever,
    http.Client Function()? clientFactory,
  }) : _clientFactory = clientFactory ?? http.Client.new;

  final AiModelRegistry registry;

  /// 证据检索器。为 null 时不注入任何证据，模型只凭自身知识回答。
  /// 可由路由网关在题库就绪后重绑。
  QixueEvidenceRetriever? retriever;
  final http.Client Function() _clientFactory;

  http.Client? _active;
  int _cancellation = 0;
  bool _disposed = false;

  /// 当前选中的自定义模型 id（由 AiRouterGateway 维护）
  String? selectedCustomId;

  /// 每轮提问前按当前设置刷新检索配置：
  /// 教材外发授权开关 + 内置证据预算（教材条目数 / 总条目数）。
  ///
  /// 复用同一个教材网关与题库回调，只换配置，不新建任何资源，
  /// 也不引入全局单例；设置一改，下一轮提问立即生效。
  Future<QixueEvidenceRetriever?> _turnRetriever() async {
    final base = retriever;
    if (base == null) return null;
    // 外部注入的检索器（测试 / 自定义装配）保留调用方显式给定的配置；
    // 只有生产装配的检索器才按用户设置刷新。
    if (!base.settingsManaged || base.options.syntheticOnly) return base;
    try {
      final prefs = await SharedPreferences.getInstance();
      final builtin = AiSearchOptions.fromPreferences(prefs);
      final share = prefs.getBool(aiThirdPartyTextbookShareKey) ?? true;
      return base.withOptions(QixueRetrievalOptions(
        maxSupplements: base.options.maxSupplements,
        maxEvidence: builtin.resultCount,
        maxTextbookEvidence: builtin.textbookCount,
        maxQuestionEvidence: builtin.questionCount,
        minRelevance: base.options.minRelevance,
        snippetChars: base.options.snippetChars,
        allowCloudTextbook: share,
        syntheticOnly: false,
        // 检索后证据处理优化：核心教材优先、跨学科按需补充、
        // 证据充分即停止（不强制填满预算）。检索本身不变。
        enableRerank: true,
      ));
    } catch (_) {
      // 读设置失败不影响本轮：退回检索器自身配置
      return base;
    }
  }

  @override
  Future<AiQuota> quota() async {
    // 第三方额度由服务商掌握，应用侧不编造数字
    return AiQuota(remaining: -1, limit: -1, day: '');
  }

  /// 计算消息列表的 UTF-8 字节数（与内置 60000 字节上限同口径）
  static int _utf8Bytes(List<Map<String, String>> messages) {
    var total = 0;
    for (final m in messages) {
      total += utf8.encode(m['content'] ?? '').length;
    }
    return total;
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
    // 前置失败也必须先声明「这不是内置模型」：
    // 否则回答头部会回落成内置品牌「医不帮 AI」，与第三方报错文案自相矛盾。
    // 能拿到配置就带真实 config_id / 配置名；拿不到用通用标识。
    if (id == null) {
      yield const AiStreamEvent('model', {
        'id': '',
        'config_id': 'unknown',
        'label': '第三方模型',
      });
      yield const AiStreamEvent('error', {'message': '未选择第三方模型'});
      return;
    }
    final model = await registry.byId(id);
    if (model == null) {
      yield AiStreamEvent('model', {
        'id': '',
        'config_id': id,
        'label': '第三方模型',
      });
      yield const AiStreamEvent('error', {'message': '模型配置已删除，请重新选择'});
      return;
    }
    final key = await registry.readKey(id);
    if (key == null || key.isEmpty) {
      yield AiStreamEvent('model', {
        'id': model.modelId,
        'config_id': model.id,
        'label': model.displayName.isEmpty ? model.modelId : model.displayName,
      });
      yield const AiStreamEvent('error', {'message': '该模型未配置 API Key'});
      return;
    }
    if (_disposed || cancellation != _cancellation) return;

    // 与内置路径读同一套设置，保证两条路径行为一致
    final prefs = await SharedPreferences.getInstance();
    final opts = AiSearchOptions.fromPreferences(prefs);

    final messages = <Map<String, String>>[];
    // 上下文窗口：按轮数取最近 N 轮（与内置 contextWindowTurns 同口径）
    final complete = history.where((t) => t.status == 'complete').toList();
    final windowed = complete.length > opts.contextWindowTurns
        ? complete.sublist(complete.length - opts.contextWindowTurns)
        : complete;
    for (final t in windowed) {
      if (t.question.trim().isEmpty || t.answer.trim().isEmpty) continue;
      messages.add({'role': 'user', 'content': t.question});
      messages.add({'role': 'assistant', 'content': t.answer});
    }
    // 再按 UTF-8 字节预算裁剪最早轮次（内置按 60000 字节整包上限，
    // 第三方证据 prompt 更长，这里给历史留 48000 字节）
    while (messages.length > 2 && _utf8Bytes(messages) > 48000) {
      messages.removeRange(0, 2);
    }

    // ---- 证据检索与注入 ----
    // 检索与生成彻底分离：这里只做检索和组装，不调用任何生成模型。
    List<QixueEvidence> evidence = const [];
    QixueRetrievalStats? retrievalStats;
    final r = await _turnRetriever();
    if (r != null) {
      try {
        // 问题改写开启时用子句做补充检索（最多 maxSupplements 次）
        final supplements = opts.rephrase
            ? QixueEvidenceRetriever.supplementKeywordsFor(question)
            : const <String>[];
        final (ev, st) =
            await r.retrieve(question, supplementKeywords: supplements);
        evidence = ev;
        retrievalStats = st;
      } catch (_) {
        // 检索层异常不阻断生成，但必须让模型知道没有依据
        evidence = const [];
      }
    }

    // 无证据（含检索异常）时也走 buildEvidencePrompt 的空证据分支：
    // 明确要求模型声明没有教材/题库依据、禁止编造引用与页码，
    // 不再把裸问题直接丢给模型（旧行为会让模型裸答且 UI 无任何无依据标记）。
    final userContent =
        QixueEvidenceRetriever.buildEvidencePrompt(question, evidence);
    messages.add({'role': 'user', 'content': userContent});

    final body = <String, dynamic>{
      'model': model.modelId,
      'messages': messages,
      'stream': opts.streaming,
      if (opts.streaming) 'stream_options': {'include_usage': true},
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

      // id = 实际生成模型（服务商侧 modelId），config_id = 本地路由 id。
      // 上层既要显示真实模型名，也要知道这是第三方配置。
      //
      // 必须在发请求之前声明：HTTP 非 200、超时、连接异常这些失败分支
      // 原本收不到 model 事件，回答头部会回落成内置品牌「医不帮 AI」，
      // 与「服务商服务异常」的报错文案自相矛盾（真机 r11 B5 验收发现）。
      yield AiStreamEvent('model', {
        'id': model.modelId,
        'config_id': model.id,
        'label': model.displayName.isEmpty ? model.modelId : model.displayName,
      });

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

      yield AiStreamEvent('phase', {'message': '正在生成回答'});

      // 引用事件必须先于正文，供上层提前渲染引用组件
      if (evidence.isNotEmpty) {
        yield AiStreamEvent('citations', {
          'items': [
            for (final c in QixueEvidenceRetriever.toCitations(evidence))
              c.toJson(),
          ],
        });
      }
      if (retrievalStats != null) {
        yield AiStreamEvent('retrieval', retrievalStats.toJson());
      }

      // ---- 非流式：一次性返回完整回答 ----
      if (!opts.streaming) {
        final raw = await response.stream.bytesToString();
        Map<String, dynamic> json;
        try {
          json = Map<String, dynamic>.from(jsonDecode(raw) as Map);
        } catch (_) {
          yield const AiStreamEvent('error', {'message': '服务商返回格式无法解析'});
          return;
        }
        if (json['error'] is Map) {
          final msg =
              (json['error'] as Map)['message'] as String? ?? '服务商返回错误';
          yield AiStreamEvent('error', {'message': msg});
          return;
        }
        final choices = json['choices'];
        var content = '';
        if (choices is List && choices.isNotEmpty) {
          final message = (choices.first as Map)['message'];
          if (message is Map) {
            final text = message['content'];
            if (text is String) content = text;
            final reasoning = message['reasoning_content'];
            if (reasoning is String && reasoning.isNotEmpty) {
              yield AiStreamEvent('delta', {
                'text': reasoning,
                'kind': 'reasoning',
              });
            }
          }
        }
        if (content.isEmpty) {
          yield const AiStreamEvent('error', {'message': '服务商未返回任何内容'});
          return;
        }
        yield AiStreamEvent('delta', {'text': content});
        final usage = json['usage'];
        if (usage is Map) {
          yield AiStreamEvent('usage', {
            'prompt_tokens': usage['prompt_tokens'],
            'completion_tokens': usage['completion_tokens'],
            'total_tokens': usage['total_tokens'],
            'source': 'provider',
          });
        }
        // 最终回答协议：发权威全文，与内置 answer 帧对齐
        yield AiStreamEvent('answer', {'text': content});
        yield const AiStreamEvent('done', {});
        return;
      }

      final buffer = StringBuffer();
      var sawDone = false;
      var sawContent = false;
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
              sawContent = true;
              yield AiStreamEvent('delta', {'text': text});
            } else {
              // 推理模型（如 hy4flash-free）：content 恒空，正文在 reasoning_content。
              // 不兼容会让整段回答空白，因此把思考内容作为可见输出，
              // 并带上 kind 标记供上层区分。
              final reasoning = delta['reasoning_content'];
              if (reasoning is String && reasoning.isNotEmpty) {
                sawContent = true;
                yield AiStreamEvent('delta', {
                  'text': reasoning,
                  'kind': 'reasoning',
                });
              }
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

      if (!sawDone && !sawContent) {
        yield const AiStreamEvent('error', {'message': '连接中断，未收到任何内容'});
        return;
      }
      // 最终回答协议：发权威全文，与内置 answer 帧对齐。
      // 只有正式答案进 answer；推理内容不进，避免把思考过程当结论落库。
      if (buffer.isNotEmpty) {
        yield AiStreamEvent('answer', {'text': buffer.toString()});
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
  /// 参数用接口类型而非具体类，便于注入替身做路由语义测试。
  AiRouterGateway({
    AiSearchGateway? builtin,
    AiSearchGateway? thirdParty,
    AiModelRegistry? registry,
    QixueEvidenceRetriever? evidenceRetriever,
  })  : _registry = registry ?? AiModelRegistry.instance,
        builtin = builtin ?? AiSearchClient(),
        _tp = thirdParty ??
            OpenAiCompatibleClient(
              registry: registry ?? AiModelRegistry.instance,
            ) {
    // 题库检索复用 QuestionSearchRepository，不自行实现 SQL。
    // 两条路径都要接上：
    //   a) 未传 retriever → 建默认检索器
    //   b) 传了 retriever 但没带 questionSearch → 补上（r9 真机缺陷）
    // 装配统一收口在 router：
    //   - 未传 evidenceRetriever → 建完整默认检索器
    //   - 传了但缺题库回调 → 保留 textbook/options，补上回调
    final tp = _tpClient;
    if (tp != null) {
      Future<List<Map<String, String>>> searchQuestions(String kw) =>
          QixueEvidenceRetriever.searchQuestionBank(_questionRepo, kw);
      final incoming = evidenceRetriever ?? tp.retriever;
      if (incoming == null) {
        tp.retriever = QixueEvidenceRetriever(
          textbook: TextbookClient(),
          questionSearch: searchQuestions,
          // 教材外发授权与证据预算在每轮 search 时按设置刷新，
          // 这里只给安全默认，不硬编码关闭教材。
          options: const QixueRetrievalOptions(),
          settingsManaged: true,
        );
      } else if (incoming.questionSearch == null) {
        tp.retriever = QixueEvidenceRetriever(
          textbook: incoming.textbook,
          questionSearch: searchQuestions,
          options: incoming.options,
          settingsManaged: incoming.settingsManaged,
        );
      } else {
        tp.retriever = incoming;
      }
    }
  }

  /// 复用现有题库检索 Repository，不重复实现 SQL
  final QuestionSearchRepository _questionRepo = QuestionSearchRepository();

  final AiModelRegistry _registry;

  /// 内置后端（医不帮自有回答服务）
  final AiSearchGateway builtin;

  /// 第三方生成路径（OpenAI 兼容）。
  /// 声明为接口以便测试注入替身；构造期补全用 _tpClient 强类型访问。
  final AiSearchGateway _tp;
  AiSearchGateway get thirdParty => _tp;
  OpenAiCompatibleClient? get _tpClient =>
      _tp is OpenAiCompatibleClient ? _tp : null;

  String _selected = 'stable';

  bool get _isThirdParty => _selected.startsWith('custom-');

  /// 启动时从 prefs 恢复上次选中的模型（含第三方）
  Future<void> restoreSelection() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString('ai_answer_model');
    if (saved == null || saved.isEmpty) return;
    _selected = saved;
    if (thirdParty is OpenAiCompatibleClient) {
      (thirdParty as OpenAiCompatibleClient).selectedCustomId =
          saved.startsWith('custom-') ? saved : null;
    }
    if (!_isThirdParty) await _syncBuiltinSelection(saved);
  }

  /// 内置选中态同步：内置网关若实现 AiModelGateway 则写入，否则忽略
  Future<void> _syncBuiltinSelection(String model) async {
    final b = builtin;
    if (b is AiModelGateway) {
      await (b as AiModelGateway).selectModel(model);
    }
  }

  @override
  String get selectedModel => _selected;

  @override
  Future<AiModelCatalog> models({bool refresh = false}) async {
    final b = builtin;
    if (b is! AiModelGateway) {
      // 内置网关未实现模型目录时，只返回自定义模型
      final only = (await _registry.list())
          .where((m) => m.enabled)
          .map((m) => m.toCatalogModel())
          .toList();
      return AiModelCatalog(
        models: only,
        sourceUrl: '',
        fetchedAt: DateTime.now(),
      );
    }
    final base = await (b as AiModelGateway).models(refresh: refresh);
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
    if (thirdParty is OpenAiCompatibleClient) {
      (thirdParty as OpenAiCompatibleClient).selectedCustomId =
          model.startsWith('custom-') ? model : null;
    }
    // 内置选中态同步给原客户端，避免两条路径各存一份
    if (!_isThirdParty) await _syncBuiltinSelection(model);
  }

  @override
  Future<AiQuota> quota() =>
      _isThirdParty ? thirdParty.quota() : builtin.quota();

  @override
  Stream<AiStreamEvent> search(
    String question,
    List<AiTurn> history,
    String requestId,
  ) async* {
    // 每轮按 prefs 重新对齐选中模型：设置页改完立即生效，
    // 不需要全局单例，也不需要页面间手动通知（设置页与聊天页各持一个
    // router 实例时，选中态仍保持一致）。
    await _syncSelectionFromPrefs();
    if (_isThirdParty) {
      if (thirdParty is OpenAiCompatibleClient) {
        (thirdParty as OpenAiCompatibleClient).selectedCustomId = _selected;
      }
      // 选中第三方即完全替换生成路径：不再调用内置，不回退
      yield* thirdParty.search(question, history, requestId);
      return;
    }
    yield* builtin.search(question, history, requestId);
  }

  /// 把 prefs 里的选中模型同步到本实例（幂等，无变化时不做任何事）。
  Future<void> _syncSelectionFromPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString('ai_answer_model');
      if (saved == null || saved.isEmpty || saved == _selected) return;
      _selected = saved;
      if (thirdParty is OpenAiCompatibleClient) {
        (thirdParty as OpenAiCompatibleClient).selectedCustomId =
            saved.startsWith('custom-') ? saved : null;
      }
      if (!_isThirdParty) await _syncBuiltinSelection(saved);
    } catch (_) {
      // 读 prefs 失败不影响本轮：沿用当前选中态
    }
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

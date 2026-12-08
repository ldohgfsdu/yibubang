// 第三方模型管理（G0.5-A）
//
// 自包含对话框：列表 / 新建 / 编辑 / 删除 / 连接测试。
// 只操作 AiModelRegistry，不碰 AiSearchController 之外的任何状态。
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import '../services/openai_compatible_client.dart';

class AiCustomModelDialog extends StatefulWidget {
  const AiCustomModelDialog({super.key, this.registry});

  /// 测试可注入独立 Registry；生产为 null，走单例
  final AiModelRegistry? registry;

  static Future<void> show(BuildContext context) => showDialog(
        context: context,
        builder: (_) => const AiCustomModelDialog(),
      );

  @override
  State<AiCustomModelDialog> createState() => _AiCustomModelDialogState();
}

class _AiCustomModelDialogState extends State<AiCustomModelDialog> {
  late final AiModelRegistry _registry = widget.registry ?? AiModelRegistry.instance;
  List<CustomAiModel> _models = const [];
  bool _loading = true;
  String? _error;
  String? _secureStatus;

  static bool? _secureOkCache; // null=未检测

  @override
  void initState() {
    super.initState();
    _reload();
    // 首次使用才做写读删探针；结果缓存，异常时提供「重新检测」
    if (_secureOkCache == null) _probeSecure();
  }

  Future<void> _probeSecure() async {
    final err = await _registry.probeSecureStorage();
    if (!mounted) return;
    setState(() {
      _secureStatus = err;
      _secureOkCache = err == null;
    });
  }

  Future<void> _reload() async {
    final list = await _registry.list();
    if (!mounted) return;
    setState(() {
      _models = list;
      _loading = false;
    });
  }

  Future<void> _edit([CustomAiModel? existing]) async {
    final result = await showDialog<CustomAiModel>(
      context: context,
      builder: (_) => _CustomModelEditor(registry: _registry, existing: existing),
    );
    if (result == null) return;
    try {
      await _registry.upsert(result);
    } catch (e) {
      if (mounted) {
        setState(() => _error = '保存配置失败：$e');
      }
      return;
    }
    await _reload();
  }

  Future<void> _delete(CustomAiModel m) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('删除模型'),
        content: Text('删除「${m.displayName.isEmpty ? m.modelId : m.displayName}」及其 API Key？'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('删除')),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await _registry.remove(m.id);
    } catch (e) {
      if (mounted) setState(() => _error = '删除失败：$e');
      return;
    }
    await _reload();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return AlertDialog(
      title: const Text('自定义模型（OpenAI 兼容）'),
      content: SizedBox(
        width: 520,
        child: _loading
            ? const Padding(
                padding: EdgeInsets.all(24),
                child: Center(child: CircularProgressIndicator()),
              )
            : Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (_error != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: Text(_error!, style: TextStyle(color: scheme.error)),
                    ),
                  if (_secureStatus != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              '安全存储不可用：$_secureStatus',
                              style: TextStyle(fontSize: 12, color: scheme.error),
                            ),
                          ),
                          TextButton(
                            onPressed: _probeSecure,
                            child: const Text('重新检测'),
                          ),
                        ],
                      ),
                    ),
                  if (_models.isEmpty)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 16),
                      child: Text('还没有配置。API Key 只保存在本机安全存储，不写入日志与备份。'),
                    )
                  else
                    ..._models.map(
                      (m) => ListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text(m.displayName.isEmpty ? m.modelId : m.displayName),
                        subtitle: Text(
                          '${m.modelId}\n${m.normalizedBaseUrl}',
                          style: const TextStyle(fontSize: 12),
                        ),
                        isThreeLine: true,
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              tooltip: '编辑',
                              icon: const Icon(Icons.edit_outlined),
                              onPressed: () => _edit(m),
                            ),
                            IconButton(
                              tooltip: '删除',
                              icon: const Icon(Icons.delete_outline),
                              onPressed: () => _delete(m),
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
        FilledButton.icon(
          onPressed: () => _edit(),
          icon: const Icon(Icons.add),
          label: const Text('新增模型'),
        ),
      ],
    );
  }
}

class _CustomModelEditor extends StatefulWidget {
  const _CustomModelEditor({required this.registry, this.existing});

  final AiModelRegistry registry;
  final CustomAiModel? existing;

  @override
  State<_CustomModelEditor> createState() => _CustomModelEditorState();
}

class _CustomModelEditorState extends State<_CustomModelEditor> {
  late final TextEditingController _name;
  late final TextEditingController _baseUrl;
  late final TextEditingController _modelId;
  late final TextEditingController _key;
  late final TextEditingController _temperature;

  bool _saving = false;
  bool _testing = false;
  bool _keyLoaded = false;
  String? _testResult;
  bool _testOk = false;
  String? _saveError;

  /// 从上游 /v1/models 拉到的可选模型列表；空表示未拉取或拉取失败
  List<String> _remoteModels = const [];
  bool _loadingModels = false;
  String? _modelFetchError;

  @override
  void initState() {
    super.initState();
    final m = widget.existing;
    _name = TextEditingController(text: m?.displayName ?? '');
    _baseUrl = TextEditingController(text: m?.baseUrl ?? 'https://api.openai.com/v1');
    _modelId = TextEditingController(text: m?.modelId ?? '');
    _key = TextEditingController();
    _temperature = TextEditingController(
      text: m?.temperature?.toString() ?? '',
    );
    // 监听 controller 而非只依赖 onChanged：
    // 手动输入、程序化 setText（模型列表点选、从安全存储回填）都能触发重算。
    for (final c in [_name, _baseUrl, _modelId, _key, _temperature]) {
      c.addListener(_onFieldChanged);
    }
    if (m != null) _loadKey(m.id);
  }

  void _onFieldChanged() {
    if (!mounted) return;
    // 只刷新保存按钮可用性，不重建整个输入框文本
    setState(() {});
  }

  Future<void> _loadKey(String id) async {
    final k = await widget.registry.readKey(id);
    if (!mounted) return;
    setState(() {
      if (k != null) _key.text = k;
      _keyLoaded = true;
    });
  }

  @override
  void dispose() {
    for (final c in [_name, _baseUrl, _modelId, _key, _temperature]) {
      c.removeListener(_onFieldChanged);
    }
    _name.dispose();
    _baseUrl.dispose();
    _modelId.dispose();
    _key.dispose();
    _temperature.dispose();
    super.dispose();
  }

  String get _baseUrlValue {
    final v = _baseUrl.text.trim();
    if (v.isEmpty) return '';
    return v.endsWith('/') ? v.substring(0, v.length - 1) : v;
  }

  bool get _canSave =>
      _baseUrlValue.isNotEmpty &&
      _modelId.text.trim().isNotEmpty &&
      _key.text.trim().isNotEmpty;

  /// 从服务商 /v1/models 拉取可选模型，让用户点选而不是手填 ID。
  /// 拉不到时仍允许手填，不阻断保存。
  Future<void> _fetchModels() async {
    if (_baseUrlValue.isEmpty) {
      setState(() => _modelFetchError = '请先填写 Base URL');
      return;
    }
    if (_key.text.trim().isEmpty) {
      setState(() => _modelFetchError = '请先填写 API Key');
      return;
    }
    setState(() {
      _loadingModels = true;
      _modelFetchError = null;
    });
    final client = http.Client();
    try {
      final resp = await client.get(
        Uri.parse('$_baseUrlValue/models'),
        headers: {'Authorization': 'Bearer ${_key.text.trim()}'},
      ).timeout(const Duration(seconds: 15));
      if (resp.statusCode != 200) {
        setState(() => _modelFetchError = _describe(resp.statusCode, ''));
        return;
      }
      final j = jsonDecode(utf8.decode(resp.bodyBytes));
      final ids = <String>[];
      if (j is Map && j['data'] is List) {
        for (final m in j['data'] as List) {
          if (m is Map && m['id'] is String) ids.add(m['id'] as String);
        }
      }
      ids.sort();
      if (!mounted) return;
      setState(() {
        _remoteModels = ids;
        if (ids.isEmpty) _modelFetchError = '服务商未返回任何模型';
      });
    } catch (e) {
      if (mounted) setState(() => _modelFetchError = '拉取模型失败：$e');
    } finally {
      client.close();
      if (mounted) setState(() => _loadingModels = false);
    }
  }

  /// 发一条最小非流式请求验证连通性与鉴权；不写入任何缓存
  Future<void> _test() async {
    if (_baseUrlValue.isEmpty || _modelId.text.trim().isEmpty) {
      setState(() {
        _testOk = false;
        _testResult = '请先填写 Base URL 与模型 ID';
      });
      return;
    }
    setState(() {
      _testing = true;
      _testResult = null;
    });
    final client = http.Client();
    final stopwatch = Stopwatch()..start();
    try {
      final resp = await client
          .post(
            Uri.parse('$_baseUrlValue/chat/completions'),
            headers: {
              'Content-Type': 'application/json',
              'Authorization': 'Bearer ${_key.text.trim()}',
            },
            body: jsonEncode({
              'model': _modelId.text.trim(),
              'messages': [
                {'role': 'user', 'content': 'ping'}
              ],
              'max_tokens': 1,
              'stream': false,
            }),
          )
          .timeout(const Duration(seconds: 20));
      stopwatch.stop();
      if (resp.statusCode == 200) {
        String model = _modelId.text.trim();
        try {
          final j = jsonDecode(utf8.decode(resp.bodyBytes));
          if (j is Map && j['model'] is String) model = j['model'] as String;
        } catch (_) {}
        setState(() {
          _testOk = true;
          _testResult = '连接成功（${stopwatch.elapsedMilliseconds} ms，模型 $model）';
        });
      } else {
        String detail = '';
        try {
          final j = jsonDecode(utf8.decode(resp.bodyBytes));
          if (j is Map && j['error'] is Map) {
            detail = (j['error'] as Map)['message']?.toString() ?? '';
          }
        } catch (_) {}
        setState(() {
          _testOk = false;
          _testResult = _describe(resp.statusCode, detail);
        });
      }
    } catch (e) {
      setState(() {
        _testOk = false;
        _testResult = '连接失败：$e';
      });
    } finally {
      client.close();
      if (mounted) setState(() => _testing = false);
    }
  }

  String _describe(int code, String detail) {
    final d = detail.isEmpty ? '' : '：$detail';
    switch (code) {
      case 401:
      case 403:
        return 'API Key 无效或没有权限（$code）$d';
      case 404:
        return '端点或模型不存在（404）$d';
      case 429:
        return '频率限制或额度不足（429）$d';
      default:
        return '请求失败（$code）$d';
    }
  }

  Future<void> _save() async {
    if (!_canSave) return;
    setState(() {
      _saving = true;
      _saveError = null;
    });
    final id = widget.existing?.id ?? await widget.registry.newId();
    final temp = double.tryParse(_temperature.text.trim());
    final model = CustomAiModel(
      id: id,
      displayName: _name.text.trim(),
      baseUrl: _baseUrlValue,
      modelId: _modelId.text.trim(),
      temperature: temp,
    );
    try {
      // 配置 + Key 原子保存：任一步失败由 Registry 补偿回滚，
      // 回滚本身失败也会带出，绝不显示保存成功。
      await widget.registry.saveAtomically(model, _key.text.trim());
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _saveError = '保存失败：$e';
      });
      return;
    }
    if (!mounted) return;
    Navigator.pop(context, model);
  }

  /// 把平台异常翻译成可读原因，避免只显示 "PlatformException(...)"
  String _explain(Object e) {
    final s = e.toString();
    if (s.contains('InvalidKeyException') || s.contains('KeyStore')) {
      return '系统密钥库不可用，无法安全保存 API Key';
    }
    if (s.contains('BAD_DECRYPT') || s.contains('decrypt')) {
      return '密钥库解密失败，可能需要重新配置';
    }
    if (s.contains('MissingPluginException')) {
      return '安全存储插件未就绪，请重启应用后重试';
    }
    return s;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return AlertDialog(
      title: Text(widget.existing == null ? '新增模型' : '编辑模型'),
      content: SizedBox(
        width: 480,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: _name,
                decoration: const InputDecoration(
                  labelText: '显示名称',
                  hintText: '例如：我的 DeepSeek',
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _baseUrl,
                keyboardType: TextInputType.url,
                decoration: const InputDecoration(
                  labelText: 'Base URL',
                  hintText: 'https://api.example.com/v1',
                  helperText: '只填到 /v1，应用会自行拼接 /chat/completions',
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _modelId,
                decoration: InputDecoration(
                  labelText: '模型 ID',
                  hintText: '点右侧「获取」从服务商列表选择，或手动填写',
                  suffixIcon: IconButton(
                    tooltip: '从服务商获取模型列表',
                    onPressed: _loadingModels ? null : _fetchModels,
                    icon: _loadingModels
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.cloud_download_outlined, size: 20),
                  ),
                ),
              ),
              if (_modelFetchError != null)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    _modelFetchError!,
                    style: TextStyle(fontSize: 12, color: scheme.error),
                  ),
                ),
              if (_remoteModels.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Container(
                    constraints: const BoxConstraints(maxHeight: 180),
                    decoration: BoxDecoration(
                      border: Border.all(color: scheme.outlineVariant),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Scrollbar(
                      child: ListView.builder(
                        shrinkWrap: true,
                        itemCount: _remoteModels.length,
                        itemBuilder: (_, i) {
                          final id = _remoteModels[i];
                          final picked = _modelId.text.trim() == id;
                          return ListTile(
                            dense: true,
                            selected: picked,
                            title: Text(id, style: const TextStyle(fontSize: 13)),
                            trailing: picked
                                ? Icon(Icons.check, size: 18, color: scheme.primary)
                                : null,
                            onTap: () => setState(() {
                              _modelId.text = id;
                            }),
                          );
                        },
                      ),
                    ),
                  ),
                ),
              const SizedBox(height: 12),
              TextField(
                controller: _key,
                obscureText: true,
                decoration: InputDecoration(
                  labelText: 'API Key',
                  helperText: _keyLoaded
                      ? '已从安全存储读取，修改会覆盖'
                      : '只保存到本机安全存储，不写日志与备份',
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _temperature,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: const InputDecoration(
                  labelText: '温度（可选）',
                  hintText: '0 ~ 2，留空用服务商默认',
                ),
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  OutlinedButton.icon(
                    onPressed: _testing ? null : _test,
                    icon: _testing
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.wifi_tethering, size: 18),
                    label: const Text('测试连接'),
                  ),
                  const SizedBox(width: 12),
                  if (_testResult != null)
                    Expanded(
                      child: Text(
                        _testResult!,
                        style: TextStyle(
                          fontSize: 12,
                          color: _testOk ? Colors.green.shade700 : scheme.error,
                        ),
                      ),
                    ),
                ],
              ),
              if (_saveError != null)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: scheme.errorContainer,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(Icons.error_outline, size: 18, color: scheme.onErrorContainer),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            _saveError!,
                            style: TextStyle(fontSize: 12, color: scheme.onErrorContainer),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: (_canSave && !_saving) ? _save : null,
          child: Text(_saving ? '保存中…' : '保存'),
        ),
      ],
    );
  }
}

import 'dart:async';
import 'package:flutter/foundation.dart';
import '../db/ai_search_store.dart';
import '../db/database_helper.dart';
import '../models/ai_search.dart';
import 'ai_search_client.dart';
import 'openai_compatible_client.dart';
import 'qixue_evidence_retriever.dart';
import '../repositories/question_search_repository.dart';
import 'textbook_client.dart';

class AiSearchController extends ChangeNotifier {
  final AiSearchStore store;
  final AiSearchGateway gateway;
  List<AiSession> sessions = [];
  List<AiTurn> turns = [];
  AiSession? session;
  AiQuota? quota;
  bool loading = true;
  bool busy = false;
  String phase = '';
  String? error;
  AiModelCatalog? modelCatalog;
  bool modelsLoading = false;
  String? modelError;

  /// 最近一次生成的 token 用量（第三方服务商返回时才填，未返回保持 null，
  /// 不以估算值代替）
  Map<String, dynamic>? lastUsage;

  /// 最近一次证据检索的统计：请求次数、命中、上下文大小、耗时
  Map<String, dynamic>? lastRetrieval;
  String get selectedModel => gateway is AiModelGateway
      ? (gateway as AiModelGateway).selectedModel
      : 'stable';
  String get modelLabel =>
      modelCatalog?.models
          .where((m) => m.id == selectedModel)
          .firstOrNull
          ?.label ??
      '自动（稳定版）';
  int _generation = 0;
  bool _disposed = false;
  Future<void> _saves = Future.value();
  Timer? _checkpoint;
  Timer? _reveal;
  String _pendingText = '';
  bool _revealLines = false;
  Completer<void>? _drained;
  AiTurn? _revealingTurn;

  /// 当前打字机目标字段：'answer' 或 'reasoning'
  String _revealTarget = 'answer';

  void _enqueueText(
    AiTurn turn,
    String text, {
    bool lines = false,
    String target = 'answer',
  }) {
    // 目标字段切换时先把上一段吐完，避免正文与思考内容混在一行
    if (_revealTarget != target && _pendingText.isNotEmpty) {
      _flushText();
    }
    _revealTarget = target;
    _pendingText += text;
    _revealLines = lines;
    _revealingTurn = turn;
    _drained ??= Completer<void>();
    _reveal ??= Timer.periodic(Duration(milliseconds: lines ? 140 : 24), (_) {
      final runes = _pendingText.runes.toList();
      final newline = runes.indexOf(10);
      final count = _revealLines
          ? (newline < 0 ? runes.length : newline + 1)
          : (runes.length ~/ 6).clamp(2, 160).clamp(0, runes.length);
      final chunk = String.fromCharCodes(runes.take(count));
      if (_revealTarget == 'reasoning') {
        turn.reasoning += chunk;
      } else {
        turn.answer += chunk;
        turn.hasAnswer = true;
      }
      _pendingText = String.fromCharCodes(runes.skip(count));
      _notify();
      if (_pendingText.isEmpty) _flushText();
    });
  }

  void _flushText() {
    _reveal?.cancel();
    _reveal = null;
    final rest = _pendingText;
    if (rest.isNotEmpty) {
      if (_revealTarget == 'reasoning') {
        _revealingTurn?.reasoning += rest;
      } else {
        _revealingTurn?.answer += rest;
        _revealingTurn?.hasAnswer = true;
      }
    }
    _pendingText = '';
    _revealingTurn = null;
    _drained?.complete();
    _drained = null;
  }

  AiSearchController({AiSearchStore? store, AiSearchGateway? gateway})
    : store = store ?? AiSearchStore(),
      // 默认装配证据检索器。allowCloudTextbook 保持 false：
      // 云端教材外发授权未确认前，真实教材片段不进入第三方 prompt，
      // 只用本地题库证据与合成片段。
      gateway = gateway ??
          AiRouterGateway(
            // 题库回调必须在此显式传入：router 只在 retriever 为 null 时
            // 才补默认回调，传入非 null 的 retriever 会导致题库检索永远为空。
            retriever: QixueEvidenceRetriever(
              textbook: TextbookClient(),
              questionSearch: (kw) async =>
                  QixueEvidenceRetriever.searchQuestionBank(
                QuestionSearchRepository(),
                kw,
              ),
              options: const QixueRetrievalOptions(
                allowCloudTextbook: false,
              ),
            ),
          );
  void _notify() {
    if (!_disposed) notifyListeners();
  }

  Future<void>? _initialization;
  Future<void> initialize() => _initialization ??= _initialize();

  Future<void> _initialize() async {
    // 先恢复上次选中的模型（内置或第三方），避免首轮请求打到默认模型
    if (gateway is AiRouterGateway) {
      try {
        await (gateway as AiRouterGateway).restoreSelection();
      } catch (_) {
        // 恢复失败不影响页面可用性，下次选择会重新写入
      }
    }
    try {
      sessions = await store.sessions();
      if (!_disposed && sessions.isNotEmpty) {
        session = sessions.first;
        turns = await store.turns(session!.id);
      }
    } catch (_) {
      error = '读取会话失败，请重新打开页面';
    }
    loading = false;
    _notify();
    if (!_disposed) unawaited(refreshQuota());
  }

  Future<void> refreshModels({bool refresh = false}) async {
    if (_disposed || modelsLoading || gateway is! AiModelGateway) return;
    modelsLoading = true;
    modelError = null;
    _notify();
    try {
      final result = await (gateway as AiModelGateway).models(refresh: refresh);
      if (!_disposed) modelCatalog = result;
    } catch (e) {
      if (!_disposed) {
        modelError = e is AiSearchException ? e.message : '模型查询失败，请重试';
      }
    } finally {
      modelsLoading = false;
      _notify();
    }
  }

  Future<void> selectModel(AiAnswerModel model) async {
    if (_disposed ||
        busy ||
        gateway is! AiModelGateway ||
        model.availability == 'unavailable') {
      return;
    }
    try {
      await (gateway as AiModelGateway).selectModel(model.id);
      modelError = null;
    } catch (_) {
      modelError = '模型选择保存失败，请重试';
    }
    _notify();
  }

  Future<void> refreshQuota() async {
    try {
      final value = await gateway.quota();
      if (!_disposed &&
          (quota == null ||
              value.day.compareTo(quota!.day) > 0 ||
              (value.day == quota!.day &&
                  value.remaining <= quota!.remaining))) {
        quota = value;
      }
    } catch (_) {
      /* Retry when sending. */
    }
    _notify();
  }

  Future<void> select(AiSession value) async {
    if (busy || loading || _disposed) return;
    loading = true;
    _notify();
    try {
      final loaded = await store.turns(value.id);
      if (!_disposed) {
        session = value;
        turns = loaded;
        error = null;
      }
    } catch (_) {
      error = '读取会话失败，请重试';
    } finally {
      loading = false;
      _notify();
    }
  }

  Future<void> newSession() async {
    if (busy || loading || _disposed) return;
    session = null;
    turns = [];
    error = null;
    _notify();
  }

  Future<void> delete(AiSession value) async {
    if (busy || loading || _disposed) return;
    loading = true;
    _notify();
    try {
      await store.delete(value.id);
      sessions.removeWhere((s) => s.id == value.id);
      if (session?.id == value.id) {
        session = null;
        turns = [];
      }
    } catch (_) {
      error = '删除会话失败，请重试';
    } finally {
      loading = false;
      _notify();
    }
  }

  Future<void> _save(AiTurn turn, int position) {
    final sid = session!.id;
    final title = turns.first.question.length > 36
        ? '${turns.first.question.substring(0, 36)}…'
        : turns.first.question;
    final snapshot = AiTurn.fromJson(turn.toJson());
    _saves = _saves
        .catchError((_) {})
        .then((_) => store.save(sid, snapshot, position, title));
    return _saves;
  }

  Future<void> send(String raw, {int? replaceFrom}) async {
    final question = raw.trim();
    if (busy || loading || _disposed || question.isEmpty) return;
    if (question.length > 2000) {
      error = '问题最多 2000 字';
      _notify();
      return;
    }
    if (replaceFrom != null &&
        (replaceFrom < 0 || replaceFrom >= turns.length)) {
      return;
    }
    busy = true;
    error = null;
    phase = '正在检索医学题库';
    final generation = ++_generation;
    _notify();
    AiTurn? turn;
    var position = 0;
    try {
      if (session == null) {
        final now = DateTime.now();
        session = AiSession(
          id: generateSimpleId(),
          title: question,
          createdAt: now,
          updatedAt: now,
        );
        await store.create(session!);
        sessions.insert(0, session!);
        if (_disposed || generation != _generation) return;
      }
      if (replaceFrom != null) {
        await store.truncate(session!.id, replaceFrom);
        turns = turns.take(replaceFrom).toList();
        if (_disposed || generation != _generation) return;
      }
      final history = List<AiTurn>.from(turns);
      turn = AiTurn(
        id: generateSimpleId(),
        question: question,
        createdAt: DateTime.now(),
        model: selectedModel,
      );
      position = turns.length;
      turns.add(turn);
      await _save(turn, position);
      _notify();
      if (_disposed || generation != _generation) {
        turn.status = 'stopped';
        return;
      }
      _checkpoint = Timer.periodic(const Duration(milliseconds: 700), (_) {
        if (busy) {
          unawaited(
            _save(turn!, position).catchError((_) {
              error = '本地保存失败，请检查存储空间';
              _notify();
            }),
          );
        }
      });
      await for (final event in gateway.search(question, history, turn.id)) {
        if (_disposed || generation != _generation) break;
        switch (event.type) {
          case 'phase':
            phase = event.data['message'] as String;
            break;
          case 'quota':
            quota = AiQuota.fromJson(event.data);
            break;
          case 'retrieval':
            // 检索成本记录：请求次数、命中数、上下文大小、耗时
            lastRetrieval = Map<String, dynamic>.from(event.data);
            break;
          case 'citations':
            turn.citations = (event.data['items'] as List)
                .map((c) => AiCitation.fromJson(Map<String, dynamic>.from(c)))
                .toList();
            break;
          case 'delta':
            // kind=reasoning 是推理模型的思考过程，必须与正式答案分开，
            // 否则会被当成医学结论展示并落库。
            final isReasoning = event.data['kind'] == 'reasoning';
            _enqueueText(
              turn,
              event.data['text'] as String,
              lines: event.data['reveal'] == 'lines',
              target: isReasoning ? 'reasoning' : 'answer',
            );
            turn.status = 'streaming';
            phase = isReasoning ? '模型思考中' : '正在生成回答';
            break;
          case 'model':
            // 实际生成模型（服务商 modelId），不是本地配置 id
            turn.model = event.data['id'] as String?;
            turn.modelLabel = event.data['label'] as String?;
            turn.customConfigId = event.data['config_id'] as String?;
            break;
          case 'usage':
            // 只有服务商真的返回 usage 时才记录；不估算、不编造
            lastUsage = Map<String, dynamic>.from(event.data);
            break;
          case 'answer':
            // Google returns its full authoritative text/references at the end.
            // Finish displaying received fragments before adding final citations.
            await _drained?.future;
            if (generation != _generation || _disposed) break;
            turn.answer = event.data['text'] as String;
            turn.hasAnswer = turn.answer.isNotEmpty;
            break;
          case 'done':
            await _drained?.future;
            if (generation != _generation || _disposed) break;
            if (turn.hasAnswer) {
              turn.status = 'complete';
            } else if (turn.reasoning.isNotEmpty) {
              // 服务商只给了思考过程，没有正式答案：不能算成功。
              turn.status = 'incomplete';
              turn.error = '模型只返回了推理过程，未给出正式答案';
            } else {
              turn.status = 'error';
              turn.error = '模型未返回任何内容';
            }
            break;
          case 'error':
            _flushText();
            turn.status = 'error';
            turn.error = event.data['message'] as String? ?? '回答未完成，请重试';
            break;
        }
        _notify();
      }
      if (generation != _generation && turn.status != 'complete') {
        turn.status = 'stopped';
      } else if (turn.status == 'pending' || turn.status == 'streaming') {
        turn.status = 'error';
        turn.error = '连接中断，已保留当前回答';
      }
    } catch (e) {
      if (turn != null) {
        turn.status = generation == _generation ? 'error' : 'stopped';
        turn.error = generation == _generation
            ? (e is AiSearchException ? e.message : '网络连接失败，请重试')
            : null;
      } else {
        error = '创建或保存会话失败，请重试';
      }
    } finally {
      _flushText();
      _checkpoint?.cancel();
      _checkpoint = null;
      if (turn != null) {
        try {
          await _save(turn, position);
        } catch (_) {
          error = '本地保存失败，请检查存储空间';
        }
      }
      if (!_disposed) {
        try {
          sessions = await store.sessions();
        } catch (_) {
          error = '会话列表刷新失败，请重新打开页面';
        }
      }
      busy = false;
      _notify();
      if (!_disposed) unawaited(refreshQuota());
    }
  }

  void stop() {
    if (!busy) return;
    ++_generation;
    _flushText();
    gateway.cancel();
    phase = '正在停止';
    _notify();
  }

  @override
  void dispose() {
    _disposed = true;
    ++_generation;
    _checkpoint?.cancel();
    _flushText();
    gateway.dispose();
    super.dispose();
  }
}

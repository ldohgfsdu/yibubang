// 奇学个性化教学 · 闭环服务
//
// 闭环：路由 → 只读上下文 → 证据组装 → 生成 → 记录。
// 首期由用户主动触发：suggest() 只产出建议（不调模型），teach() 才真正调用。
//
// 硬约束：
//   1 不写 Core 权威数据：只读 qx_attempt / qx_projection，教学记录写用户库独立表
//   2 无权威判分时禁止个性化错误诊断，但保留用户主动请求的普通讲解
//   3 即时回忆只写 TeachingRecall，不写权威复测事件、不改原定调度
//   4 教材调用继承 B 阶段设置与授权（ai_third_party_textbook_share），不另设开关
//   5 外发上下文是最小必要白名单，不含 learner_id / event_id / 精确时间戳 / 完整历史
//   6 不引入掌握度模型，不修改调度算法
import 'dart:convert';
import 'dart:math';

import 'package:shared_preferences/shared_preferences.dart';

import '../core/qixue/qixue_answer_codec.dart';
import '../core/qixue/qixue_answer_flow.dart';
import '../core/qixue/qixue_bridge.dart';
import '../core/qixue/qixue_store.dart';
import '../db/qixue_teaching_store.dart';
import '../models/question.dart';
import '../repositories/question_search_repository.dart';
import 'openai_compatible_client.dart' show aiThirdPartyTextbookShareKey;
import 'qixue_evidence_reranker.dart';
import 'qixue_evidence_retriever.dart';
import 'qixue_teaching_client.dart';
import 'qixue_teaching_context.dart';
import 'qixue_teaching_evidence.dart';
import 'qixue_teaching_models.dart';
import 'qixue_teaching_router.dart';
import 'textbook_client.dart';

/// 教学建议（只读产出，不调模型）
class TeachingSuggestion {
  const TeachingSuggestion({
    required this.plan,
    required this.signal,
    required this.available,
    required this.remainingBudget,
    this.blockedReason,
  });

  final TeachingPlan plan;
  final TeachingSignal? signal;

  /// 是否可以进入个性化教学
  final bool available;
  final int remainingBudget;
  final String? blockedReason;

  bool get suggestsTeaching => available && plan.suggestsTeaching;
}

/// 教学结果
class TeachingResult {
  const TeachingResult({
    required this.teachingId,
    required this.plan,
    required this.status,
    required this.evidenceCount,
    this.text,
    this.citations = const [],
    this.error,
    this.isolated = const [],
    this.hasLicenseUnknown = false,
  });

  final String teachingId;
  final TeachingPlan plan;

  /// generated / invalid / failed / blocked
  final String status;
  final int evidenceCount;
  final String? text;
  final List<Map<String, dynamic>> citations;
  final String? error;
  final List<Map<String, String>> isolated;
  final bool hasLicenseUnknown;

  bool get ok => status == 'generated';
}

/// 输出校验结果
class TeachingOutputCheck {
  const TeachingOutputCheck({
    required this.text,
    required this.valid,
    required this.reason,
  });

  final String text;
  final bool valid;
  final String? reason;
}

class QixueTeachingService {
  QixueTeachingService({
    QixueTeachingStore? store,
    TeachingGenerator? client,
    QixueEvidenceRetriever Function()? retrieverFactory,
  })  : _store = store ?? QixueTeachingStore(),
        _client = client ?? QixueTeachingClient(),
        _retrieverFactory = retrieverFactory ?? _defaultRetriever;

  final QixueTeachingStore _store;
  final TeachingGenerator _client;
  final QixueEvidenceRetriever Function() _retrieverFactory;

  /// 每日 AI 预算（可配置初始值）
  static const String dailyBudgetKey = 'teaching_daily_budget';
  static const int defaultDailyBudget = 20;

  /// 上下文截断上限（外发白名单）
  static const int maxTitleChars = 400;
  static const int maxOptionChars = 120;
  static const int maxExplainChars = 1200;

  /// 普通讲解（无权威判分）固定字数上限
  static const int plainExplainMaxChars = 300;

  static final Random _random = Random();

  static QixueEvidenceRetriever _defaultRetriever() {
    final repo = QuestionSearchRepository();
    return QixueEvidenceRetriever(
      textbook: TextbookClient(),
      questionSearch: (kw) => QixueEvidenceRetriever.searchQuestionBank(repo, kw),
      options: const QixueRetrievalOptions(),
      settingsManaged: true,
    );
  }

  // ------------------------------------------------------------------
  // ① 建议（只读，不调模型）
  // ------------------------------------------------------------------

  Future<TeachingSuggestion> suggest({
    required QixueStore store,
    required QixueCore core,
    required QixueScope scope,
    required QuestionKeyDto questionKey,
    required String currentEventId,
    int? nowMs,
  }) async {
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final failed = await _store.failedValidationCount(
      learnerId: scope.learnerId,
      itemId: scope.itemId,
      itemVersion: scope.itemVersion,
      sandbox: scope.sandbox,
    );

    TeachingSignal signal;
    try {
      signal = await QixueTeachingContext.derive(
        store: store,
        core: core,
        scope: scope,
        questionKey: questionKey,
        currentEventId: currentEventId,
        nowMs: now,
        failedValidations: failed,
      );
    } on TeachingContextUnavailable catch (e) {
      // Core 不可用：不做个性化诊断，也不降级猜测
      return TeachingSuggestion(
        plan: const TeachingPlan(
          band: TeachingBand.notGraded,
          personalized: false,
          highConfidenceError: false,
          keepUnknown: false,
          action: '不提供个性化错误诊断',
          depth: TeachingDepth.none,
          textbookCap: 0,
          questionCap: 0,
          relatedCap: 0,
          maxChars: 0,
          budgetWeight: 0,
          reason: 'Core 不可用，禁止个性化错误诊断',
        ),
        signal: null,
        available: false,
        remainingBudget: await remainingBudget(nowMs: now),
        blockedReason: e.message,
      );
    }

    final plan = QixueTeachingRouter.route(signal);
    final budget = await remainingBudget(nowMs: now);
    final exhausted = plan.band == TeachingBand.exhausted;
    return TeachingSuggestion(
      plan: plan,
      signal: signal,
      available: plan.personalized && !exhausted,
      remainingBudget: budget,
      blockedReason: exhausted
          ? '教学无效上限：停止建议，转前置知识或人工'
          : (plan.personalized ? null : '无权威判分，禁止个性化错误诊断'),
    );
  }

  // ------------------------------------------------------------------
  // ② 教学（用户主动触发，唯一模型调用点）
  // ------------------------------------------------------------------

  Future<TeachingResult> teach({
    required QixueStore store,
    required QixueCore core,
    required QixueScope scope,
    required QuestionKeyDto questionKey,
    required String currentEventId,
    required Question question,
    required String pickedResponse,
    List<String> subjectHints = const [],
    bool plainExplainRequested = false,
    int? nowMs,
  }) async {
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final suggestion = await suggest(
      store: store,
      core: core,
      scope: scope,
      questionKey: questionKey,
      currentEventId: currentEventId,
      nowMs: now,
    );
    final plan = suggestion.plan;
    final teachingId = _newId(now);

    // 无权威判分：禁止个性化诊断；仅在用户主动请求时提供普通讲解
    if (!plan.personalized) {
      if (!plainExplainRequested) {
        await _record(
          id: teachingId,
          scope: scope,
          triggerEventId: currentEventId,
          plan: plan,
          signal: suggestion.signal,
          question: question,
          status: 'blocked',
          error: suggestion.blockedReason ?? '无权威判分，禁止个性化错误诊断',
          nowMs: now,
        );
        return TeachingResult(
          teachingId: teachingId,
          plan: plan,
          status: 'blocked',
          evidenceCount: 0,
          error: suggestion.blockedReason ?? '无权威判分，禁止个性化错误诊断',
        );
      }
    }

    // 确定且答对 / 自信度未知：不调用模型（省预算，也避免空证据下的自相矛盾讲解）
    if (plan.personalized &&
        (plan.band == TeachingBand.none ||
            plan.band == TeachingBand.keepUnknown)) {
      final msg = plan.band == TeachingBand.none
          ? '确定且答对，无需额外讲解'
          : '自信度未知，保持未知，不提供额外讲解';
      await _record(
        id: teachingId,
        scope: scope,
        triggerEventId: currentEventId,
        plan: plan,
        signal: suggestion.signal,
        question: question,
        status: 'blocked',
        error: msg,
        nowMs: now,
      );
      return TeachingResult(
        teachingId: teachingId,
        plan: plan,
        status: 'blocked',
        evidenceCount: 0,
        error: msg,
      );
    }

    // 预算（首期由用户主动触发，仍受日预算约束）
    final budget = await remainingBudget(nowMs: now);
    if (budget <= 0) {
      await _record(
        id: teachingId,
        scope: scope,
        triggerEventId: currentEventId,
        plan: plan,
        signal: suggestion.signal,
        question: question,
        status: 'blocked',
        error: '今日 AI 预算已用完',
        nowMs: now,
      );
      return TeachingResult(
        teachingId: teachingId,
        plan: plan,
        status: 'blocked',
        evidenceCount: 0,
        error: '今日 AI 预算已用完',
      );
    }

    // 无权威判分但用户主动请求普通讲解：使用普通讲解预算，不做错因诊断
    final effectivePlan = plan.personalized
        ? plan
        : const TeachingPlan(
            band: TeachingBand.notGraded,
            personalized: false,
            highConfidenceError: false,
            keepUnknown: false,
            action: '普通讲解（无个性化诊断）',
            depth: TeachingDepth.l2,
            textbookCap: 2,
            questionCap: 1,
            relatedCap: 0,
            maxChars: plainExplainMaxChars,
            budgetWeight: 1,
            reason: '用户主动请求普通讲解',
          );

    // 证据组装（教材授权继承 B 阶段设置）
    final prefs = await SharedPreferences.getInstance();
    final allowTextbook =
        prefs.getBool(aiThirdPartyTextbookShareKey) ?? true;
    final bundle = await QixueTeachingEvidence.assemble(
      retriever: _retrieverFactory(),
      plan: effectivePlan,
      query: _evidenceQuery(question),
      allowCloudTextbook: allowTextbook,
      // 复用已有重排序能力：题目学科提示进入 RerankContext.subjectHints，
      // 使核心教材优先、跨学科按需补充；不新增检索算法
      rerankContext: RerankContext(
        query: _evidenceQuery(question),
        intent: QixueEvidenceReranker.inferIntent(_evidenceQuery(question)),
        subjectHints: subjectHints,
      ),
    );

    // 提示词（最小必要上下文）
    final messages = _buildMessages(
      plan: effectivePlan,
      signal: suggestion.signal,
      question: question,
      pickedResponse: pickedResponse,
      bundle: bundle,
      plainExplain: !plan.personalized,
    );
    final promptChars = messages.fold<int>(
      0,
      (acc, m) => acc + (m['content']?.length ?? 0),
    );

    TeachingGeneration generation;
    try {
      generation = await _client.generate(messages: messages);
    } on TeachingUnavailable catch (e) {
      await _record(
        id: teachingId,
        scope: scope,
        triggerEventId: currentEventId,
        plan: effectivePlan,
        signal: suggestion.signal,
        question: question,
        status: 'failed',
        error: e.message,
        evidenceIds: bundle.evidenceIds,
        evidenceCount: bundle.items.length,
        promptChars: promptChars,
        isolated: bundle.isolated,
        nowMs: now,
      );
      return TeachingResult(
        teachingId: teachingId,
        plan: effectivePlan,
        status: 'failed',
        evidenceCount: bundle.items.length,
        error: e.message,
        isolated: bundle.isolated,
        hasLicenseUnknown: bundle.hasLicenseUnknown,
      );
    }

    final check = validateOutput(
      generation.text,
      evidenceCount: bundle.items.length,
      requireDiagnosticSection: effectivePlan.personalized,
      maxChars: effectivePlan.maxChars,
    );
    final citations = [
      for (final c in QixueEvidenceRetriever.toCitations(bundle.evidence))
        c.toJson(),
    ];

    await _record(
      id: teachingId,
      scope: scope,
      triggerEventId: currentEventId,
      plan: effectivePlan,
      signal: suggestion.signal,
      question: question,
      status: check.valid ? 'generated' : 'invalid',
      error: check.reason,
      evidenceIds: bundle.evidenceIds,
      evidenceCount: bundle.items.length,
      promptChars: promptChars,
      outputText: check.text,
      citations: citations,
      modelConfigId: generation.modelConfigId,
      modelId: generation.modelId,
      promptTokens: generation.promptTokens,
      completionTokens: generation.completionTokens,
      isolated: bundle.isolated,
      nowMs: now,
    );

    return TeachingResult(
      teachingId: teachingId,
      plan: effectivePlan,
      status: check.valid ? 'generated' : 'invalid',
      evidenceCount: bundle.items.length,
      text: check.text,
      citations: citations,
      error: check.reason,
      isolated: bundle.isolated,
      hasLicenseUnknown: bundle.hasLicenseUnknown,
    );
  }

  // ------------------------------------------------------------------
  // ③ 即时闭卷回忆（不写权威事件、不改调度）
  // ------------------------------------------------------------------

  Future<String> recordRecall({
    required String teachingId,
    required QixueScope scope,
    required String rawText,
    List<String> scoringPoints = const [],
    String? selfRating,
    int? nowMs,
  }) async {
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final id = _newId(now);
    await _store.insertRecall(
      TeachingRecallRecord(
        id: id,
        teachingId: teachingId,
        learnerId: scope.learnerId,
        itemId: scope.itemId,
        itemVersion: scope.itemVersion,
        sandbox: scope.sandbox,
        rawText: rawText,
        scoringPoints: scoringPoints,
        selfRating: selfRating,
        createdAt: now,
      ),
    );
    return id;
  }

  // ------------------------------------------------------------------
  // ④ 教学后有效验证同步（只读 Core，失败才计一次）
  // ------------------------------------------------------------------

  /// 对每条 pending 教学记录，找其之后的第一条**有效**事件（Core evaluated 中出现），
  /// 判为 passed / failed。找不到则保持 pending。
  Future<int> syncValidations({
    required QixueStore store,
    required QixueCore core,
    required Future<QuestionKeyDto?> Function(
      String itemId,
      String itemVersion,
    ) keyResolver,
  }) async {
    final pending = await _store.pendingValidations();
    var updated = 0;
    for (final row in pending) {
      final itemId = row['item_id'] as String;
      final itemVersion = row['item_version'] as String;
      final learnerId = row['learner_id'] as String;
      final sandbox = (row['sandbox'] as int?) == 1;
      final createdAt = (row['created_at'] as int?) ?? 0;
      final key = await keyResolver(itemId, itemVersion);
      if (key == null) continue;

      final scope = QixueScope(
        learnerId: learnerId,
        itemId: itemId,
        itemVersion: itemVersion,
        sandbox: sandbox,
      );
      final rows = await store.attemptsInScope(scope);
      final after = rows
          .where((r) => ((r['occurred_at_ms'] as int?) ?? 0) > createdAt)
          .toList();
      if (after.isEmpty) continue;

      Map<String, dynamic> projection;
      try {
        projection = await core.project(
          index: [MapEntry(itemId, key.toJson())],
          events: [
            for (final r in rows)
              {
                'id': r['event_id'],
                'task_id': r['task_id'],
                'item_id': r['item_id'],
                'response': r['response'],
                'confidence': r['confidence'],
                'at_ms': r['occurred_at_ms'],
              },
          ],
        );
      } catch (_) {
        continue; // Core 不可用：保持 pending，不猜测
      }

      final evaluated = <String, bool>{};
      final raw = projection['evaluated'];
      if (raw is List) {
        for (final e in raw) {
          if (e is Map && e['event_id'] is String && e['correct'] is bool) {
            evaluated[e['event_id'] as String] = e['correct'] as bool;
          }
        }
      }

      for (final r in after) {
        final id = r['event_id'] as String;
        final correct = evaluated[id];
        if (correct == null) continue;
        await _store.markValidation(
          id: row['id'] as String,
          status: correct ? 'passed' : 'failed',
          validatedEventId: id,
        );
        updated++;
        break; // 只取教学后的第一条有效事件
      }
    }
    return updated;
  }

  // ------------------------------------------------------------------
  // 预算
  // ------------------------------------------------------------------

  Future<int> dailyBudget() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getInt(dailyBudgetKey) ?? defaultDailyBudget;
  }

  Future<int> remainingBudget({int? nowMs}) async {
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final startOfDay = DateTime.fromMillisecondsSinceEpoch(now)
        .copyWith(hour: 0, minute: 0, second: 0, millisecond: 0)
        .millisecondsSinceEpoch;
    final used = await _store.countSince(startOfDay);
    final budget = await dailyBudget();
    return budget - used;
  }

  // ------------------------------------------------------------------
  // 输出校验
  // ------------------------------------------------------------------

  /// 校验并清洗模型输出：
  ///   1 越界引用编号 [n] 直接裁掉（不重试模型）
  ///   2 个性化讲解必须含【判据】与错因段，否则判 invalid
  ///   3 空输出判 invalid
  static TeachingOutputCheck validateOutput(
    String raw, {
    required int evidenceCount,
    required bool requireDiagnosticSection,
    required int maxChars,
  }) {
    var text = raw.trim();
    if (text.isEmpty) {
      return const TeachingOutputCheck(text: '', valid: false, reason: '模型输出为空');
    }

    // 裁掉越界引用编号
    text = text.replaceAllMapped(RegExp(r'\[(\d{1,3})\]'), (m) {
      final n = int.tryParse(m.group(1) ?? '');
      if (n == null || n < 1 || n > evidenceCount) return '';
      return m.group(0)!;
    });

    if (requireDiagnosticSection) {
      if (!text.contains('【判据】')) {
        return TeachingOutputCheck(
          text: text,
          valid: false,
          reason: '缺少【判据】段',
        );
      }
      if (!text.contains('【你的选择错在哪】') && !text.contains('【你为什么对】')) {
        return TeachingOutputCheck(
          text: text,
          valid: false,
          reason: '缺少错因段',
        );
      }
    }

    if (maxChars > 0 && text.length > maxChars * 3) {
      // 明显超出上限（留出格式余量）判 invalid，避免把冗长回答当成合格讲解
      return TeachingOutputCheck(
        text: text,
        valid: false,
        reason: '输出长度超出上限（${text.length} > ${maxChars * 3}）',
      );
    }

    return TeachingOutputCheck(text: text, valid: true, reason: null);
  }

  // ------------------------------------------------------------------
  // 内部：提示词与记录
  // ------------------------------------------------------------------

  static const String _systemPrompt = '''
你是奇学教学助手，针对学习者刚刚的一次作答给出有依据的讲解。
规则：
1 只使用「证据」部分列出的内容；没有依据时明确写「无教材依据」，禁止编造教材名称、页码与编号。
2 每个结论后标注来源编号 [n]，n 必须来自证据编号。
3 先说学习者错在哪，再给正确依据；不要复述题干。
4 超出字数上限时优先保留【判据】与【你的选择错在哪】。
5 不要输出任何个人身份信息，不要提及内部记录编号。
输出必须逐段，缺段视为失败：
【判据】一句话给出该题的核心判断依据
【你的选择错在哪】针对学习者所选项说明错因（答对时写【你为什么对】）
【正确依据】逐条给依据，每条后标 [n]
【鉴别】仅深度 L3 需要：易混概念对比
【下一步】一句话行动建议，不要指定具体题目编号
''';

  static const String _plainSystemPrompt = '''
你是奇学教学助手，为学习者讲解一道题目。
规则：
1 只使用「证据」部分列出的内容；没有依据时明确写「无教材依据」，禁止编造教材名称、页码与编号。
2 每个结论后标注来源编号 [n]，n 必须来自证据编号。
3 不要输出任何个人身份信息，不要提及内部记录编号。
输出必须逐段：
【判据】一句话给出该题的核心判断依据
【正确依据】逐条给依据，每条后标 [n]
【下一步】一句话行动建议，不要指定具体题目编号
''';

  List<Map<String, String>> _buildMessages({
    required TeachingPlan plan,
    required TeachingSignal? signal,
    required Question question,
    required String pickedResponse,
    required TeachingEvidenceBundle bundle,
    required bool plainExplain,
  }) {
    final options = _optionsOf(question);
    final buffer = StringBuffer();

    // 普通讲解（无权威判分）没有档位：固定 L2 / 300 字，且不做错因诊断
    final depth = plainExplain ? TeachingDepth.l2 : plan.depth;
    final maxChars = plainExplain ? plainExplainMaxChars : plan.maxChars;

    if (!plainExplain) {
      buffer.writeln('教学动作：${plan.action}（档位 ${plan.band.code}）');
      if (signal != null) {
        buffer.writeln('本次作答：${signal.correct ? '正确' : '错误'}'
            '；自信度：${signal.confidence}');
        if (signal.recentWrongStreak > 1) {
          buffer.writeln('近期连续错误：${signal.recentWrongStreak} 条');
        }
        if (plan.highConfidenceError) {
          buffer.writeln('标记：高自信答错（需优先纠正错误认知）');
        }
      }
    }
    buffer.writeln('讲解深度：${depth.code}；字数上限：$maxChars');
    buffer.writeln();
    buffer.writeln('题目：${_clip(question.title ?? '', maxTitleChars)}');
    if (options.isNotEmpty) {
      buffer.writeln('选项：');
      for (final o in options) {
        buffer.writeln('${o.key}. ${_clip(o.title, maxOptionChars)}');
      }
      final answerKeys = _answerKeys(options, question.answer ?? '');
      final pickedKeys = _pickedKeys(options, pickedResponse);
      buffer.writeln('正确答案：${answerKeys.join()}');
      buffer.writeln('学习者选择：${pickedKeys.isEmpty ? '（未作答）' : pickedKeys.join()}');
    }
    final explain = _clip(question.explain ?? '', maxExplainChars);
    if (explain.isNotEmpty) {
      buffer.writeln();
      buffer.writeln('题库解析：$explain');
    }
    buffer.writeln();
    buffer.write(
      QixueEvidenceRetriever.buildEvidencePrompt(
        '请讲解这道题',
        bundle.evidence,
      ),
    );

    return [
      {
        'role': 'system',
        'content': plainExplain ? _plainSystemPrompt : _systemPrompt,
      },
      {'role': 'user', 'content': buffer.toString()},
    ];
  }

  /// 检索查询：题干 + 解析关键词（不含任何个人数据）
  static String _evidenceQuery(Question question) {
    final title = _clip(question.title ?? '', maxTitleChars);
    final explain = _clip(question.explain ?? '', 200);
    return explain.isEmpty ? title : '$title $explain';
  }

  static String _clip(String s, int max) {
    final t = s.replaceAll(RegExp(r'\s+'), ' ').trim();
    return t.length <= max ? t : '${t.substring(0, max)}…';
  }

  static List<_Option> _optionsOf(Question question) {
    final raw = question.option;
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      final out = <_Option>[];
      for (final e in decoded) {
        if (e is Map) {
          out.add(
            _Option(
              key: (e['key'] as String? ?? '').toUpperCase(),
              title: (e['title'] as String? ?? ''),
            ),
          );
        }
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  static List<String> _answerKeys(List<_Option> options, String answer) {
    final idx = QixueAnswerCodec.answerIndices(
      options.map((o) => {'key': o.key}).toList(),
      answer,
    );
    return idx.map((i) => options[i].key).toList();
  }

  static List<String> _pickedKeys(List<_Option> options, String response) {
    final keys = QixueAnswerCodec.decode(
      options.map((o) => {'key': o.key}).toList(),
      response,
    );
    return keys.split('').where((c) => c.isNotEmpty).toList();
  }

  Future<void> _record({
    required String id,
    required QixueScope scope,
    required String triggerEventId,
    required TeachingPlan plan,
    required TeachingSignal? signal,
    required Question question,
    required String status,
    required int nowMs,
    String? error,
    List<String> evidenceIds = const [],
    int evidenceCount = 0,
    int promptChars = 0,
    String? outputText,
    List<Map<String, dynamic>> citations = const [],
    String? modelConfigId,
    String? modelId,
    int? promptTokens,
    int? completionTokens,
    List<Map<String, String>> isolated = const [],
  }) async {
    final hasExplain = (question.explain ?? '').trim().isNotEmpty;
    await _store.insertEvent(
      TeachingEventRecord(
        id: id,
        learnerId: scope.learnerId,
        itemId: scope.itemId,
        itemVersion: scope.itemVersion,
        sandbox: scope.sandbox,
        triggerEventId: triggerEventId,
        band: plan.band.code,
        personalized: plan.personalized,
        highConfidenceError: plan.highConfidenceError,
        keepUnknown: plan.keepUnknown,
        correct: signal?.correct,
        confidence: signal?.confidence,
        recentWrongStreak: signal?.recentWrongStreak ?? 0,
        mistakes: signal?.mistakes ?? 0,
        isReview: signal?.isReview ?? false,
        hasExplain: hasExplain,
        depth: plan.depth.code,
        action: plan.action,
        reason: plan.reason,
        evidenceIds: evidenceIds,
        evidenceCount: evidenceCount,
        promptChars: promptChars,
        outputText: outputText,
        citations: citations,
        modelConfigId: modelConfigId,
        modelId: modelId,
        promptTokens: promptTokens,
        completionTokens: completionTokens,
        status: status,
        error: error,
        createdAt: nowMs,
      ),
    );
  }

  static String _newId(int nowMs) =>
      't_${nowMs}_${_random.nextInt(0x7fffffff).toRadixString(16)}';
}

class _Option {
  const _Option({required this.key, required this.title});
  final String key;
  final String title;
}

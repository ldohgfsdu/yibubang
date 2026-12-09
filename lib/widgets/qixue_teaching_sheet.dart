// 奇学 AI 讲解面板（底部弹窗）
//
// 触发：用户主动点击「AI 讲解」/「闭卷回忆」，不自动消耗模型额度。
//
// 内容：
//   1 讲解正文（分段标记渲染）
//   2 引用列表（点击打开教材原页或题目页，复用现有定位能力）
//   3 即时闭卷回忆（只写 TeachingRecall，不写权威复测事件、不改原定复测时间）
//
// 约束：
//   1 不修改 Core、不改判分与调度
//   2 无权威判分时不提供个性化错误诊断（由 QixueTeachingService 拦截）
//   3 失败不重试、不回退内置模型
import 'package:flutter/material.dart';

import '../core/qixue/qixue_answer_codec.dart';
import '../core/qixue/qixue_answer_flow.dart';
import '../core/qixue/qixue_session.dart';
import '../core/qixue/qixue_store.dart';
import '../models/ai_search.dart';
import '../models/chapter.dart';
import '../models/question.dart';
import '../repositories/question_search_repository.dart';
import '../screens/question_detail/question_detail_controller.dart';
import '../screens/question_detail_page.dart';
import '../screens/textbook_reader_page.dart';
import '../services/qixue_teaching_service.dart';

class QixueTeachingSheet extends StatefulWidget {
  const QixueTeachingSheet({
    super.key,
    required this.question,
    required this.learnerId,
    required this.itemVersion,
    required this.eventId,
    required this.rawResponse,
    this.subjectHints = const [],
  });

  final Question question;
  final String learnerId;
  final String itemVersion;

  /// 本次提交的事件 ID（权威判分所属事件）
  final String eventId;

  /// 本次提交的原始选择（索引串）
  final String rawResponse;

  /// 题目所属学科（用于核心教材优先，跨学科按需补充）
  final List<String> subjectHints;

  static Future<void> show(
    BuildContext context, {
    required Question question,
    required String learnerId,
    required String itemVersion,
    required String eventId,
    required String rawResponse,
    List<String> subjectHints = const [],
  }) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.72,
        minChildSize: 0.4,
        maxChildSize: 0.95,
        builder: (context, scrollController) => QixueTeachingSheet(
          question: question,
          learnerId: learnerId,
          itemVersion: itemVersion,
          eventId: eventId,
          rawResponse: rawResponse,
          subjectHints: subjectHints,
        ),
      ),
    );
  }

  @override
  State<QixueTeachingSheet> createState() => _QixueTeachingSheetState();
}

class _QixueTeachingSheetState extends State<QixueTeachingSheet> {
  final QixueTeachingService _service = QixueTeachingService();
  final TextEditingController _recall = TextEditingController();

  bool _loading = true;
  String? _error;
  TeachingResult? _result;
  bool _recallSaved = false;

  @override
  void initState() {
    super.initState();
    _run();
  }

  @override
  void dispose() {
    _recall.dispose();
    super.dispose();
  }

  QuestionKeyDto _questionKey() {
    final opts = QuestionDetailController.getOptionJson(widget.question)
        .cast<Map<String, dynamic>>();
    final answerIndices =
        QixueAnswerCodec.answerIndices(opts, widget.question.answer ?? '');
    final isMulti = widget.question.type == '2';
    final cid = widget.question.chapterId;
    return QuestionKeyDto(
      system: (cid == null || cid.isEmpty) ? '未分类' : cid,
      optionCount: opts.length,
      answerIndex: answerIndices.isEmpty ? -1 : answerIndices.first,
      answerIndices: isMulti ? answerIndices : const [],
    );
  }

  QixueScope get _scope => QixueScope(
        learnerId: widget.learnerId,
        itemId: widget.question.id,
        itemVersion: widget.itemVersion,
        sandbox: true,
      );

  Future<void> _run() async {
    setState(() {
      _loading = true;
      _error = null;
    });

    final session = QixueSession.instance;
    final flow = await session.ensureReady();
    if (!mounted) return;
    if (flow == null) {
      setState(() {
        _loading = false;
        _error = session.coreError ?? '奇学 Core 不可用';
      });
      return;
    }
    final core = flow.bridge;
    if (core == null) {
      setState(() {
        _loading = false;
        _error = '奇学 Core 不可用';
      });
      return;
    }

    try {
      final result = await _service.teach(
        store: flow.store,
        core: core,
        scope: _scope,
        questionKey: _questionKey(),
        currentEventId: widget.eventId,
        question: widget.question,
        pickedResponse: widget.rawResponse,
        subjectHints: widget.subjectHints,
      );
      if (!mounted) return;
      setState(() {
        _loading = false;
        _result = result;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '讲解生成失败：$e';
      });
    }
  }

  Future<void> _saveRecall() async {
    final result = _result;
    if (result == null) return;
    final text = _recall.text.trim();
    if (text.isEmpty) return;
    await _service.recordRecall(
      teachingId: result.teachingId,
      scope: _scope,
      rawText: text,
    );
    if (!mounted) return;
    setState(() => _recallSaved = true);
  }

  Future<void> _openCitation(AiCitation citation) async {
    try {
      if (citation.isTextbook) {
        await Navigator.of(context).push(
          MaterialPageRoute(builder: (_) => TextbookReaderPage(citation: citation)),
        );
        return;
      }
      final repository = QuestionSearchRepository();
      final found = await repository.findQuestion(citation.questionId);
      if (found == null || !mounted) return;
      final question =
          await repository.getQuestionById(found.bankId, citation.questionId);
      if (question == null || !mounted) return;
      final user = await repository.getUserQuestionById(citation.questionId) ??
          UserQuestion(
            id: citation.questionId,
            chapterId: question.chapterId ?? '',
            chapterParentId: question.chapterParentId ?? '',
            cutQuestion: '0',
            userAnswer: '',
            status: 0,
            collection: 0,
          );
      if (!mounted) return;
      await Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => QuestionDetailPage(
            chapter: Chapter(
              id: question.chapterId ?? '',
              name: found.subjectName ?? found.bankName,
              subjectId: question.chapterParentId ?? '',
              correct: 0,
              incorrect: 0,
              total: 1,
              identityId: question.identityId,
            ),
            questions: [question],
            userQuestions: [user],
            questionIndex: 0,
            bankId: found.bankId,
            enableChapterSwitch: false,
          ),
        ),
      );
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('暂时无法打开该引用，请稍后再试')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    return Padding(
      // 软键盘弹出时整体上移，保证底部「保存回忆」始终可见可点
      padding: EdgeInsets.fromLTRB(
        16,
        12,
        16,
        16 + MediaQuery.viewInsetsOf(context).bottom,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.school_outlined, size: 20),
              const SizedBox(width: 8),
              Text('AI 讲解', style: theme.textTheme.titleMedium),
              const Spacer(),
              IconButton(
                onPressed: () => Navigator.of(context).pop(),
                icon: const Icon(Icons.close),
                tooltip: '关闭',
              ),
            ],
          ),
          const Divider(height: 1),
          const SizedBox(height: 8),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _error != null
                    ? _buildMessage(context, _error!, scheme.error)
                    : _buildContent(context, scheme),
          ),
          if (_result != null && _result!.status != 'blocked')
            _buildRecallBar(context),
        ],
      ),
    );
  }

  Widget _buildMessage(BuildContext context, String text, Color color) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 24),
      child: Text(text, style: TextStyle(color: color)),
    );
  }

  Widget _buildContent(BuildContext context, ColorScheme scheme) {
    final result = _result!;
    final theme = Theme.of(context);

    if (result.status == 'blocked') {
      return _buildMessage(
        context,
        result.error ?? '当前不提供个性化讲解',
        scheme.onSurfaceVariant,
      );
    }

    return ListView(
      padding: const EdgeInsets.only(bottom: 12),
      children: [
        // 可追溯理由（RC1.1 §8.3）
        Text(
          '触发原因：${result.plan.reason}',
          style: theme.textTheme.bodySmall?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 12),
        if (result.text != null && result.text!.isNotEmpty)
          SelectableText(result.text!, style: theme.textTheme.bodyMedium),
        if (result.status == 'invalid')
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              '讲解未通过格式校验：${result.error ?? ''}',
              style: TextStyle(color: scheme.error),
            ),
          ),
        if (result.citations.isNotEmpty) ...[
          const SizedBox(height: 16),
          Text('引用来源', style: theme.textTheme.titleSmall),
          const SizedBox(height: 4),
          for (final c in result.citations)
            ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: Text('[${c['number']}]'),
              title: Text(
                (c['kind'] == 'textbook')
                    ? '${c['book_title'] ?? ''} '
                        '${(c['printed_page'] as String?)?.isNotEmpty == true ? 'p${c['printed_page']}' : 'PDF p${c['pdf_page']}'}'
                    : '题库 ${c['question_id'] ?? ''}',
              ),
              trailing: const Icon(Icons.open_in_new, size: 16),
              onTap: () => _openCitation(AiCitation.fromJson(c)),
            ),
        ],
        const SizedBox(height: 16),
        const Divider(height: 1),
        const SizedBox(height: 8),
        Text('即时闭卷回忆', style: theme.textTheme.titleSmall),
        const SizedBox(height: 4),
        Text(
          '不看答案复述判断依据。此记录只用于发现缺口，'
          '不写入权威复测事件，也不改变原定复测时间。',
          style: theme.textTheme.bodySmall
              ?.copyWith(color: scheme.onSurfaceVariant),
        ),
        const SizedBox(height: 8),
        TextField(
          controller: _recall,
          minLines: 2,
          maxLines: 5,
          decoration: const InputDecoration(
            border: OutlineInputBorder(),
            hintText: '用自己的话写一遍判断依据',
          ),
        ),
      ],
    );
  }

  /// 固定在面板底部的回忆保存栏（不随内容滚动，不被软键盘遮挡）
  Widget _buildRecallBar(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Row(
        children: [
          OutlinedButton(
            onPressed: _recallSaved ? null : _saveRecall,
            child: Text(_recallSaved ? '已保存' : '保存回忆'),
          ),
          const SizedBox(width: 12),
          if (_recallSaved)
            Text(
              '已记录（不计入权威复测）',
              style: theme.textTheme.bodySmall,
            ),
        ],
      ),
    );
  }
}

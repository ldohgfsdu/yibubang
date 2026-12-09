import 'package:flutter/material.dart';

import '../../db/question_bank_manager.dart';
import '../../models/question.dart';
import '../../widgets/qixue_answer_footer.dart';
import '../../widgets/qixue_teaching_sheet.dart';
import '../../widgets/reading_layout.dart';
import 'question_detail_controller.dart';
import 'question_explain_view.dart';
import 'question_header_view.dart';
import 'question_options_view.dart';

/// 单道题目的独立渲染容器
///
/// 具备独立局部状态刷新能力。当本道题目作答、斩题或切换选项时，
/// 仅限当前卡片自身局部重建，彻底终结跨题全树重绘。
class QuestionPageItem extends StatefulWidget {
  final Question question;
  final UserQuestion userQuestion;
  final int index;
  final QuestionDetailController controller;

  const QuestionPageItem({
    super.key,
    required this.question,
    required this.userQuestion,
    required this.index,
    required this.controller,
  });

  @override
  State<QuestionPageItem> createState() => _QuestionPageItemState();
}

class _QuestionPageItemState extends State<QuestionPageItem> {
  /// 固定底部操作区 → 作答面板的提交请求（写入自信度即提交一次）
  final ValueNotifier<String?> _submitRequest = ValueNotifier<String?>(null);

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onControllerChanged);
    // 奇学模式：从 Core 只读恢复本题提交状态（会话态在离开页面后会丢）
    if (widget.controller.qixueModeActive) {
      // 版本口径必须与 QixueAnswerPanel 提交时一致（controller.qixueItemVersion）
      widget.controller.restoreQixueState(
        widget.question.id,
        itemVersion: widget.controller.qixueItemVersion,
      );
    }
  }

  @override
  void didUpdateWidget(QuestionPageItem oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onControllerChanged);
      widget.controller.addListener(_onControllerChanged);
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onControllerChanged);
    _submitRequest.dispose();
    super.dispose();
  }

  /// 奇学模式下的选择题：答题操作区固定在底部
  bool get _isQixueChoice =>
      widget.controller.qixueModeActive &&
      (widget.question.type == '1' || widget.question.type == '2');

  Future<void> _openTeaching() async {
    final eventId = widget.controller.qixueEventIdFor(widget.question.id);
    if (eventId.isEmpty) return;

    // 从题库只读解析学科名：复用已有重排序的学科相关性，不新增算法
    final hints = <String>[];
    final bankId = widget.controller.bankId;
    final subjectId = widget.controller.chapter.subjectId;
    if (bankId != null && bankId.isNotEmpty && subjectId.isNotEmpty) {
      try {
        final db = await QuestionBankDatabaseManager().openBank(bankId);
        final rows = await db.query(
          'Subject',
          columns: ['name'],
          where: 'id = ?',
          whereArgs: [subjectId],
          limit: 1,
        );
        if (rows.isNotEmpty) {
          final name = rows.first['name'] as String?;
          if (name != null && name.isNotEmpty) hints.add(name);
        }
      } catch (_) {
        // 学科名取不到时退化为无提示，不影响教学链路
      }
    }
    if (!mounted) return;

    await QixueTeachingSheet.show(
      context,
      question: widget.question,
      learnerId: widget.controller.qixueLearnerId,
      itemVersion: widget.controller.qixueItemVersion,
      eventId: eventId,
      rawResponse: widget.controller.qixueRawResponseFor(widget.question.id),
      subjectHints: hints,
    );
  }

  void _onControllerChanged() {
    if (mounted) setState(() {});
  }

  void _onStateChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final body = _buildBody(context);
    if (!_isQixueChoice) return body;
    return Column(
      children: [
        Expanded(child: body),
        QixueAnswerFooter(
          question: widget.question,
          controller: widget.controller,
          submitRequest: _submitRequest,
          onRequestTeaching: _openTeaching,
        ),
      ],
    );
  }

  Widget _buildBody(BuildContext context) {
    final mode = widget.controller.mode;
    final uq = widget.controller.userQuestions[widget.index];
    final q = widget.controller.questions[widget.index];
    final isCut = uq.isCut || uq.status == 3;
    final showCutContent = widget.controller.isCutContentRevealed(widget.index);

    // 斩题状态且未主动显示内容：100% 展示斩题占位并提供查看内容按钮
    if (isCut && !showCutContent) {
      return _buildCutView(context);
    }

    // 正常题目展示（包含已斩但用户主动点击“显示题目内容”时）
    Widget content;

    // 奇学门禁：未完成奇学提交前，禁止任何答案/解析暴露（含背题模式与已答题）
    if (widget.controller.shouldHideAnswerInQixue(q)) {
      return _buildUnansweredView(context);
    }

    // 背题模式：直接展示答案与解析
    if (mode == 3) {
      content = QuestionExplainView(
        question: q,
        userQuestion: uq,
        index: widget.index,
        controller: widget.controller,
        onStateChanged: _onStateChanged,
      );
    } else {
      switch (uq.status) {
        case 0: // 未作答
        case 4: // 测试模式 - 待提交
          content = _buildUnansweredView(context);
          break;
        case 1: // 正确
        case 2: // 错误
        case 3: // 历史已斩状态
          content = QuestionExplainView(
            question: q,
            userQuestion: uq,
            index: widget.index,
            controller: widget.controller,
            onStateChanged: _onStateChanged,
          );
          break;
        default:
          content = const Center(child: Text('未知的题目状态'));
      }
    }

    if (isCut && showCutContent) {
      return _buildRevealedView(context, content);
    }

    return content;
  }

  /// 构建已斩题目的占位卡片
  Widget _buildCutView(BuildContext context) {
    final theme = Theme.of(context);

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24.0),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              width: 72,
              height: 72,
              decoration: BoxDecoration(
                color: theme.colorScheme.errorContainer.withValues(alpha: 0.35),
                shape: BoxShape.circle,
              ),
              child: Icon(
                Icons.content_cut_rounded,
                size: 36,
                color: theme.colorScheme.error,
              ),
            ),
            const SizedBox(height: 16),
            Text(
              '该题目已斩',
              style: theme.textTheme.titleMedium?.copyWith(
                fontSize: 18,
                fontWeight: FontWeight.bold,
                color: theme.colorScheme.onSurface,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              '已在当前题库中标记为斩题',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 20),
            FilledButton.tonalIcon(
              style: FilledButton.styleFrom(
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
                padding: const EdgeInsets.symmetric(
                  horizontal: 18,
                  vertical: 11,
                ),
              ),
              icon: const Icon(Icons.visibility_outlined, size: 18),
              label: const Text('显示题目内容'),
              onPressed: () {
                widget.controller.toggleCutContentReveal(widget.index);
              },
            ),
          ],
        ),
      ),
    );
  }

  /// 临时查看已斩题目时的包裹层（带顶部轻量提示条，可收起）
  Widget _buildRevealedView(BuildContext context, Widget child) {
    final theme = Theme.of(context);

    return Column(
      children: [
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
          color: theme.colorScheme.errorContainer.withValues(alpha: 0.28),
          child: Row(
            children: [
              Icon(
                Icons.content_cut_rounded,
                size: 15,
                color: theme.colorScheme.error,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '该题目已斩',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.bold,
                    color: theme.colorScheme.error,
                  ),
                ),
              ),
              TextButton.icon(
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                ),
                icon: const Icon(Icons.visibility_off_outlined, size: 15),
                label: const Text('隐藏题目内容', style: TextStyle(fontSize: 12)),
                onPressed: () {
                  widget.controller.toggleCutContentReveal(widget.index);
                },
              ),
            ],
          ),
        ),
        Expanded(child: child),
      ],
    );
  }

  Widget _buildUnansweredView(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(16.0),
      child: ListView(
        controller: widget.controller.controllerFor(widget.index),
        shrinkWrap: true,
        physics: const ClampingScrollPhysics(),
        children: [
          ReadingContent(
            selectable: true,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                QuestionHeaderView(
                  question: widget.question,
                  index: widget.index,
                  totalCount: widget.controller.questions.length,
                ),
                const SizedBox(height: 12),
                QuestionOptionsView(
                  question: widget.question,
                  userQuestion: widget.userQuestion,
                  index: widget.index,
                  controller: widget.controller,
                  onStateChanged: _onStateChanged,
                  submitRequest: _isQixueChoice ? _submitRequest : null,
                  showInlineSubmit: !_isQixueChoice,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

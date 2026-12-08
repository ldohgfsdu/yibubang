// 奇学作答面板（G0.4）
//
// 只做 UI：展示自信度按钮、提交、失败提示与重试。
// 业务规则全部在 Rust Core（经 QixueAnswerFlow）。
//
// 门禁：
//   - 提交成功（allowFeedback=true）之前，不显示答案与解析
//   - Core 不可用 / 拒绝 / 冲突 / 持久化失败 → 阻断反馈，保留草稿可重试
import 'package:flutter/material.dart';

import '../../models/question.dart';
import '../../screens/question_detail/question_detail_controller.dart';
import 'qixue_answer_flow.dart';
import 'qixue_session.dart';

/// 自信度选择后的提交回调
typedef QixueSubmit = Future<SubmitOutcome> Function({
  required String response,
  required String confidence,
});

class QixueAnswerPanel extends StatefulWidget {
  const QixueAnswerPanel({
    super.key,
    required this.question,
    required this.learnerId,
    required this.onCommitted,
    this.enabled = true,
    this.initialResponse,
  });

  final Question question;
  final String learnerId;

  /// 提交成功后回调，用于刷新父组件状态（揭晓答案）
  final VoidCallback onCommitted;

  final bool enabled;

  /// 上次草稿（失败重试时恢复）
  final String? initialResponse;

  @override
  State<QixueAnswerPanel> createState() => _QixueAnswerPanelState();
}

class _QixueAnswerPanelState extends State<QixueAnswerPanel> {
  String _response = '';
  bool _busy = false;
  SubmitOutcome? _last;
  String? _errorText;

  @override
  void initState() {
    super.initState();
    _response = widget.initialResponse ?? '';
  }

  List<Map<String, dynamic>> get _opts =>
      QuestionDetailController.getOptionJson(widget.question)
          .cast<Map<String, dynamic>>();

  int get _optionCount => _opts.length;

  int get _answerIndex {
    final ans = (widget.question.answer ?? '').trim().toUpperCase();
    if (ans.isEmpty) return -1;
    final key = ans.substring(0, 1);
    for (var i = 0; i < _opts.length; i++) {
      if ((_opts[i]['key'] as String? ?? '').toUpperCase() == key) return i;
    }
    return -1;
  }

  /// 分组键：Question 模型无 subjectName 字段，用 chapterId 作为题级分组依据。
  /// Core 只用它做 scoresBySystem 分组统计，不参与判分。
  String _systemOf() {
    final cid = widget.question.chapterId;
    return (cid == null || cid.isEmpty) ? '未分类' : cid;
  }

  Future<void> _submit(String confidence) async {
    if (_busy || !widget.enabled) return;
    if (_response.isEmpty) {
      setState(() => _errorText = '请先选择答案');
      return;
    }

    final session = QixueSession.instance;
    final flow = await session.ensureReady();
    if (flow == null) {
      setState(() {
        _errorText = session.coreError ?? '奇学 Core 不可用';
        _last = null;
      });
      return;
    }

    setState(() {
      _busy = true;
      _errorText = null;
    });

    final q = widget.question;
    final outcome = await flow.submit(
      learnerId: widget.learnerId,
      itemId: q.id,
      itemVersion: '1',
      response: _response,
      questionKey: QuestionKeyDto(
        system: _systemOf(),
        optionCount: _optionCount,
        answerIndex: _answerIndex,
      ),
      confidence: confidence,
    );

    if (!mounted) return;
    setState(() {
      _busy = false;
      _last = outcome;
      if (!outcome.allowFeedback) {
        _errorText = outcome.message ?? '提交失败';
        // 保留草稿供重试
        final d = outcome.draft;
        if (d != null && d['response'] is String) {
          _response = d['response'] as String;
        }
      }
    });

    if (outcome.allowFeedback) {
      widget.onCommitted();
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final opts = _opts;
    final committed = _last?.allowFeedback == true;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // 选项（未提交前仅本地选择，不揭晓答案）
        for (var i = 0; i < opts.length; i++)
          RadioListTile<String>(
            value: (opts[i]['key'] as String? ?? '').toUpperCase(),
            // ignore: deprecated_member_use
            groupValue: _response,
            // ignore: deprecated_member_use
            onChanged: committed
                ? null
                : (v) {
                    if (v == null) return;
                    setState(() => _response = v);
                  },
            title: Text('${opts[i]['key']}. ${opts[i]['title']}'),
          ),

        const SizedBox(height: 8),

        // 提交区：未提交时显示三档自信度 + 直接提交
        if (!committed)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton(
                  onPressed: _busy ? null : () => _submit(Confidence.certain),
                  child: const Text('确定'),
                ),
                OutlinedButton(
                  onPressed: _busy ? null : () => _submit(Confidence.uncertain),
                  child: const Text('模糊'),
                ),
                OutlinedButton(
                  onPressed: _busy ? null : () => _submit(Confidence.guess),
                  child: const Text('蒙的'),
                ),
                TextButton(
                  onPressed: _busy ? null : () => _submit(Confidence.unknown),
                  child: const Text('直接提交'),
                ),
                if (_busy)
                  const Padding(
                    padding: EdgeInsets.only(left: 8),
                    child: SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  ),
              ],
            ),
          ),

        // 失败提示（阻断反馈）
        if (_errorText != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
            child: Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: scheme.errorContainer,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Row(
                children: [
                  Icon(Icons.error_outline, color: scheme.onErrorContainer),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _errorText!,
                      style: TextStyle(color: scheme.onErrorContainer),
                    ),
                  ),
                  if (!committed)
                    TextButton(
                      onPressed: _busy ? null : () => _submit(Confidence.unknown),
                      child: const Text('重试'),
                    ),
                ],
              ),
            ),
          ),

        // 提交成功：展示本次结果与任务
        if (committed)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
            child: Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _last!.correct == true ? '本题判定：正确' : '本题判定：错误',
                    style: theme.textTheme.titleSmall?.copyWith(
                      color: _last!.correct == true
                          ? scheme.primary
                          : scheme.error,
                    ),
                  ),
                  if (_last!.dueAtMs != null) ...[
                    const SizedBox(height: 4),
                    Text(
                      '已生成 24 小时原题复测任务'
                      '（${_last!.reviewReason ?? 'WRONG'}）',
                      style: theme.textTheme.bodySmall,
                    ),
                  ],
                  if (_last!.status == 'duplicate') ...[
                    const SizedBox(height: 4),
                    Text(
                      '重复提交，已恢复原始反馈',
                      style: theme.textTheme.bodySmall,
                    ),
                  ],
                ],
              ),
            ),
          ),
      ],
    );
  }
}

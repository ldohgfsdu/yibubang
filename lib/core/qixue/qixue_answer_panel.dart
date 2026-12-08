// 奇学作答面板（G0.4）
//
// 只做 UI：选项交互、自信度、提交、失败提示与重试。
// 业务规则全部在 Rust Core（经 QixueAnswerFlow）。
//
// 关键约束：
//   1 单选/多选严格区分，答案编码与 Core 的 grade() 一致（单选 "1"，多选 "13" 升序拼接）
//   2 提交开始前冻结草稿；提交期间禁止改答与重复点击
//   3 失败重试复用同一 eventId + response + confidence + occurredAtMs
//   4 allowFeedback=false 时不回调 onCommitted，答案与解析不显示
import 'package:flutter/material.dart';

import '../../models/question.dart';
import '../../screens/question_detail/question_detail_controller.dart';
import 'qixue_answer_flow.dart';
import 'qixue_session.dart';

class QixueAnswerPanel extends StatefulWidget {
  const QixueAnswerPanel({
    super.key,
    required this.question,
    required this.learnerId,
    required this.itemVersion,
    required this.onCommitted,
    this.taskId = 'practice',
    this.enabled = true,
  });

  final Question question;
  final String learnerId;
  final String itemVersion;

  /// 提交成功（已持久化）后回调，参数为权威结果与原始选择
  final void Function(SubmitOutcome outcome, String rawResponse) onCommitted;

  /// `practice` 或 `review:v1:<triggerId>`
  final String taskId;

  final bool enabled;

  @override
  State<QixueAnswerPanel> createState() => _QixueAnswerPanelState();
}

/// 一次提交的完整草稿（提交开始即冻结）
class _Draft {
  _Draft({
    required this.eventId,
    required this.response,
    required this.occurredAtMs,
    required this.learnerId,
    required this.itemVersion,
    required this.taskId,
    required this.sandbox,
  });

  final String eventId;
  final String response;
  final int occurredAtMs;
  final String learnerId;
  final String itemVersion;
  final String taskId;
  final bool sandbox;
}

class _QixueAnswerPanelState extends State<QixueAnswerPanel> {
  /// 当前选择（多选为 Set，单选为单值集合）
  final Set<String> _selected = {};
  bool _busy = false;
  SubmitOutcome? _last;
  String? _errorText;
  _Draft? _frozen; // 提交中/失败重试时复用

  bool get _isMulti => widget.question.type == '2';
  bool get _committed => _last?.allowFeedback == true;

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

  /// 分组键：Question 无 subjectName，用 chapterId
  String get _systemKey {
    final cid = widget.question.chapterId;
    return (cid == null || cid.isEmpty) ? '未分类' : cid;
  }

  /// 答案编码：与 Core QuestionKey.grade 对齐
  ///   - 单选：单个选项 key（"1"）
  ///   - 多选：按 key 升序拼接（"13"）
  String get _encodedResponse {
    final keys = _selected.toList()..sort();
    return keys.join();
  }

  void _toggle(String key) {
    if (_busy || _committed) return;
    setState(() {
      if (_isMulti) {
        if (_selected.contains(key)) {
          _selected.remove(key);
        } else {
          _selected.add(key);
        }
      } else {
        _selected
          ..clear()
          ..add(key);
      }
      _errorText = null;
    });
  }

  /// 首次提交前冻结草稿；重试时复用同一草稿
  _Draft _freezeDraft(String confidence) {
    final existing = _frozen;
    if (existing != null) return existing;
    final at = DateTime.now().millisecondsSinceEpoch;
    final d = _Draft(
      eventId: 'qx-${widget.learnerId}-${widget.question.id}-$at',
      response: _encodedResponse,
      occurredAtMs: at,
      learnerId: widget.learnerId,
      itemVersion: widget.itemVersion,
      taskId: widget.taskId,
      sandbox: true,
    );
    _frozen = d;
    return d;
  }

  Future<void> _submit(String confidence) async {
    if (_busy || !widget.enabled) return;
    if (_selected.isEmpty) {
      setState(() => _errorText = _isMulti ? '请至少选择一项' : '请先选择答案');
      return;
    }

    // 冻结草稿（重试复用）
    final draft = _freezeDraft(confidence);

    final session = QixueSession.instance;
    final flow = await session.ensureReady();
    if (flow == null) {
      setState(() {
        _errorText = session.coreError ?? '奇学 Core 不可用，草稿已保留，可重试';
      });
      return;
    }

    setState(() {
      _busy = true;
      _errorText = null;
    });

    final outcome = await flow.submit(
      learnerId: draft.learnerId,
      itemId: widget.question.id,
      itemVersion: draft.itemVersion,
      response: draft.response,
      questionKey: QuestionKeyDto(
        system: _systemKey,
        optionCount: _optionCount,
        answerIndex: _answerIndex,
      ),
      confidence: confidence,
      taskId: draft.taskId,
      occurredAtMs: draft.occurredAtMs,
      sandbox: draft.sandbox,
      eventId: draft.eventId,
    );

    if (!mounted) return;
    setState(() {
      _busy = false;
      _last = outcome;
      if (!outcome.allowFeedback) {
        _errorText = outcome.message ?? '提交失败，草稿已保留，可重试';
      } else {
        _errorText = null;
        _frozen = null; // 成功后可开始新一次作答
      }
    });

    if (outcome.allowFeedback) {
      // 把已持久化的权威结果与原始选择一并交给上层，不在上层重复判分
      widget.onCommitted(outcome, draft.response);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final opts = _opts;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // ---- 选项：单选 Radio / 多选 Checkbox ----
        for (final o in opts)
          Builder(builder: (ctx) {
            final key = (o['key'] as String? ?? '').toUpperCase();
            final title = Text('$key. ${o['title'] ?? ''}');
            if (_isMulti) {
              return CheckboxListTile(
                value: _selected.contains(key),
                onChanged: _committed ? null : (_) => _toggle(key),
                title: title,
                controlAffinity: ListTileControlAffinity.leading,
              );
            }
            return RadioListTile<String>(
              value: key,
              // ignore: deprecated_member_use
              groupValue: _selected.isEmpty ? null : _selected.first,
              // ignore: deprecated_member_use
              onChanged: _committed ? null : (v) => _toggle(v ?? ''),
              title: title,
            );
          }),

        const SizedBox(height: 8),

        // ---- 提交区 ----
        if (!_committed)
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

        // ---- 失败提示 ----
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
                  if (!_committed)
                    TextButton(
                      onPressed: _busy ? null : () => _submit(Confidence.unknown),
                      child: const Text('重试'),
                    ),
                ],
              ),
            ),
          ),

        // ---- 提交成功摘要 ----
        if (_committed)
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
                      color:
                          _last!.correct == true ? scheme.primary : scheme.error,
                    ),
                  ),
                  if (_last!.dueAtMs != null) ...[
                    const SizedBox(height: 4),
                    Text(
                      '已生成 24 小时原题复测任务（${_last!.reviewReason ?? 'WRONG'}）',
                      style: theme.textTheme.bodySmall,
                    ),
                  ],
                  if (_last!.status == 'duplicate') ...[
                    const SizedBox(height: 4),
                    Text('重复提交，已恢复原始反馈',
                        style: theme.textTheme.bodySmall),
                  ],
                ],
              ),
            ),
          ),
      ],
    );
  }
}

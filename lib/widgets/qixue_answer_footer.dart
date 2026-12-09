// 奇学固定底部答题操作区
//
// 位置：题目页内容区下方固定（与考试模式底部提交栏同级），不随内容滚动。
//
// 行为：
//   未提交  四个等权重自信度按钮（等宽、无默认选中），点击即提交
//   已提交  「AI 讲解」入口（用户主动触发，不自动消耗模型额度）
//
// 约束：
//   1 不修改 Core、不改判分与调度：提交仍由 QixueAnswerPanel 经 QixueAnswerFlow 完成
//   2 讲解与闭卷回忆都不写权威事件
//   3 复用现有组件，不新增依赖
import 'package:flutter/material.dart';

import '../core/qixue/qixue_answer_flow.dart';
import '../models/question.dart';
import '../screens/question_detail/question_detail_controller.dart';

class QixueAnswerFooter extends StatelessWidget {
  const QixueAnswerFooter({
    super.key,
    required this.question,
    required this.controller,
    required this.submitRequest,
    required this.onRequestTeaching,
    this.enabled = true,
  });

  final Question question;
  final QuestionDetailController controller;
  final ValueNotifier<String?> submitRequest;

  /// 用户主动点击「AI 讲解」
  final VoidCallback onRequestTeaching;
  final bool enabled;

  static const List<(String, String)> _confidenceButtons = [
    (Confidence.certain, '确定'),
    (Confidence.uncertain, '模糊'),
    (Confidence.guess, '蒙的'),
    (Confidence.unknown, '不确定'),
  ];

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final committed = controller.isQixueCommitted(question.id);
        return Material(
          color: scheme.surface,
          elevation: 3,
          child: SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
              child: committed
                  ? _buildAfterCommit(context, scheme)
                  : _buildSubmitRow(context),
            ),
          ),
        );
      },
    );
  }

  Widget _buildSubmitRow(BuildContext context) {
    return Row(
      children: [
        for (final entry in _confidenceButtons)
          Expanded(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: OutlinedButton(
                onPressed: enabled ? () => submitRequest.value = entry.$1 : null,
                child: Text(entry.$2),
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildAfterCommit(BuildContext context, ColorScheme scheme) {
    return Row(
      children: [
        Expanded(
          child: OutlinedButton.icon(
            onPressed: onRequestTeaching,
            icon: const Icon(Icons.school_outlined, size: 18),
            label: const Text('AI 讲解'),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: OutlinedButton.icon(
            onPressed: onRequestTeaching,
            icon: const Icon(Icons.psychology_outlined, size: 18),
            label: const Text('闭卷回忆'),
          ),
        ),
      ],
    );
  }
}

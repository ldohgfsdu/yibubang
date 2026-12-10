import 'package:flutter/material.dart';

import '../common/adaptive_route.dart';
import '../common/app_shapes.dart';
import '../common/platform_adaptive.dart';
import '../models/daily_review_session.dart';
import '../repositories/question_search_repository.dart';
import '../repositories/spaced_review_repository.dart';
import '../core/qixue/qixue_session.dart';
import '../core/qixue/qixue_task_repository.dart';
import '../services/daily_review_service.dart';
import 'daily_review_page.dart';
import '../widgets/daily_retention_analytics_dialog.dart';
import '../widgets/daily_review_card.dart';
import '../widgets/daily_review_plan_dialog.dart';
import '../widgets/flashcard_deck_dialog.dart';
import 'my_notes_page.dart';
import 'user_questions_list_page.dart';

/// 独立的“每日复习计划”导航页（新 Tab）
class DailyPlanPage extends StatefulWidget {
  final DailyReviewService? service;
  final SpacedReviewRepository? repository;

  const DailyPlanPage({
    super.key,
    this.service,
    this.repository,
  });

  @override
  State<DailyPlanPage> createState() => _DailyPlanPageState();
}

class _DailyPlanPageState extends State<DailyPlanPage> with WidgetsBindingObserver {
  late final DailyReviewService _service;
  late final SpacedReviewRepository _repo;

  bool _loading = true;
  DailyReviewSummary? _summary;
  /// WP4：奇学模式下用于展示覆盖率/口径/预算/题库目标的概览（到期数仍取 qixue.db）
  DailyReviewSummary? _wp4Summary;

  /// 奇学模式（G0.4）：到期数量必须来自 qixue.db，与复习队列同源
  bool _qixueMode = false;
  int _qixueDueCount = 0;
  int _qixueTotalTasks = 0;
  Map<String, int> _forecast = {};
  String _lastLoadedDay = '';
  /// WP4-5 复习负载预测窗口：7 / 14 / 30 天
  int _forecastDays = 7;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _service = widget.service ?? DailyReviewService();
    _repo = widget.repository ?? SpacedReviewRepository();
    _lastLoadedDay = _currentDayString();
    _loadData();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      final todayStr = _currentDayString();
      if (todayStr != _lastLoadedDay || !_loading) {
        _lastLoadedDay = todayStr;
        _loadData();
      }
    }
  }

  String _currentDayString() {
    final now = DateTime.now();
    return '${now.year}-${now.month}-${now.day}';
  }

  Future<void> _loadData() async {
    setState(() => _loading = true);
    try {
      // ---- 奇学模式：到期数量与复习队列同源（均来自 qixue.db）----
      _qixueMode = await QixueSession.instance.isSelected();
      if (_qixueMode) {
        final flow = await QixueSession.instance.ensureReady();
        if (flow != null) {
          final repo = QixueTaskRepository(flow.store);
          final due = await repo.dueTasks('local');
          final all = await repo.tasksOf('local');
          final forecast = await repo.dueForecast('local', days: 30);
          // WP4：额外读一份概览用于展示完成/待办、覆盖率、口径、预算与目标；
          // 到期数仍以 qixue.db 为准，不让两个任务源混用。
          DailyReviewSummary? wp4;
          try {
            wp4 = await _service.getTodaySummary();
          } catch (_) {}
          if (mounted) {
            setState(() {
              _qixueDueCount = due.length;
              _qixueTotalTasks = all.length;
              _summary = null; // 不复用旧引擎摘要，避免两个任务源
              _wp4Summary = wp4;
              _forecast = forecast;
              _loading = false;
            });
          }
          return;
        }
        // Core 不可用：明确报错，不回退旧引擎
        if (mounted) {
          setState(() {
            _qixueDueCount = 0;
            _qixueTotalTasks = 0;
            _summary = null;
            _forecast = const {};
            _loading = false;
          });
        }
        return;
      }

      final summary = await _service.getTodaySummary();
      final forecast = await _repo.getDueForecast(days: 30);
      if (mounted) {
        setState(() {
          _summary = summary;
          _forecast = forecast;
          _loading = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  /// 奇学任务卡：到期数量来自 qixue.db，与复习队列同源
  Widget _buildQixuePlanCard(
    BuildContext context,
    ThemeData theme,
    ColorScheme scheme,
  ) {
    final hasDue = _qixueDueCount > 0;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      child: Card(
        elevation: 0,
        color: scheme.surfaceContainerHighest,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
        ),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.psychology_alt_rounded, color: scheme.primary),
                  const SizedBox(width: 8),
                  Text(
                    '奇学复习',
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Text(
                hasDue
                    ? '到期复测 $_qixueDueCount 题'
                    : '暂无到期复测任务',
                style: theme.textTheme.bodyMedium,
              ),
              const SizedBox(height: 4),
              Text(
                '任务总数 $_qixueTotalTasks · 由奇学 Core 调度',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
              // WP4-6/7 今日完成/待办、逾期、当前题库与学习目标
              if (_wp4Summary != null) ...[
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    _buildInlineStat(
                      '今日已完成',
                      '${_wp4Summary!.completedNewToday + _wp4Summary!.completedReviewToday}',
                      scheme.primary,
                    ),
                    _buildInlineStat(
                      '今日待完成',
                      '${_wp4Summary!.remainingNewCount + _wp4Summary!.remainingDueCount}',
                      scheme.tertiary,
                    ),
                    _buildInlineStat(
                      '逾期复习',
                      '${_wp4Summary!.overdueCount}',
                      _wp4Summary!.overdueCount > 0
                          ? scheme.error
                          : scheme.onSurfaceVariant,
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  '当前题库：${_wp4Summary!.currentBankLabel.isEmpty ? '默认' : _wp4Summary!.currentBankLabel}',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                Text(
                  '学习目标：${_wp4Summary!.learningGoalLabel.isEmpty ? '未设置' : _wp4Summary!.learningGoalLabel}',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                Builder(builder: (_) {
                  final alloc = _wp4Summary!.budgetAllocation;
                  final b = _wp4Summary!.timeBudget;
                  return Text(
                    alloc == null
                        ? '时间预算 新${b.newMinutes}/复${b.reviewMinutes}/综${b.comprehensiveMinutes} 分钟'
                        : '时间预算(调整后) 新${alloc.newUnits}/复${alloc.reviewUnits}/综${alloc.comprehensiveUnits} 分钟'
                            '${alloc.releasedReviewToNew ? ' · 复习预算已释放给新题' : ''}'
                            '${alloc.backlogBoosted ? ' · 积压提升复习优先级' : ''}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  );
                }),
                // WP4-9/10/11 覆盖率与独立口径
                if (_wp4Summary!.coverage != null)
                  Text(
                    '题库覆盖 ${(_wp4Summary!.coverage!.coverageRate * 100).toStringAsFixed(0)}%'
                    ' · 合格 ${_wp4Summary!.coverage!.qualified}'
                    ' · 存疑 ${_wp4Summary!.coverage!.doubtful}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                if (_wp4Summary!.accuracy != null)
                  Text(
                    '首做正确率 ${(_wp4Summary!.accuracy!.firstAttemptAccuracy * 100).toStringAsFixed(0)}%'
                    ' · 复测 ${(_wp4Summary!.accuracy!.retestAccuracy * 100).toStringAsFixed(0)}%'
                    ' · 蒙对 ${_wp4Summary!.accuracy!.guessCount}'
                    ' · 模糊 ${_wp4Summary!.accuracy!.uncertainCount}'
                    ' · 高自信错 ${_wp4Summary!.accuracy!.highConfidenceErrorCount}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
              ],
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: _adjustTimeBudget,
                  icon: const Icon(Icons.tune_rounded, size: 16),
                  label: const Text('调整预算'),
                ),
              ),
              const SizedBox(height: 12),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: hasDue ? _startQixueSession : null,
                  icon: const Icon(Icons.play_arrow_rounded),
                  label: Text(hasDue ? '开始奇学复测' : '暂无任务'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 打开复习页（奇学模式走同一入口，队列由 qixue.db 提供）
  Future<void> _startQixueSession() async {
    await Navigator.push<bool>(
      context,
      adaptivePageRoute(builder: (_) => const DailyReviewPage()),
    );
    await _loadData();
  }

  Future<void> _openPlanSettings() async {
    final updated = await DailyReviewPlanDialog.show(context);
    if (updated != null) {
      _loadData();
    }
  }

  /// WP4：调整每日时间预算。仅改主预算，复测/综合沿用 policy 默认 35/20。
  Future<void> _adjustTimeBudget() async {
    final current = await _service.loadTimeBudget();
    if (!mounted) return;
    var selected = current.newMinutes;
    final minutes = await showDialog<int>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('调整每日时间预算'),
        content: StatefulBuilder(
          builder: (context, update) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('每日新题分钟数（复测 35 / 综合 20 保持默认）'),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                children: [15, 30, 45, 60, 90]
                    .map(
                      (m) => ChoiceChip(
                        label: Text('$m 分钟'),
                        selected: selected == m,
                        onSelected: (_) => update(() => selected = m),
                      ),
                    )
                    .toList(),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(selected),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (minutes == null) return;
    await _service.saveTimeBudget(current.copyWith(newMinutes: minutes));
    if (mounted) await _loadData();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    // 设置页切换引擎后本页不会重建：这里按 session 缓存对齐一次。
    // selectedSync 为 null 表示尚未预热，此时不动，避免误判。
    final liveEngine = QixueSession.instance.selectedSync;
    if (liveEngine != null && liveEngine != _qixueMode && !_loading) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_loading) _loadData();
      });
    }

    return Scaffold(
      appBar: AppBar(
        title: const Text('每日复习计划'),
        actions: [
          IconButton(
            tooltip: '记忆量化与遗忘曲线统计',
            icon: const Icon(Icons.insights_rounded),
            onPressed: () => DailyRetentionAnalyticsDialog.show(context, service: _service),
          ),
        ],
      ),
      body: _loading && _summary == null
          ? const Center(child: CircularProgressIndicator())
          : RefreshIndicator(
              onRefresh: _loadData,
              child: ListView(
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.only(bottom: 32),
                children: [
                  // 1. 顶部打卡核心操作卡片
                  if (_qixueMode)
                    _buildQixuePlanCard(context, theme, scheme)
                  else
                    DailyReviewCard(
                      service: _service,
                      onSessionCompleted: _loadData,
                    ),

                  // 2. 抽题来源与覆盖范围摘要条
                  if (_summary != null)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: _buildScopeSummaryCard(context, _summary!, theme, scheme),
                    ),

                  const SizedBox(height: 16),

                  // 3. 卡片库沉淀分布（Anki 浓缩知识库视角）
                  if (_summary != null)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: _buildPoolInsightsCard(context, _summary!, theme, scheme),
                    ),

                  const SizedBox(height: 16),

                  // 4. 未来 7 天到期预测
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: _buildForecastCard(context, theme, scheme),
                  ),
                ],
              ),
            ),
    );
  }

  /// 抽题来源与覆盖范围说明条
  Widget _buildScopeSummaryCard(
    BuildContext context,
    DailyReviewSummary summary,
    ThemeData theme,
    ColorScheme scheme,
  ) {
    final sources = summary.sourceTypes;
    final sourceLabels = <String>[];
    if (sources.contains('wrong')) sourceLabels.add('错题');
    if (sources.contains('collected')) sourceLabels.add('收藏');
    if (sources.contains('note')) sourceLabels.add('笔记');
    if (sources.contains('flashcard')) sourceLabels.add('闪卡');
    if (sources.contains('all')) sourceLabels.add('包含新题');

    final subjectCount = summary.coveredSubjects.length;

    return InkWell(
      onTap: _openPlanSettings,
      borderRadius: BorderRadius.circular(AppShapes.medium),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHighest.withValues(alpha: 0.35),
          borderRadius: BorderRadius.circular(AppShapes.medium),
          border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.3)),
        ),
        child: Row(
          children: [
            Icon(Icons.tune_rounded, size: 16, color: scheme.primary),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                '抽题范围: ${sourceLabels.isEmpty ? "未限制" : sourceLabels.join(" · ")} | 覆盖 ${subjectCount == 0 ? "全部课程" : "$subjectCount 门课程"}',
                style: theme.textTheme.bodySmall?.copyWith(
                  fontWeight: FontWeight.w600,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
            const Icon(Icons.chevron_right, size: 18, color: Colors.grey),
          ],
        ),
      ),
    );
  }

  /// 知识库卡片池统计
  Widget _buildPoolInsightsCard(
    BuildContext context,
    DailyReviewSummary summary,
    ThemeData theme,
    ColorScheme scheme,
  ) {
    return Card(
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppShapes.large),
        side: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.3)),
      ),
      color: scheme.surfaceContainerLow,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.layers_outlined, size: 18, color: scheme.primary),
                const SizedBox(width: 8),
                Text(
                  '卡片池',
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.bold,
                    color: scheme.onSurface,
                  ),
                ),
                const Spacer(),
                TextButton.icon(
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    foregroundColor: scheme.primary,
                  ),
                  icon: const Icon(Icons.style_rounded, size: 16),
                  label: const Text('闪卡卡包'),
                  onPressed: () => _openFlashcardDeck(context),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                _buildStatPill(
                  '错题攻克',
                  '${summary.poolWrongCount}',
                  Colors.red.shade700,
                  scheme,
                  onTap: () => _openUserQuestions(
                    context,
                    UserQuestionsType.mistake,
                    poolType: 'wrong',
                  ),
                ),
                const SizedBox(width: 6),
                _buildStatPill(
                  '星标收藏',
                  '${summary.poolCollectedCount}',
                  Colors.amber.shade800,
                  scheme,
                  onTap: () => _openUserQuestions(
                    context,
                    UserQuestionsType.collection,
                    poolType: 'collected',
                  ),
                ),
                const SizedBox(width: 6),
                _buildStatPill(
                  '速记笔记',
                  '${summary.poolNoteCount}',
                  Colors.blue.shade700,
                  scheme,
                  onTap: () => _openMyNotes(context),
                ),
                const SizedBox(width: 6),
                _buildStatPill(
                  '自制闪卡',
                  '${summary.poolFlashcardCount}',
                  Colors.purple.shade700,
                  scheme,
                  onTap: () => _openFlashcardDeck(context),
                ),
                const SizedBox(width: 6),
                _buildStatPill(
                  '熟练斩题',
                  '${summary.poolMasteredCount}',
                  Colors.teal.shade700,
                  scheme,
                  onTap: () => _openUserQuestions(
                    context,
                    UserQuestionsType.cut,
                    poolType: 'mastered',
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// WP4：紧凑的行内统计标签（复用现有配色，不新增大组件）
  Widget _buildInlineStat(String label, String value, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(AppShapes.medium),
        border: Border.all(color: color.withValues(alpha: 0.2)),
      ),
      child: Text(
        '$label $value',
        style: TextStyle(fontSize: 12, color: color),
      ),
    );
  }

  Widget _buildStatPill(
    String label,
    String value,
    Color color,
    ColorScheme scheme, {
    VoidCallback? onTap,
  }) {
    final pill = Container(
      padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(AppShapes.medium),
        border: Border.all(color: color.withValues(alpha: 0.2)),
      ),
      child: Column(
        children: [
          Text(
            value,
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.bold,
              color: color,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            label,
            style: TextStyle(fontSize: 11, color: Colors.grey[600]),
            textAlign: TextAlign.center,
          ),
        ],
      ),
    );

    if (onTap != null) {
      return Expanded(
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(AppShapes.medium),
          child: pill,
        ),
      );
    }
    return Expanded(child: pill);
  }

  Future<void> _openFlashcardDeck(BuildContext context) async {
    final modified = await FlashcardDeckDialog.show(context);
    if (modified == true && mounted) {
      _loadData();
    }
  }

  Future<void> _openUserQuestions(
    BuildContext context,
    UserQuestionsType type, {
    required String poolType,
  }) async {
    final ids = await _service.getScopedPoolQuestionIds(poolType);
    if (!mounted) return;
    final subjects = _summary?.coveredSubjects ?? [];
    final scopeDesc = subjects.isNotEmpty
        ? '每日计划 (${subjects.join(" · ")})'
        : '每日计划范围';
    await pushAdaptiveModalPage(
      this.context,
      builder: (_) => UserQuestionsListPage(
        type: type,
        scopedQuestionIds: ids,
        scopeTitle: scopeDesc,
      ),
    );
    if (mounted) {
      _loadData();
    }
  }

  Future<void> _openMyNotes(BuildContext context) async {
    final ids = await _service.getScopedPoolQuestionIds('note');
    if (!mounted) return;
    final subjects = _summary?.coveredSubjects ?? [];
    final scopeDesc = subjects.isNotEmpty
        ? '每日计划 (${subjects.join(" · ")})'
        : '每日计划范围';
    await pushAdaptiveModalPage(
      this.context,
      builder: (_) => MyNotesPage(
        scopedQuestionIds: ids,
        scopeTitle: scopeDesc,
      ),
    );
    if (mounted) {
      _loadData();
    }
  }

  /// 未来 7 天到期复习量预测
  Widget _buildForecastCard(
    BuildContext context,
    ThemeData theme,
    ColorScheme scheme,
  ) {
    final now = DateTime.now();
    final weekdays = ['一', '二', '三', '四', '五', '六', '日'];

    return Card(
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppShapes.large),
        side: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.3)),
      ),
      color: scheme.surfaceContainerLow,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.calendar_today_rounded, size: 16, color: scheme.primary),
                const SizedBox(width: 8),
                Text(
                  '未来 $_forecastDays 天到期预测',
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.bold,
                    color: scheme.onSurface,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            // WP4-5 7/14/30 天窗口切换
            Row(
              children: [7, 14, 30].map((days) {
                final selected = days == _forecastDays;
                return Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: ChoiceChip(
                    label: Text('$days 天'),
                    selected: selected,
                    onSelected: (_) {
                      if (days != _forecastDays) {
                        setState(() => _forecastDays = days);
                      }
                    },
                  ),
                );
              }).toList(),
            ),
            const SizedBox(height: 14),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceAround,
              children: List.generate(_forecastDays, (i) {
                final day = now.add(Duration(days: i));
                final dayKey = '${day.year.toString().padLeft(4, '0')}-'
                    '${day.month.toString().padLeft(2, '0')}-'
                    '${day.day.toString().padLeft(2, '0')}';
                final count = _forecast[dayKey] ?? 0;
                final isToday = i == 0;

                return Column(
                  children: [
                    Text(
                      isToday ? '今天' : '周${weekdays[day.weekday - 1]}',
                      style: TextStyle(
                        fontSize: 12,
                        color: isToday ? scheme.primary : Colors.grey[600],
                        fontWeight: isToday ? FontWeight.bold : FontWeight.normal,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Container(
                      width: 34,
                      height: 34,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: count > 0
                            ? (isToday
                                ? scheme.primaryContainer
                                : scheme.surfaceContainerHighest)
                            : Colors.transparent,
                        shape: BoxShape.circle,
                        border: isToday
                            ? Border.all(color: scheme.primary, width: 1.5)
                            : null,
                      ),
                      child: Text(
                        '$count',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: count > 0 ? FontWeight.bold : FontWeight.normal,
                          color: count > 0
                              ? (isToday ? scheme.primary : scheme.onSurface)
                              : Colors.grey.shade400,
                        ),
                      ),
                    ),
                  ],
                );
              }),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

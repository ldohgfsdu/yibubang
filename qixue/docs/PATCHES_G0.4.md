# PATCHES — G0.4 对上游文件的修改登记

基准：上游 `a28e45fa31e407ae511f4f5a70f622ed037d92c7`（医不帮 v2.2.6+216）
奇学分支：`main`
记录规则：每处上游文件改动必须能单独 revert，并说明为何不能走扩展点。

统计口径：`git diff --numstat a28e45f..HEAD -- lib/ test/`
总量：22 文件，+3421 / -9

---

## 分类总览

| 类别 | 文件数 | 说明 |
|---|---|---|
| **必须新增** | 8（lib）+ 6（test） | 新增文件，不影响上游行为 |
| **局部扩展** | 8 | 在既有文件内新增最小分支/枚举值/方法 |
| **直接复用** | — | 未改动，仅调用 |

---

## 一、必须新增 · 运行时代码（`lib/core/qixue/`，8 个）

| 文件 | +行 | 作用 | 为何不能复用 |
|---|---|---|---|
| `qixue_bridge.dart` | 180 | Dart ↔ Rust C ABI（`qx_abi_version` / `qx_attempt_submit` / `qx_project` / `qx_free`），JSON 进出，`_call` 带 try/finally 释放 | 上游无 FFI 业务桥接层 |
| `qixue_store.dart` | 178 | 独立 `qixue.db`（schema v2），四元组主键 `(learner_id, item_id, item_version, sandbox)`，v1→v2 迁移只重建投影表 | 上游 `user_data.sqlite` 表结构无法承载「权威事件 + 投影」双写 |
| `qixue_answer_flow.dart` | 512 | 唯一事务协调点：事务内最终幂等裁决（比较完整字段）、按 scope 过滤事件、用 `evaluated` 取本次判分、verdict 六项校验、`_AbortTx` 区分 conflict / duplicate_without_record | 上游 `DailyReviewService` 走 SM-2/FSRS，语义不兼容 |
| `qixue_draft.dart` | 75 | 统一草稿：`eventId` / `response` / `confidence` / `occurredAtMs` 冻结后不可变 | 上游无「同题未提交前冻结答案」的概念 |
| `qixue_answer_codec.dart` | 77 | 统一编解码：字母 key → 索引串（`ACD` → `023`）、反向 decode、`answerIndices`、`isValidEncoded` | 无既有编码层；历史上因拼原始 key 导致 Core 判分全挂 |
| `qixue_session.dart` | 74 | 引擎选择与会话单例；Core 不可用时不降级 | 上游无「按设置切换引擎」的会话层 |
| `qixue_answer_panel.dart` | 313 | 奇学作答 UI（自信度四档 + 提交门禁 + 提交后反馈） | 上游选项组件在选中瞬间即揭晓答案，无法满足「提交成功后才反馈」 |
| `qixue_task_repository.dart` | 92 | 只读查 `qixue.db` 到期任务与任务总量 | 上游 `SpacedReviewRepository` 读的是 SM-2/FSRS 表 |

## 二、必须新增 · 测试（`test/`，6 个）

| 文件 | +行 | 覆盖面 |
|---|---|---|
| `qixue_test_env.dart` | 86 | 每用例独立临时库 + `addTearDown`（修复共享 `inMemoryDatabasePath` 导致的 20 项污染） |
| `qixue_fake_core.dart` | 124 | Fake Core：可配置 `answerIndex`，模拟 committed / duplicate / conflict |
| `qixue_answer_flow_test.dart` | 276 | T1–T8 + T5b（fake 组）、R1–R3（real 组，无 `.so` 时 skip） |
| `qixue_answer_flow_extra_test.dart` | 394 | T9–T25（幂等、冲突、scope 隔离、版本隔离、事务回滚） |
| `qixue_migration_test.dart` | 214 | M1 / M2（schema v1→v2 迁移、投影表重建、事件表保留） |
| `qixue_codec_contract_test.dart` | 188 | **跨语言编码契约**：C1–C9（Dart 编码）、R1–R7（真实 Core 判分，CI 无 `.so` 时 skip）、F1–F2（fake 流程） |

---

## 三、局部扩展（8 个上游文件，逐条可 revert）

### P-001 · `lib/services/spaced_repetition_engine.dart` — +20 / -1

| 项 | 内容 |
|---|---|
| 改动 | 枚举 `SpacedAlgorithmType` 增加 `qixue`；`label` / `description` / `fromString` 各加一支；`evaluateRating` 入口加奇学短路 |
| 理由 | 设置项「记忆复习调度算法」直接复用该枚举，不另建引擎注册表 |
| 回滚 | 删除 `qixue` 枚举值与三处 match 分支、`evaluateRating` 的短路 |
| 安全性 | 奇学模式下 `evaluateRating` 直接返回原 item，不产生 SM-2/FSRS 派生值 |

```dart
// 关键：奇学不进本引擎的判定路径
if (algorithmType == SpacedAlgorithmType.qixue) {
  return item;
}
```

### P-002 · `lib/screens/settings_page.dart` — +20 / -3

| 项 | 内容 |
|---|---|
| 改动 | ① 显示值 `switch` 增加 `'qixue' => '奇学'`；② 算法弹窗新增一个 `RadioListTile`（value: `'qixue'`） |
| 理由 | 保留原设置项名称「记忆复习调度算法」与原列表，只加一项 |
| 回滚 | 删除新增的 RadioListTile 与 switch 分支 |
| 兼容 | `'sm2'` / `'fsrs_lite'` 原值与默认值不变，旧安装行为不变 |

### P-003 · `lib/screens/question_detail/question_options_view.dart` — +46 / -0

| 项 | 内容 |
|---|---|
| 改动 | ① 顶部加 2 个 import；② State 增加 `_qixueMode` / `_qixueModeLoaded` 与 `_loadQixueMode()`；③ `build` 在 `_buildCheckableOptions` 前插入奇学分流 |
| 理由 | 复用原题目页与选项区，只在奇学模式下替换为带提交门禁的面板 |
| 回滚 | 删除 import、两个字段、`_loadQixueMode` 与 build 内的 if 分支 |
| 隔离 | 非奇学模式下完全走原 `_buildCheckableOptions`，行为不变 |

### P-004 · `lib/screens/question_detail/question_detail_controller.dart` — +102 / -0

| 项 | 内容 |
|---|---|
| 改动 | 新增三处：`markQixueCommitted(...)`（接收 outcome + rawResponse 落库）、`shouldHideAnswerInQixue(q)`、`qixueTaskIdFor(q)` |
| 理由 | Core 判定成功后把结果落到既有 `user_data` 结构，让原解析/统计/复习入口继续工作；同时提供答案暴露门禁与任务 ID 映射 |
| 回滚 | 删除三个方法 |
| 不重复判分 | `markQixueCommitted` 只用 `sortString(lastAnswer) == sortString(correctAns)` 复算一次用于写 status，**判分结论以 Rust Core 为准** |

### P-005 · `lib/screens/question_detail/question_page_item.dart` — +6 / -0

| 项 | 内容 |
|---|---|
| 改动 | 在 `build` 的「正常题目展示」分支前插入门禁：`shouldHideAnswerInQixue(q)` 为真时直接 `return _buildUnansweredView(context)` |
| 理由 | 奇学模式下未完成提交前，禁止答案/解析通过任何路径暴露（含背题模式 `mode == 3` 与已答题） |
| 回滚 | 删除该 6 行 if 块 |
| 位置 | 必须在 `if (mode == 3)` 之前的入口处，否则背题模式会绕过 |

```dart
// 奇学门禁：未完成奇学提交前，禁止任何答案/解析暴露（含背题模式与已答题）
if (widget.controller.shouldHideAnswerInQixue(q)) {
  return _buildUnansweredView(context);
}
```

### P-006 · `lib/screens/daily_review_page.dart` — +268 / -1

| 项 | 内容 |
|---|---|
| 改动 | ① 新增状态 `_qixueMode` / `_qixueBusy` / `_qixueError` / `_qixueTaskIds`；② 加载时奇学走 `QixueTaskRepository.dueTasks` + `buildQixueDueSession`；③ 新增 `_submitQixue(confidence)`（编码 → 冻结草稿 → Core 提交 → 校验 verdict）；④ 新增 `_advanceAfterQixue`（核验任务真实消费后才进下一题）；⑤ 奇学模式下隐藏原四档评级按钮；⑥ 多选改为切换式选中 |
| 理由 | 原页面以 `SpacedReviewItem` 为队列源、以四档评级为交互，奇学需要「到期队列来自投影 + 提交后由 Core 重调度」 |
| 回滚 | 删除四个字段、奇学分支、`_submitQixue`、`_advanceAfterQixue`、评级按钮的 if 包裹 |
| 隔离 | `_qixueMode == false` 时全部走原逻辑 |

### P-007 · `lib/screens/daily_plan_page.dart` — +119 / -4

| 项 | 内容 |
|---|---|
| 改动 | ① 新增 `_qixueMode` / `_qixueDueCount` / `_qixueTotalTasks`；② 奇学模式下改用 `QixueTaskRepository` 统计（不再调 `getTodaySummary`）；③ 新增 `_buildQixuePlanCard` 与 `_startQixueSession` |
| 理由 | 计划页必须与到期队列同源，否则卡片数字与实际可做题目不一致 |
| 回滚 | 删除三个字段、奇学统计分支、两个方法 |
| 一致性 | 到期数与 `daily_review_page` 用同一个 `dueTasks('local')` 查询，不各算一套 |

### P-008 · `lib/services/daily_review_service.dart` — +57 / -0

| 项 | 内容 |
|---|---|
| 改动 | 新增 `buildQixueDueSession({plan, dueItemIds, ...})`：按 `dueItemIds` 批量装载题目（`ChunkedQueryExecutor` 分块 500）与 `UserQuestion`，组装 `DailyReviewSession`，`newQueue` 恒空 |
| 理由 | 复用既有题库装载与 `DailyReviewSession` 结构，只替换队列来源 |
| 回滚 | 删除该方法 |
| 不写调度 | 方法内不产生任何调度状态，调度由 Core 在作答时产出 |
| 原路径不变 | 4 个 `saveItem` 调用点未动，奇学不经过 `buildDailySession` |

---

## 四、直接复用（未改动）

| 能力 | 复用点 |
|---|---|
| 题目页/横滑/九宫格 | `question_detail_page.dart`、`question_wheel_pager.dart` |
| 解析与考点还原 | `question_explain_view.dart`、`analysis_text_with_images.dart` |
| 评论 | `question_comments_page.dart`、`comment_service.dart` |
| 教材定位 | `textbook_reader_page.dart`、`textbook_client.dart` |
| AI 搜索 | `ai_search_page.dart`、`ai_search_client.dart` |
| 笔记/收藏 | `note_service.dart`、`question_note_view.dart` |
| 主题/Monet | `theme_controller.dart`、`system_theme` |
| 选项解析 | `QuestionDetailController.getOptionJson` |
| 分块查询 | `ChunkedQueryExecutor` |

---

## 五、未改动的关键路径（保持原行为）

- `lib/db/cloud_outbox.dart` — 同步不触碰 `qixue.db`
- `lib/db/data_transfer.dart` — 备份恢复不触碰 `qixue.db`
- `lib/repositories/spaced_review_repository.dart` — 奇学不写 `SpacedReviewItem`
- `lib/services/daily_review_service.dart` 的 4 个 `saveItem` 调用点
- 所有 SM-2 / FSRS Lite 算法实现与默认值

---

## 六、上游合并风险

| 文件 | 冲突概率 | 说明 |
|---|---|---|
| `question_options_view.dart` | 高 | 作答交互热点 |
| `question_detail_controller.dart` | 高 | 同上 |
| `daily_review_page.dart` | 高 | +268 行，页面结构密集 |
| `daily_plan_page.dart` | 中 | 计划卡片区 |
| `spaced_repetition_engine.dart` | 中 | 枚举与 match 是热点，上游改算法时易冲突 |
| `settings_page.dart` | 中 | 设置项密集 |
| `question_page_item.dart` | 低 | 仅 6 行入口门禁 |
| `daily_review_service.dart` | 低 | 纯新增方法 |

处置：合并时按 `SYNC_POLICY.md` 第三节，登记过的修改优先保留，未登记的一律 revert。

---

## 七、真机验收发现并修复的缺陷

### F-01 · 答案暴露门禁在首帧与已答题路径失效（U3 阻断，已修）

| 项 | 内容 |
|---|---|
| 发现 | G0.4 集成包首次真机运行，直接进入题库已答题，**A/B/C 正确项以绿色高亮、D 为灰色空心圈直接呈现**，且未出现奇学面板 |
| 复现 | 奇学模式已开启 → 我的课程 → 任意章节 → 点开一道此前答过的选择题 |
| 根因 1 | `question_options_view.dart` 的 build 中，`isAnswered \|\| isMemoryMode` 分支位于奇学分支**之前**，`status==1/2` 的题永远走 `_buildReadOnlyOptions()`，奇学面板不可达 |
| 根因 2 | `question_detail_controller._qixueModeActive` 由子组件 `initState` 里的异步 `isSelected()` 设置，而父组件 `question_page_item` 先 build，首帧读到 `false`，`shouldHideAnswerInQixue` 返回 false |
| 根因 3 | 设置页保存算法后没有刷新 session 内存缓存，刚切换到奇学的用户进入题目页首帧仍按旧值判断 |
| 修复 1 | `question_options_view.dart`：奇学分支前置到已答/背题判断之前；本会话已提交（`isQixueCommitted`）才允许只读展示；`_qixueMode` 改三态并用 `selectedSync` 初始化 |
| 修复 2 | `question_detail_controller.dart`：`_qixueModeActive` 改三态，未确认时回落 `QixueSession.selectedSync`，仍为 null 则 fail-closed（隐藏答案） |
| 修复 3 | `qixue_session.dart`：新增 `_selectedCache` / `selectedSync` / `warmUp()`；`main.dart` 启动时预热 |
| 修复 4 | `settings_page.dart`：保存算法后 `await QixueSession.instance.isSelected()` 刷新缓存 |
| 判据 | 重装后同一路径进入，页面不得出现任何正确项标记；出现奇学面板（自信度 + 提交按钮） |
| 回归风险 | 非奇学用户：`selectedSync` 在 `main()` 已预热，`shouldHideAnswerInQixue` 立即返回 false，行为不变 |

### F-02 · 选择题作答结果写入编码串，污染「你的答案」与历史正确率（U2 阻断，已修）

| 项 | 内容 |
|---|---|
| 发现 | 多选题选 A/B/C 提交后，解析区显示「你的答案 **012**」「本人作答1次，对 **0** 次，正确率 **0.00%**」 |
| 复现 | 奇学模式 → 第二章物质转运 → 多选 A/B/C → 确定 → 直接提交 |
| 实测证据 | `qixue.db` 事件 `response='012'`，`qx_projection.due_at_ms=NULL, mistakes=0`（Core 判**对**）；`user_data.sqlite` 的 `Question` 行 `user_answer='012', status=1`（status 对、答案脏） |
| 根因 | `markQixueCommitted` 把 `rawResponse`（索引串 `012`）直接写进 `userQuestion.userAnswer`。上游 `QuestionStatView` 用 `sortString(userAnswer) == sortString(question.answer)` 算历史正确率，`012` 与 `ABC` 永不相等 → 恒显示 0% |
| 影响面 | 仅展示层（解析区「你的答案」、正确率统计）。**Core 判分与投影不受影响**（实测 status=1、无复测任务） |
| 修复 | `markQixueCommitted` 内先用 `QixueAnswerCodec.decode(getOptionJson(question), rawResponse)` 还原字母再写 `userAnswer`；decode 失败才回退原始串 |
| 判据 | 重新提交后：解析区显示「你的答案 ABC」，统计「对1次，正确率100.00%」，`Question.user_answer='ABC'` |
| 不改 Core | 提交给 Rust 的仍是索引串，跨语言契约不变 |

### F-03 · 每日计划「未来 7 天到期预测」在奇学模式下恒为 0（U5，已修）

| 项 | 内容 |
|---|---|
| 发现 | 奇学模式下已有一条明天到期的复测任务，但计划页 7 天预测每天都是 0 |
| 实测证据 | `qx_projection.SYN001.due_at_ms = 次日 19:03`，计划页「周三」显示 0 |
| 根因 | `daily_plan_page` 的奇学分支把 `_forecast` 直接赋成 `const {}`，预测卡读的是上游 `SpacedReviewRepository.getDueForecast`（只覆盖 SM-2/FSRS 的 `SpacedReviewItem`） |
| 修复 | `QixueTaskRepository` 新增 `dueForecast({days, now, sandbox})`，按本地 `yyyy-MM-dd` 分桶，key 与上游一致；奇学分支改用该方法 |
| 判据 | 有一条次日到期任务时，「周三」应显示 1，且与「任务总数」一致 |

### F-04 · 奇学复测入口崩溃：no such table: UserQuestion（U6 阻断，已修）

| 项 | 内容 |
|---|---|
| 发现 | 计划页点「开始奇学复测」弹出「加载今日刷题计划失败：DatabaseException(no such table: UserQuestion)」 |
| 复现 | 有到期奇学任务 → 每日计划 → 开始奇学复测 |
| 实测证据 | 报错原文 `SELECT * FROM UserQuestion WHERE id IN (?) args [SYN001]`；`user_data.sqlite` 实际表名为 `Question`（列出 36 张表，无 `UserQuestion`） |
| 根因 | 我在 `buildQixueDueSession` 里手写了 `SELECT * FROM UserQuestion`，而 `UserQuestion` 只是 Dart 模型名，不是表名。上游正确读法是 `_loadUserQuestionsByIds` → `ChunkedQueryExecutor.queryIn(table: 'Question', column: 'id')` |
| 影响面 | 奇学复测入口 100% 不可用（所有到期任务都走这条查询） |
| 修复 | 删除 27 行手写 SQL，改为 `final userQuestions = await _loadUserQuestionsByIds(dueItemIds);` |
| 规则固化 | 奇学侧禁止手写 `user_data` 查询；一律复用 `DailyReviewService` 既有加载方法，避免表名/列名假设 |
| 判据 | 点「开始奇学复测」进入复习页并正常展示题目，不出现 DatabaseException |

### F-05 · 复测提交必然失败：Core 只对 practice 事件产出 evaluated（U6 阻断，已修）

| 项 | 内容 |
|---|---|
| 发现 | 复习页选 B 点「确定」后，页面顶部报「持久化失败：Bad state: 投影未返回本次事件的判分」 |
| 复现 | 有到期奇学任务 → 开始奇学复测 → 选答案 → 确定 |
| 实测证据 | 报错来自 `QixueAnswerFlow` 第 403 行 `throw StateError('投影未返回本次事件的判分')` |
| 根因（Core） | `project_training` 里 `evaluated.push(...)` 只在 `event.task_id == PRACTICE_TASK` 分支内。复测事件的 task_id 是 `review:v1:<triggerId>`，走 `else` 分支后直接跳到重调度逻辑，**永不进入 evaluated**，Dart 侧按 event_id 找不到本次判分 |
| 设计澄清 | 「review 不重复计分」是对的（score 只由 practice 新题产生），但「不产出判分结果」是过度收紧：上层需要本次判分的真值来更新镜像与 UI |
| 修复（Core） | `evaluated.push` 提到 task_id 分支之外统一执行；新增局部 `counted` 标志——practice 新题才为 true，review 与重复 practice 均为 false。score / scores_by_system 的累加条件不变 |
| 新增测试 | `g04_review_event_yields_evaluated_without_double_counting`、`g04_review_wrong_reschedules_and_reports_evaluation` |
| 测试结果 | `cargo test` → ledger 8 + projection 19 + ffi 3 = **30 passed**（原 28 + 新增 2） |
| 新 .so | 511,160 B，`sha256 1c35701795f4aaa46fb0dddd21150ba3c108ea60d930e74ebeaa876095e4c678` |
| ABI | 未变（`0x0002_0000`），Dart 侧无需改动 |
| 判据 | 复测提交后无 StateError，解析区显示本次判分，答对时任务从队列消失 |

### F-08 · fail-closed 门禁误伤上游功能（CI 4 项回归，已修）

| 项 | 内容 |
|---|---|
| 发现 | CI run 48055668386（commit 111f243）`analyze + test` 失败，4 项上游测试红 |
| 失败项 | `question_cut_test`×2（找不到「隐藏题目内容」）、`desktop_reading_interaction_test`、`home_startup_tabs_test` |
| 根因 | F-01 的修复把「设置未确认」当作奇学开启处理。测试环境不跑 `main()`，`selectedSync` 为 null → `shouldHideAnswerInQixue` 恒为 true → `QuestionPageItem` 一律返回未答视图，斩题按钮、阅读交互、首页恢复全部被拦掉 |
| 真实影响 | 若 `SharedPreferences` 读取异常导致预热失败，**全站题目**都会变成「未答视图」，属于功能性瘫痪，比首帧泄露严重得多 |
| 修复 | `shouldHideAnswerInQixue`：`_qixueModeActive ?? selectedSync ?? false`（未确认按非奇学）；`question_options_view`：`_qixueMode ?? false` |
| 为什么仍然安全 | 奇学拦截的首道防线在 `question_options_view` 的奇学分支（提交前只渲染面板、不渲染选项高亮），它不依赖 controller 的三态；`main()` 的 `warmUp()` 是 `await`，首帧前必然完成预热 |
| 取舍记录 | 「宁可泄露一帧」优于「全站不可用」。若后续要求强保证，应在 `main()` 里对 warmUp 失败显式降级并提示，而不是让门禁默认全拦 |
| 判据 | CI 4 项恢复绿；奇学模式下仍不暴露答案 |

### F-09 · initState 中同步通知 controller 触发 build 期 setState（CI 8 项回归，已修）

| 项 | 内容 |
|---|---|
| 发现 | CI run 48057517272（commit 972b67d）`analyze + test` 失败，`+551 ~14 -8` |
| 失败项 | `question_shortcuts_test`×4、`desktop_reading_interaction_test`、`home_startup_tabs_test` 等 8 项 |
| 报错 | `setState() or markNeedsBuild() called during build.` — 触发方 `QuestionDetailController` 的 `notifyListeners()`，受影响控件 `ListenableBuilder`，当时正在构建 `SelectionRegistrarScope` |
| 根因 | F-01 修复时在 `_QuestionOptionsViewState.initState` 里同步调用 `widget.controller.setQixueModeActive(cached)`。`initState` 处于 build 期间，`notifyListeners` 会标记 `ListenableBuilder` 需要重建，命中框架断言 |
| 修复 | `initState` 只读 `QixueSession.instance.selectedSync` 到本地字段，不同步通知 controller；controller 的同步交给 `_loadQixueMode()`（异步、post-frame 安全） |
| 判据 | CI 8 项恢复绿；奇学模式下 controller 的门禁状态在首帧后即可用 |

### F-06 · 复测页单选无选中态反馈，导致「漏选」误判观感（已修，非纯文案）

| 项 | 内容 |
|---|---|
| 原记录 | 复测结果页对正确答案标「漏选」 |
| 复查结论 | 「漏选」标注**本身正确**（用户提交的选择集合确实缺该项）。真正缺陷在**作答时**：复测页单选选项没有任何选中态反馈，用户以为已选中 |
| 实测 | 点 B 前后两次 `screencap` 对比，B 的字母圆圈仍为灰色底、无边框、无勾选标记 |
| 根因 | `_buildOptionList` 的高亮分支只有 `isMulti && isSelected`；上游非奇学单选在选中瞬间就揭晓答案（`_isAnswerSubmitted=true`），不需要选中态，奇学要等 Core 裁决才需要 |
| 修复 | 新增 `!isMulti && isSelected`（primary 容器色 + 1.5px 边框 + `radio_button_checked`）与 `!isMulti && !isSelected`（空心圆）两个分支 |
| 判据 | 奇学复测页点单选后，该项应立即高亮并出现实心圆标记 |

### F-10 · Core 初始化失败只在提交时才报错，作答入口仍可点（已修）

| 项 | 内容 |
|---|---|
| 要求 | 奇学初始化失败必须阻断作答，不得静默切回普通判分 |
| 原行为 | `QixueAnswerPanel` 只有在点提交后才发现 `flow == null`，选项仍可自由勾选；`QixueSession.ensureReady()` 失败不回退上游判分（这点原本正确） |
| 修复 | 面板 `initState` 调 `_probeCore()`：Core 不可用则置 `_coreBlocked`，build 顶部渲染红色阻断条（原因 + 「不会回退到普通判分」），全部选项 `onChanged=null`、四个提交按钮 `onPressed=null` |
| 不开后门 | 阻断只影响奇学作答；非奇学模式仍走上游判分 |
| 判据 | 人为让 `libstudy_ffi.so` 不可加载 → 进题应见阻断条且无法选择/提交 |

### 修复涉及文件

| 文件 | 本次 +/− | 性质 |
|---|---|---|
| `lib/core/qixue/qixue_session.dart` | +15 / -1 | 内存缓存 + warmUp（新增能力） |
| `lib/main.dart` | +3 / -0 | 启动预热（新增 1 行调用 + import） |
| `lib/screens/question_detail/question_detail_controller.dart` | +9 / -3 | 三态门禁 |
| `lib/screens/question_detail/question_options_view.dart` | +22 / -12 | 奇学分支前置 |
| `lib/screens/settings_page.dart` | +4 / -0 | 保存后刷新缓存 |


---

# G0.5-A 第三方模型接入（追加登记）

基准不变：上游 `a28e45f`，G0.4 冻结 `fd0cde1`。本节只登记 G0.5 新增与改动。

## 新增文件（3 个，均不影响既有路径）

| 文件 | 行数 | 作用 | 为何不能复用 |
|---|---|---|---|
| `lib/services/openai_compatible_client.dart` | ~520 | `CustomAiModel` / `AiModelRegistry` / `OpenAiCompatibleClient` / `AiRouterGateway` | 现有 `AiSearchClient` 只走自有后端；OpenAI-compatible 协议、Key 安全存储、自定义模型注册表均无既有实现 |
| `lib/widgets/ai_custom_model_dialog.dart` | ~430 | 自定义模型列表 / 新建 / 编辑 / 删除 / 连接测试 | 设置页无第三方模型管理 UI |
| — | — | — | — |

## 局部扩展（2 个上游文件）

### P-009 · `lib/services/ai_search_controller.dart` — +30 / -2

| 项 | 内容 |
|---|---|
| 改动 | ① 默认网关 `AiSearchClient()` → `AiRouterGateway()`（1 行）；② `_initialize` 首步调 `restoreSelection()` 恢复上次选中模型；③ 新增 `lastUsage` 字段并处理 `usage` 事件 |
| 理由 | 路由只做分发，控制器的会话/流式/保存逻辑零改动 |
| 回滚 | 三处各自可独立 revert；回到 `AiSearchClient()` 即恢复 G0.4 行为 |
| 不回退 | `AiRouterGateway` 在第三方失败时把 `error` 事件原样上抛，不重试、不切内置 |

### P-010 · `lib/widgets/ai_search_settings.dart` — +33 / -0

| 项 | 内容 |
|---|---|
| 改动 | 在「内置回答模型」标题与模型列表之间插入一行「自定义模型（OpenAI 兼容）+ 管理」；点击打开 `AiCustomModelDialog`，关闭后 `_refresh(force: true)` 刷新列表 |
| 理由 | 保留原名称、样式、内置模型与默认值，只加一行入口 |
| 回滚 | 删除该 `Padding` 块与 1 个 import |

## 协议契约

第三方客户端产出与内置后端**完全相同**的事件序列，上层零改动：

```
phase{message} → model{id} → delta{text} ×N → [usage{...}] → done{}
失败：error{message,status?}
```

## 安全约束（实现层面）

| 约束 | 落点 |
|---|---|
| API Key 不入日志/普通 prefs/备份 | 只用 `FlutterSecureStorage(encryptedSharedPreferences: true)`；prefs 仅存显示名/Base URL/模型 ID/温度 |
| 失败不回退 | `AiRouterGateway.search` 按选中模型单向分发 |
| 不重复请求 | 单次 `search` 只发一次 `send`；`cancel` 关闭连接后不再重发 |
| 不编造统计 | `quota()` 对第三方返回 `remaining=-1`；`usage` 只在服务商返回时记录 |

---

# G0.5-B 数字资产接入（追加登记）

## 新增文件

| 文件 | 行数 | 作用 | 为何不能复用 |
|---|---|---|---|
| `lib/services/qixue_evidence_retriever.dart` | ~430 | 证据检索、去重、初筛、授权过滤、prompt 组装 | 内置后端把检索与生成耦合在 `/v1/search`，第三方需要独立的「只检索不生成」链路 |

## 局部扩展

### P-011 · `lib/services/openai_compatible_client.dart` — +58 / -2

| 项 | 内容 |
|---|---|
| 改动 | ① 构造函数新增 `retriever` 参数；② `search()` 在构造 messages 前执行检索并注入证据 prompt；③ `model` 事件补 `config_id` / `label`；④ 在正文前发出 `citations` 与 `retrieval` 事件 |
| 理由 | 检索与生成彻底分离：第三方路径自己检索、自己生成，不调用内置模型 |
| 回滚 | `retriever` 传 null 即退回纯模型回答（I2 用例覆盖） |

### P-012 · `lib/models/ai_search.dart` — +12 / -0

| 项 | 内容 |
|---|---|
| 改动 | `AiTurn` 新增 `modelLabel`（实际生成模型显示名）、`customConfigId`（第三方配置路由 id），含 JSON 读写 |
| 理由 | 回答头部需要显示真实生成模型，不能显示内置品牌 |

### P-013 · `lib/screens/ai_search_page.dart` — +24 / -3

| 项 | 内容 |
|---|---|
| 改动 | ① 头部标签按 `customConfigId` 分流：第三方显示云图标 + 「配置名 · 实际模型」，内置保持「医不帮 AI」+ GeminiMark；② 额度展示增加 `remaining >= 0 && limit >= 0` 判断 |
| 理由 | F-14 第三方回答挂内置品牌标识；F-15 未知额度显示为 -1/-1 易被误读 |

### P-014 · `lib/screens/textbook_search_page.dart` — +3 / -1

| 项 | 内容 |
|---|---|
| 改动 | 额度为负（未知）时回退显示「每日 200 次」 |

## 检索策略

| 环节 | 规则 |
|---|---|
| 检索次数 | 初次 1 次 + 最多补充 2 次；证据已够时不做补充（E8） |
| 去重身份 | `bookId + sourceVersion + pdfPage`（题库用 `questionId`）；不用书名+页码，避免不同版本被错误合并 |
| 相关性 | 关键词覆盖率**仅作初筛与排序**，不作为最终相关性评分；同义词/缩写/相似疾病由模型在 prompt 内判断 |
| 选取 | 按需选取，不强行凑满 `maxEvidence` |
| 授权 | `allowCloudTextbook=false` 时云端教材片段不进入 prompt；题库证据不受限 |
| 引用 | 每条带编号与来源标注，prompt 明确禁止编造；`edition` 缺失不显示版次 |
| 异常 | 单源失败隔离（`textbookError` / `questionError`），不连带拖垮另一来源 |

## 合成片段

`QixueEvidenceRetriever.syntheticSamples` 用于在云端教材授权未确认前验证外发链路。
`options.syntheticOnly=true` 时不触发任何真实检索（I1 / E15 覆盖）。

## 测试

| 文件 | 数量 | 覆盖 |
|---|---|---|
| `test/qixue_evidence_retriever_test.dart` | 16 | 覆盖率算法、去重身份、授权过滤、补充上限、单源隔离、prompt 规则、edition 处理、合成模式 |
| `test/qixue_evidence_integration_test.dart` | 7 | 本机随机端口 SSE 服务验证：证据注入、引用先于正文、引用可定位、统计记录、usage 如实记录、reasoning 标记 |

累计 48 项自动化测试全绿。

---

# G0.5-B 检索词降级（r11 修复）

## 缺陷

真机 r10（`c622ce2`）实测：`question_queries=1` 但 `raw_hits=0`、`context_chars=0`，
证据未进入 prompt，第三方模型只能裸答。

## 根因

上游 `QuestionSearchRepository.loadPage` 是 `LIKE '%term%'` 整串包含匹配，
而 `searchQuestionBank` 把**整个自然语言问句**原样作为 term 传入：

| 问句 | LIKE 模式 | 结果 |
|---|---|---|
| `磷脂` | `%磷脂%` | 命中 SYN001 |
| `细胞膜流动镶嵌模型中，磷脂双分子层的作用是什么？` | `%细胞膜流动镶嵌模型中，磷脂双分子层的作用是什么？%` | 0 命中 |

相关性初筛 `keywordCoverage` 已用 2 字滑窗，检索侧却仍传整句，**两侧口径不一致**。

## 修复

只改 G0.5-B 自有文件 `lib/services/qixue_evidence_retriever.dart`，不动上游 repository。

| 层 | 候选词 | 触发条件 |
|---|---|---|
| 精确层 | 整句 + 标点子句（长度 ≥ 2，长子句优先） | 总是执行 |
| 滑窗层 | 3 字滑窗（术语粒度）优先 + 2 字滑窗兜底 | 仅精确层 0 命中 |

- 按 `questionId` 去重，按命中候选词次数降序，取前 5（`maxQuestionEvidence`）
- 滑窗层覆盖全句，不按位置截断（避免句尾术语被吃掉），硬上限 `maxQuestionTerms=48`
- 滑窗层够数即停，控制 `LIKE` 全表扫描次数
- 短关键词场景行为不变：仍是一次精确检索，不额外扫描
- 检索与生成仍彻底分离；无命中时如实返回空证据，不编造

## 测试

新增 `test/qixue_evidence_questionbank_terms_test.dart`，Q1–Q9 共 9 项：
候选词形态、精确层/滑窗层降级、去重与排序、条数上限、无命中不编造、异常上抛。

G0.5-B 既有 38 项全绿，`flutter analyze` 0 issues。

---

# G0.5-B 失败分支头部回落（r12 修复）

## 缺陷

真机 r11 B5 验收：第三方返回 500 时，回答头部显示「医不帮 AI」+ 内置品牌标识，
而错误文案是「服务商服务异常（500）」，两者自相矛盾，用户会误判为内置服务故障。

## 根因

`openai_compatible_client.dart` 的 `model` 事件在 `statusCode == 200` 之后才发出，
HTTP 非 200、超时、连接异常三类失败分支都收不到 `model` 事件，
上层回落成内置默认标签与品牌标识。

## 修复

`model` 事件前移到发请求之前，覆盖全部失败分支。

- 成功路径事件顺序不变：`model → phase → citations → retrieval → delta → usage → done`
- 不重试、不回退内置的行为保持不变
- 未选择模型 / 配置已删除 / 未配置 Key 三类前置失败仍无 model 可声明，保持原样

## 测试

新增 I8（HTTP 500 仍先声明实际模型，`config_id` / `label` / `id` 正确且先于 `error`）、
I9（连接失败同样先声明）。G0.5 相关 7 个测试文件 57 项全绿。

---

# G0.5-B 前置失败来源标识（r13 修复）

## 缺陷

r12 验收后补充：未选择第三方模型、配置已删除、Key 缺失三类**前置失败**
同样收不到 `model` 事件，头部回落成「医不帮 AI」+ 内置品牌标识。

## 修复

`openai_compatible_client.dart` 三个前置失败分支都先发 `model` 事件：

| 分支 | `config_id` | `label` |
|---|---|---|
| 未选择第三方模型 | `unknown` | 第三方模型 |
| 配置已删除 | 原 id | 第三方模型 |
| Key 缺失 | `model.id` | 配置名（空则 `modelId`） |

`ai_search_page.dart` 的 `_modelLabel`：配置名与模型 id 都取不到时兜底
「第三方模型」，不再拼出「配置名 · 」这种断尾文案。

## 测试

新增 I10（未选择）/ I11（配置已删除）/ I12（Key 缺失），均断言 `model` 先于 `error`
且 `config_id` 非空。G0.5 相关 8 个测试文件 70 项全绿，`flutter analyze` 0 issues。

## 边界

前置失败的通用标识统一用「第三方模型」，不编造配置名。
其余边界问题按阶段约定纳入 D 阶段集成验收，本阶段不再追加。

---

# G0.5-B 能力对齐（r14）

## 背景

第三方路径此前只实现「普通聊天 + 本地题库 LIKE 检索」，与内置 AI 能力差距明显。
三路只读核对后建立功能对齐清单，分两批修复，中间不逐项构建 APK。

## 第一批 · 教材检索、引用字段与证据预算（`0320806`）

| 项 | 修复前 | 修复后 |
|---|---|---|
| 教材检索 | `allowCloudTextbook=false` 硬编码关闭 | 默认开启，由设置项 `ai_third_party_textbook_share` 控制 |
| 引用定位字段 | `toCitation` 缺 `imageKey` / `pageCount` | 全量透传，教材引用可通过 `_validatePage` 并打开原文页 |
| 教材相关性 | 客户端 2 字滑窗二次初筛，误杀服务端已排序片段 | 教材不做二次初筛，保持服务端顺序；题库保留初筛 |
| 证据预算 | 写死 5 条 × 900 字 | 教材 8 / 题目 4 / 总 12，对齐内置 `textbook_count` / `result_count`，按来源限流、按需取用不凑满 |
| 无证据 | 裸问题直接丢给模型 | 走 `buildEvidencePrompt` 空证据分支，声明无依据、禁止编造引用与页码 |

外发范围限定为清洗后的**文本片段**（900 字/条），不含 PDF、页图与坐标明细。

## 第二批 · 设置、状态、额度与回答协议（`d3305d3`）

| 项 | 修复前 | 修复后 |
|---|---|---|
| `contextWindowTurns` | 不读，固定 48000 字符预算 | 按轮数取最近 N 轮（clamp 5–50）+ UTF-8 字节上限裁剪 |
| `streaming` | 硬编码 `stream: true` | 真实作用于请求体；关闭时走非流式分支一次拿完整回答 |
| `rephrase` | 不读，补充检索从未触发 | 开启时用标点子句做补充检索（≤ `maxSupplements` 次），不额外调用生成模型 |
| 选中态 | 设置页与聊天页各持 router 实例，切换不同步 | 每轮 `search` 按 prefs 重新对齐，不引入全局单例 |
| 额度 | 切到第三方后残留内置剩余 | 未知（`remaining`/`limit` < 0）即清空 |
| 最终回答 | 无 `answer` 帧 | 流式结束与非流式都发 `answer`（权威全文），推理内容不进 `answer` |

## 数字资产接入状态

| 资产 | 内置 | 第三方 | 说明 |
|---|---|---|---|
| 云端教材检索块 | 已接入 | 本轮打通 | 默认开启，可按设置关闭 |
| 教材页图 / 原文定位 | 已接入 | 本轮打通 | 引用可点开原文页 |
| 本地题库 + 题目解析 | 云端副本 | 本地 SQLite | 只取 `explain`，配图未 OCR |
| 评论 / 研究评论 | 未接入 | 未接入 | 无接口、无授权、无实现 |
| Nexus | — | — | 项目内不存在 |
| 个人讲义 | 未接入 | 未接入 | 无讲义结构，仅 `QuestionNote` |
| 自有教材 | — | — | 等提取完成后 G0.6 统一接入 |

## 测试

新增 `qixue_textbook_citation_test.dart`（T1–T11）与
`qixue_third_party_alignment_test.dart`（A1–A9）；
E6 拆为题库初筛与教材不二次初筛两条。
G0.5 相关 11 个测试文件 **98 项全绿**，`flutter analyze` 0 issues。

# PATCHES — G0.4 对上游文件的修改登记

基准：上游 `a28e45f`（医不帮 v2.2.6）
奇学分支：`main`
记录规则：每处上游文件改动必须能单独 revert，并说明为何不能走扩展点。

---

## 分类总览

| 类别 | 说明 |
|---|---|
| **直接复用** | 未改动，仅调用 |
| **局部扩展** | 在既有文件内新增最小分支/枚举值 |
| **必须新增** | 新增文件（不影响上游行为） |

---

## 一、必须新增（5 个文件，全部在 `lib/core/qixue/`）

| 文件 | 行数 | 作用 | 为何不能复用 |
|---|---|---|---|
| `qixue_bridge.dart` | ~160 | Dart ↔ Rust C ABI | 无既有 FFI 业务桥接层 |
| `qixue_store.dart` | ~170 | 独立 `qixue.db`（schema v2，四元组主键） | 上游 user_data 表结构无法承载权威事件+投影 |
| `qixue_answer_flow.dart` | ~460 | 唯一事务协调点 | 上游 `DailyReviewService` 走 SM-2/FSRS，语义不兼容 |
| `qixue_session.dart` | ~90 | 引擎选择与会话单例 | 上游无「按设置切换引擎」的会话层 |
| `qixue_answer_panel.dart` | ~250 | 奇学作答 UI（自信度 + 提交门禁） | 上游选项组件在选中瞬间即揭晓答案，无法满足「提交成功后才反馈」 |

## 二、局部扩展（3 个上游文件）

### P-001 · `lib/services/spaced_repetition_engine.dart`

| 项 | 内容 |
|---|---|
| 改动 | 枚举 `SpacedAlgorithmType` 增加 `qixue`；`label`/`description`/`fromString` 各加一支；`evaluateRating` 入口加奇学短路 |
| 行数 | +18 / -2 |
| 理由 | 设置项「记忆复习调度算法」直接复用该枚举，不另建引擎注册表 |
| 回滚 | 删除 `qixue` 枚举值与三处 match 分支、`evaluateRating` 的短路 |
| 安全性 | 奇学模式下 `evaluateRating` 直接返回原 item，不产生 SM-2/FSRS 派生值 |

```dart
// 关键：奇学不进本引擎的判定路径
if (algorithmType == SpacedAlgorithmType.qixue) {
  return item;
}
```

### P-002 · `lib/screens/settings_page.dart`

| 项 | 内容 |
|---|---|
| 改动 | ① 显示值 `switch` 增加 `'qixue' => '奇学'`；② 算法弹窗新增一个 `RadioListTile`（value: `'qixue'`） |
| 行数 | +18 / -3 |
| 理由 | 保留原设置项名称「记忆复习调度算法」与原列表，只加一项 |
| 回滚 | 删除新增的 RadioListTile 与 switch 分支 |
| 兼容 | SM-2 / FSRS Lite 原值（`'sm2'` / `'fsrs_lite'`）与默认值不变，旧安装行为不变 |

### P-003 · `lib/screens/question_detail/question_options_view.dart`

| 项 | 内容 |
|---|---|
| 改动 | ① 顶部加 2 个 import；② State 增加 `_qixueMode` / `_qixueModeLoaded` 与 `_loadQixueMode()`；③ `build` 在 `_buildCheckableOptions` 前插入奇学分流 |
| 行数 | +35 / -0 |
| 理由 | 复用原题目页与选项区，只在奇学模式下替换为带提交门禁的面板 |
| 回滚 | 删除 import、两个字段、`_loadQixueMode` 与 build 内的 if 分支 |
| 隔离 | 非奇学模式下完全走原 `_buildCheckableOptions`，行为不变 |

### P-004 · `lib/screens/question_detail/question_detail_controller.dart`

| 项 | 内容 |
|---|---|
| 改动 | 新增 `markQixueCommitted(...)` 方法（约 +33 行），插在 `submitCurrentAnswer` 之前 |
| 理由 | Core 判定成功后，把结果落到既有 `user_data` 结构，让原解析/统计/复习入口继续工作 |
| 回滚 | 删除该方法 |
| 不重复判分 | 方法内只用 `sortString(lastAnswer) == sortString(correctAns)` 复算一次用于写入 status，**判分结论以 Rust Core 为准** |

---

## 三、直接复用（未改动）

| 能力 | 复用点 |
|---|---|
| 题目页/横滑/九宫格 | `question_detail_page.dart`、`question_wheel_pager.dart` |
| 解析与考点还原 | `question_explain_view.dart`、`analysis_text_with_images.dart` |
| 评论 | `question_comments_page.dart`、`comment_service.dart` |
| 教材定位 | `textbook_reader_page.dart`、`textbook_client.dart` |
| AI 搜索 | `ai_search_page.dart`、`ai_search_client.dart` |
| 笔记/收藏 | `note_service.dart`、`question_note_view.dart` |
| 主题/Monet | `theme_controller.dart`、`system_theme` |
| 每日计划/复习入口 | `daily_plan_page.dart`、`daily_review_page.dart` |
| 选项解析 | `QuestionDetailController.getOptionJson` |

---

## 四、未改动的关键路径（保持原行为）

- `lib/services/daily_review_service.dart`（4 个 `saveItem` 调用点）— 奇学不经过此处
- `lib/db/cloud_outbox.dart` — 同步不触碰 `qixue.db`
- `lib/db/data_transfer.dart` — 备份恢复不触碰 `qixue.db`
- `lib/repositories/spaced_review_repository.dart` — 奇学不写 `SpacedReviewItem`

---

## 五、上游合并风险

| 文件 | 冲突概率 | 说明 |
|---|---|---|
| `spaced_repetition_engine.dart` | 中 | 枚举与 match 是热点，上游改算法时易冲突 |
| `settings_page.dart` | 中 | 设置项密集 |
| `question_options_view.dart` | 高 | 作答交互热点 |
| `question_detail_controller.dart` | 高 | 同上 |

处置：合并时按 `SYNC_POLICY.md` 第三节，登记过的修改优先保留，未登记的一律 revert。

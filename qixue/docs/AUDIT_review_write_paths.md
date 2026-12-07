# 旧复习引擎状态写入入口审计（修订版 2）

对象：`SpacedReviewItem` 表（客户端 user_data.sqlite，schema25）
基准：`a28e45fa31e407ae511f4f5a70f622ed037d92c7`（v2.2.6+216）
用途：阶段 0 要求第 7 条
**结论：PARTIAL**（不可作为单一业务权威接入前提，需先解决第四节列出的 4 个绕过点）

---

## 一、写入路径（repository 层）

### 路径 1 · 业务主路径

```
lib/repositories/spaced_review_repository.dart:173   saveItem()
lib/repositories/spaced_review_repository.dart:186   batchSaveItems()
        ↓
db.insert('SpacedReviewItem', item.toMap(), conflictAlgorithm: replace)
```

调用方：

| 位置 | 场景 |
|---|---|
| `services/daily_review_service.dart:249` | 新 item 入队 |
| `services/daily_review_service.dart:417` | 作答后推进 |
| `services/daily_review_service.dart:1089` | 异步补写 |
| `services/daily_review_service.dart:1203` | 批量刷新 |
| `repositories/spaced_review_repository.dart:584` | 导入重建 |

**收敛性：好。** 业务计算写入只走这一层。

---

### 路径 2 · 闪卡「斩卡/恢复」——**独立业务写入，绕过引擎**

```
lib/widgets/flashcard_deck_dialog.dart:165   _toggleMastered()
lib/widgets/flashcard_deck_dialog.dart:169   _spacedRepo.toggleFlashcardMastered(card.id)
```

行为：直接把 `state` 置为 `mastered` 或恢复，**不经过 `SpacedRepetitionEngine`**，
不产生 `reps` / `interval` / `dueDate` 的正常推进，也不留评级事件。

这是第 2 个业务写入入口，且语义上属于「人工判定掌握」——奇学模式下必须重新定义归属。

---

### 路径 3 · 云端同步回写（绕过 repository）

```
lib/db/cloud_outbox.dart:403 / 615 / 620    db.insert('SpacedReviewItem', ...)
lib/db/cloud_outbox.dart:136                CREATE TRIGGER ... AFTER ... ON SpacedReviewItem
```

表上挂了触发器，**任何写入都会进云同步队列**，包括奇学引擎写入。
触发器以 `last_review_at` 取版本（`cloud_outbox.dart:320`）。

风险：同步回写会把远端状态整行覆盖，**可能覆盖奇学刚算出的派生状态**。

---

### 路径 4 · 备份合并 / 数据迁移（绕过 repository）

```
lib/db/record_sync_service.dart:385   query sourceDb.SpacedReviewItem
lib/db/record_sync_service.dart:396 / 406   insert 合并
lib/db/data_transfer.dart:366         delete where item_type != 'flashcard'
```

风险同上：合并策略以本地/远端时间戳为准，不区分权威来源。

---

### 路径 5 · 开发者调试

```
lib/screens/developer_page.dart:253 / 1395
```

正式版入口不可见，但不构成隔离保证。

---

## 二、引擎实例化不一致（新发现，已验证）

| 位置 | 代码 | 是否读用户配置 |
|---|---|---|
| `screens/daily_review_page.dart:106` | `_engine = await SpacedRepetitionEngine.loadConfigured()` | ✅ 读 |
| `widgets/daily_review_card.dart:49` | `final engine = await SpacedRepetitionEngine.loadConfigured()` | ✅ 读 |
| **`screens/daily_plan_page.dart:44`** | **`_service = widget.service ?? DailyReviewService();`** | ❌ **用默认 const 引擎** |

`DailyReviewService()` 无参构造会落到 `const SpacedRepetitionEngine()`，即**硬编码 SM-2 默认参数**。

**后果**：用户在设置里切到 FSRS Lite 后，从「每日计划」页进入的路径仍按 SM-2 计算。
这是既有 bug，也让「算法配置」不能作为权威判据。

---

## 三、作业假设的逐条核对

| 你提出的问题 | 核实结果 | 证据 |
|---|---|---|
| DailyPlanPage 默认创建 SM-2 Service，部分入口可能绕过算法配置 | **成立** | `daily_plan_page.dart:44` |
| `toggleFlashcardMastered` 同样能改变复习状态 | **成立** | `flashcard_deck_dialog.dart:165-169` |
| 闪卡创建/更新存在直接写 `SpacedReviewItem` 的路径 | **成立** | 同上 + `spaced_review_repository.dart:375 saveFlashcard` |
| 同步回写与备份合并可能覆盖奇学派生状态 | **成立** | `cloud_outbox.dart:136` 触发器 + `record_sync_service.dart:396-406` |
| `extra['authority']` 只是来源标记，不能替代写入权限控制 | **成立** | `extra` 是自由 Map，无任何校验；任何写入方可覆盖 |
| 原有记忆留存率是启发式估算，不能作为奇学真实指标 | **成立** | `spaced_repetition_engine.dart` 里 `targetRetention=0.90` 仅为 FSRS 参数，无真实留存率测量代码 |

---

## 四、要让「单一业务权威」成立，必须先解决的 4 件事

1. **统一引擎实例化**：`DailyPlanPage` 必须与其它入口一致走 `loadConfigured()`，
   或改为从上层注入（依赖注入），不允许页内 `new`。
2. **闪卡斩卡改为事件**：`toggleFlashcardMastered` 不能直接改 `state`，
   应产出「人工掌握判定」事件，由引擎决定投影。
3. **同步回写加来源判定**：`cloud_outbox` 与 `record_sync_service` 在合并时，
   必须能识别该行由哪一侧权威产出，冲突时奇学侧不被静默覆盖。
4. **调试写入口剔除**：`developer_page` 的写路径应在 release 构建中编译剔除，而不是靠 UI 隐藏。

**这 4 项解决前，奇学引擎不得接管 `SpacedReviewItem` 作为权威存储**，只能作为只写不读的旁路投影。

---

## 五、结论

```
结论：PARTIAL
可复用：路径 1（repository.saveItem）作为唯一业务写入通道，结构上支持接管
不可用：路径 2 绕过引擎、路径 3/4 无来源判定、入口实例化不一致
处置：阶段 0 不改动任何写入路径；奇学证据链独立落表，SpacedReviewItem 暂作候选投影
```

## 六、未覆盖

- `ReviewEvents` 表的消费方（读取侧）未分析 —— 属阶段 2。
- 后端 `backend/src/sync_v2.ts` 的冲突解决未逐行读，仅确认表结构与触发器存在。

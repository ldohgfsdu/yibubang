# D-1 · 个性化教学实施记录（路由 / 只读上下文 / 证据 / 生成 / 记录闭环）

- 性质：实现记录。本轮**未构建真机版本**（按指示先完成闭环，再集中构建）。
- 冻结基线：G0.5-B r15 = `e45555f`；规范：V1.1 RC1.1（唯一权威）。
- 上一阶段：`C2_DESKTOP_REHEARSAL.md`（24 题桌面推演 + 策略审查）。

---

## 0. 结论

教学闭环已在服务层跑通：**路由 v2 → 只读上下文 → 证据达标 → 生成 → 教学记录**，
权威边界全部保持（不写 Core、不改调度、不引入掌握度）。
新增 5 个测试文件 **55 项全绿**；与 G0.5 相关 11 个文件合并跑 **156 项全绿**。

---

## 1. 交付清单

### 新增（7 个文件）

| 文件 | 职责 |
|---|---|
| `lib/services/qixue_teaching_models.dart` | 档位 / 深度 / 信号 / 计划 / 教学事件与回忆记录的数据形状 |
| `lib/services/qixue_teaching_router.dart` | 路由 v2 纯函数（无 IO） |
| `lib/services/qixue_teaching_context.dart` | 只读上下文：隔离、30 天窗口、10 条上限、有效事件、连续错误 |
| `lib/services/qixue_teaching_evidence.dart` | 证据达标判据（相关性 / 来源 / 定位 / 授权），条数只作上限 |
| `lib/services/qixue_teaching_client.dart` | 生成客户端：复用 B 阶段注册表 / Key / 协议，失败不重试不回退 |
| `lib/services/qixue_teaching_service.dart` | 闭环服务：建议 / 教学 / 即时回忆 / 验证同步 / 预算 / 输出校验 |
| `lib/db/qixue_teaching_store.dart` | `TeachingEvents` / `TeachingRecall` 建表与 CRUD |

### 修改（3 个文件，最小侵入）

| 文件 | 改动 |
|---|---|
| `lib/db/database_helper.dart` | `schemaVersion` 26 → 27；`_onCreate` / `_onUpgrade` / `onOpen` 各加一次 `QixueTeachingStore.install` |
| `lib/db/record_sync_service.dart` | `importMerge` 增加第 8) 段：合并两张教学表，本地优先（`ConflictAlgorithm.ignore`） |
| `lib/db/data_transfer.dart` | `clearAllRecords` 增加两表删除（不触碰 Core 权威数据） |

**未改动**：Rust Core、调度算法、`cloud_outbox.dart`（教学表不进云同步）、`qixue_evidence_retriever.dart`、`openai_compatible_client.dart`。

---

## 2. 判据实现口径（对应批准的十条）

| # | 批准项 | 实现 |
|---|---|---|
| 1 | 路由 v2，保留高自信错误标记与 unknown | `TeachingBand` 九档 + `highConfidenceError` / `keepUnknown` 独立布尔；高自信错误与档位叠加不互斥 |
| 2 | 回溯 ≤10 条有效事件、30 天窗口、严格隔离 | `QixueTeachingContext`：只读 `attemptsInScope(四元组)`；有效事件 = Core `project().evaluated` 中出现的事件；窗口 30 天，取最近 10 条 |
| 3 | 无效上限 3 次，以有效验证失败为据 | `failedValidationCount` 统计 `validation_status='failed'`；讲解次数不参与；`syncValidations` 只认教学后第一条有效事件 |
| 4 | 0.12 仅作初筛；证据须满足相关性 / 来源 / 定位 / 授权 | `QixueTeachingEvidence._rejectReason`：教材需 `bookId+sourceVersion+pdfPage>0` 且覆盖度达标且 `needsReview=false` 且授权开启；题库需 `questionId` 且相关性达标；不凑满 |
| 5 | 复用现有用户数据库，逻辑隔离 | `TeachingEvents` / `TeachingRecall` 建在 `user_data.sqlite`；纳入导出（整库文件级）、导入合并、数据清理；不进云同步 |
| 6 | 无解析题不降档，单独统计 | 档位不看 `explain`；记录 `has_explain` 字段供单独统计 |
| 7 | 无权威判分禁止个性化诊断，保留普通讲解 | `evaluated` 缺失 → `TeachingBand.notGraded`、`personalized=false`；`teach()` 仅在 `plainExplainRequested=true` 时走普通讲解（固定 L2 / 300 字、无错因段） |
| 8 | 首期用户主动触发，复用 B 阶段能力 | `suggest()` 只产出建议与可追溯理由，不调模型；`teach()` 是唯一模型调用点，复用检索器 / 注册表 / Key / 引用 |
| 9 | 即时回忆不写权威事件、不改调度 | `recordRecall` 只写 `TeachingRecall`；测试断言 `qx_attempt` 数量与 `qx_projection` 均不变 |
| 10 | 不改 Rust Core、不实现掌握度、不扩大范围 | 全部改动在 Dart 侧；无掌握度字段；无相关题目检索、无补充检索、无 UI 接入 |

**教材外发许可未决来源的隔离**：后端当前不返回来源级许可字段，因此实现为
① `needs_review=true` 一律隔离；② 教材来源标记 `licenseUnknown=true` 并随教学记录留痕；
③ 教材使用与否完全继承 B 阶段 `ai_third_party_textbook_share`（默认开启）。
**来源级白名单尚未实现**，属待验收项。

---

## 3. 关键实现决策

1. **历史判分只认 Core**：Dart 侧不自行判分。上下文层调用 `QixueCore.project()`（纯函数、不写库）
   取 `evaluated`，既拿到每条事件的 `correct`，也得到「有效事件」口径。
2. **无判分硬门**：`currentEventId` 不在 `evaluated` 中 → `hasEvaluation=false` → 路由返回 `notGraded`，
   不做任何推断（题库中存在 Core 不判分的题型，如填空题）。
3. **累计 mistakes 不参与定档**：定档只看 `recentWrongStreak`；`mistakes` 仅作辅助字段落库。
4. **教材条数是 cap**：按质量降序取用，不足即不足；无达标证据走 `buildEvidencePrompt` 空证据分支。
5. **首期不做补充检索与相关题目**：`maxSupplements=0`、相关题目未实现（`relatedImplemented=false`），
   避免额外消耗教材配额与扩大范围。
6. **输出校验不重试模型**：越界引用编号裁剪、缺段判 `invalid`、空输出判 `invalid`、明显超长判 `invalid`。
7. **失败不重试、不回退内置**：与 B 阶段一致，生成失败记录 `status='failed'` 与错误原因。

---

## 4. 测试

| 文件 | 项数 | 覆盖 |
|---|---|---|
| `test/qixue_teaching_router_test.dart` | 18 | 无判分硬门、unknown 保持、高自信标记、mistakes 不定档、无效上限、cap 与权重 |
| `test/qixue_teaching_context_test.dart` | 8 | 四元组隔离、无判分、连续错误、30 天窗口、10 条上限、复测识别、Core 失败、不可判分题型 |
| `test/qixue_teaching_evidence_test.dart` | 11 | needs_review / 不可定位 / 授权关闭 / 低覆盖隔离、不凑满、cap 截断、来源缺失、空证据、licenseUnknown、无补充检索 |
| `test/qixue_teaching_store_test.dart` | 8 | 建表、唯一键、预算计数、隔离查询、验证标记与失败计数、回忆关联、删除、标记落库 |
| `test/qixue_teaching_service_test.dart` | 10 | 无判分阻断、普通讲解、预算阻断、正常路径、编号裁剪、缺段 invalid、失败不重试、回忆不写权威、验证失败计数、高自信标记 |

复跑命令（含 sqlite 依赖用例所需的 `LD_PRELOAD`）：

```sh
export PATH=/workspace/qixue-lab/toolchain/flutter/bin:$PATH
export LD_PRELOAD=/lib/aarch64-linux-gnu/libsqlite3.so.0
cd /workspace/qixue-lab/src/yibubang
flutter test --no-pub \
  test/qixue_teaching_router_test.dart test/qixue_teaching_context_test.dart \
  test/qixue_teaching_evidence_test.dart test/qixue_teaching_store_test.dart \
  test/qixue_teaching_service_test.dart
# → 55 项全绿
# 与 G0.5 相关 11 个文件合并跑 → 156 项全绿
```

`dart analyze`（新增与修改文件）：`No issues found!`

---

## 5. 未实现（明确留待后续）

| 项 | 说明 |
|---|---|
| UI 入口 | 首期由用户主动触发，需要「建议讲解」提示与讲解展示页；本轮只做服务层 |
| 同章节相关题目 | 计划中的 `relatedCap` 未实现（`relatedImplemented=false`） |
| 补充检索 | 教学路径 `maxSupplements=0`，不额外消耗教材配额 |
| 来源级许可白名单 | 后端无来源级许可字段，当前以 `needs_review` 隔离 + `licenseUnknown` 标记替代 |
| 主题覆盖度判据 | `_effective < maxEvidence` 仍是数量判据（按批准留待后续） |
| 闭卷回忆评分点抽取 | 服务层预留 `scoringPoints` 字段，抽取逻辑未实现 |
| 教学记录云同步 | 明确不接入（本地数据） |

---

## 6. 待验收清单（保留）

| 项 | 状态 |
|---|---|
| 真实错题 | 仍不可得（题库 `user_answer` 全空、设备无奇学用户库）；本轮测试用合成事件 |
| 教材检索质量 | 未实测（教学路径本轮不消耗配额）；可用 `restore` 页码作离线基准 |
| 教学效果 | 无真实数据；A/B 与指标未接入 |
| 既有回归 | 口径外 3 项仍失败（`ai_selection_test` ×2、`ai_search_settings_test` ×1），根因是设置页新增开关，本轮未修 |
| 教材外发许可 | 产品决策未决；当前继承 B 阶段开关 |
| 真机验证 | 未构建（本轮按指示不构建） |

---

## 7. 下一步

1. UI 接入：作答提交后的「建议讲解」提示（显示档位与可追溯理由）+ 讲解展示 + 即时回忆入口；
2. 集中构建真机版本并验收；
3. 视需要修口径外 3 项既有回归。

```
[STATE] 域=C 对象=奇学AI教学机制 已交付=D1_TEACHING_IMPLEMENTATION.md 下一步=UI接入后集中构建真机版本
        载=armed pk=off gate=PASS lk=GO zh=on full=on gr=on
```

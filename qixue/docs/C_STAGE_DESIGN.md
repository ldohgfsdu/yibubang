# C 阶段 · AI 教学机制：能力盘点与方案设计

> **C2 修订（2026-12-09）**：本文件部分条款已被 `C2_DESKTOP_REHEARSAL.md` 取代，以 C2 为准。
>
> | 本文件原条款 | C2 修订 |
> |---|---|
> | §2.2 七档路由（含 R1–R7） | 路由 v2：unknown 保持未知（T0u）、高自信错误独立标记（T4 标记）、累计 `mistakes` 不参与定档（改用 `recent_wrong_streak`）、新增 T7 讲解无效与 `evaluated` 硬门 |
> | §2.4 教材条数 1–2 / 3–5 | 条数改为**上限 cap**，按质量判据取用，不凑满；无达标证据走空证据分支 |
> | §2.5 建议教材外发默认关 | 改为**继承 B 阶段设置与授权**（`ai_third_party_textbook_share`，默认开启），不另设教学开关 |
> | §2.2 日预算自动触发 | 首期**用户主动触发**，系统只给可追溯的「建议讲解」；日 20 次为可配置初始预算 |
> | §2.8 教学记录落独立 `teaching.db` | 改为**复用现有用户数据库**，新增 `TeachingEvents` / `TeachingRecall` 逻辑隔离表 |
> | §2.9 验证与 A/B | 即时闭卷回忆（不写权威事件、不重置复测时间）+ 单学习者内部配对随机、等时、延迟复测、未见变式（RC1.1 §19） |
> | §4 待决策四项 | 已批准，见 C2 §2 |

- 性质：**设计稿，不含实现代码**。C 阶段不改动任何产品代码。
- 冻结基线：G0.5-B r15 = `e45555f`（`artifacts/g0.5-r15.manifest.txt`，APK SHA-256 `ab603640…89bcc9`）。
- 盘点方式：对 `src/yibubang`、`m1racle-study/study-core` 做只读核对；引用 G0.5-B 实测报告 `artifacts/G0.5B_TEXTBOOK_PROBE.md`。
- 证据标注：`[T1]` 本机只读核对源码；`[T0]` 仓库内实测报告；`[未实测]` 尚未验证。

---

## 0. 结论

奇学已经具备「按需取证据 → 第三方生成 → 引用可定位」的能力底座；**缺的不是模型能力，是教学决策层与效果验证闭环**。

C 阶段要设计的机制可以压成一句话：

> 由**本地判据**决定「要不要教、教什么、教多深、用哪些证据」，模型只在判据命中时生成一段**受控格式、带编号引用**的讲解，讲完由**独立复测**验证是否真的有效，无效则降档或关闭。

六段闭环，全部旁路 Core、只读权威状态：

```
①触发(本地,零模型) → ②画像(本地,零模型) → ③路由(本地规则表)
      → ④证据(按需检索) → ⑤生成(唯一模型调用点) → ⑥验证(独立复测,指标回流)
```

---

## 1. 能力盘点

### 1.1 权威状态与规则（AI 绝对不可触碰）

| 项 | 事实 | 证据 |
|---|---|---|
| 作答台账 | `qx_attempt`：`event_id / learner_id / task_id / item_id / item_version / response / confidence / occurred_at_ms / sandbox / payload_hash / committed_at_ms` | `lib/core/qixue/qixue_store.dart:55-67` `[T1]` |
| 调度投影 | `qx_projection`：`due_at_ms / reason / trigger_id / mistakes / updated_at_ms` | `qixue_store.dart:73-85` `[T1]` |
| 自信度词表 | `unknown / certain / uncertain / guess`（四值，写死） | `study-core/src/lib.rs:29` `[T1]` |
| 判分 | `QuestionKey::grade`：单选整数等；多选须集合完全相等；`"unable"→false`；不可解析 → `None`（不计分、不改状态） | `lib.rs:237-277` `[T1]` |
| 调度 | 固定 24h 原题复测；`ReviewReason::from`：错→Wrong，对+uncertain→Uncertain，对+guess→Guess，对+certain/unknown→**撤销**该题复测任务 | `lib.rs:26,320-327,474-488` `[T1]` |
| 错误累计 | `mistakes` 只在答错时 +1，答对**不清零**；条目保留并刷新 review | `lib.rs:493-504` `[T1]` |
| 掌握度 | **不存在**。Core 明确排除能力掌握模型 / FSRS / 知识图谱 / AI 调度 | `lib.rs:8-10` `[T1]` |
| 唯一写入入口 | `QixueAnswerFlow.submit` → 事务 → `insertAttempt / upsertProjection / setMeta` | `qixue_answer_flow.dart:152,271,420,431` `[T1]` |
| AI 写回路径 | **无**。AI 会话只写 `AiSearchSessions / AiSearchTurns`；`docs/AUDIT_review_write_paths.md` 列出的 5 条写入路径均无 AI 来源 | `[T1]` |

**三条对设计有硬影响的规则发现：**

1. **复测事件必须 `task_id` 匹配且 `at_ms >= due_at_ms`（24h），否则整条事件被 Core 丢弃**（`lib.rs:443-453`）`[T1]`。
   → 「讲完立刻复测」无法作为验证手段，任何提前复测都会被权威层静默忽略。
2. **同一题再次以 `practice` 提交**：`counted=false`（不污染分数），但**会刷新该题的 24h 复测计划**（`lib.rs:434-441,463-466,474-488`）`[T1]`。
   → 「教学后同题重做」会改写调度状态，只能由用户主动触发，不能由教学机制自动发起。
3. **`response` 无法解析时事件被完全跳过**，既不判分也不改状态 `[T1]`。教学机制不得对「无判分结果」的提交做任何推断。

### 1.2 可直接复用的资产与链路

| 能力 | 现状 | 证据 |
|---|---|---|
| 教材检索 | 云端 Discovery Engine，页级可定位；每条固定 900 字；每页 10 条 + `next_page_token`；`printed_page` + `pdf_page` + `image_key`（可开原页图）；配额日 200 / 分钟 6 | `G0.5B_TEXTBOOK_PROBE.md` `[T0]`；`textbook_client.dart:157-166` `[T1]` |
| 引用身份 | 去重键 `t:{bookId}\|{sourceVersion}\|{pdfPage}`；题库用 `questionId` | `qixue_evidence_retriever.dart:70-80` `[T1]` |
| 题库 | 本地只读 SQLite；`title / option / answer / explain / type / chapterId / chapterParentId / year / source`；`explain` 为纯文本 | `models/question.dart:70-131` `[T1]` |
| 证据检索器 | `retrieve(query) → (List<QixueEvidence>, QixueRetrievalStats)`；教材 8 / 题目 4 / 总 12；补充 ≤2；单源失败隔离；无缓存 | `qixue_evidence_retriever.dart:139-152,415-520` `[T1]` |
| 证据充分性 | r15 口径：`_effective(collected, query) >= maxEvidence` 即判充分，停止补检索 | `qixue_evidence_retriever.dart:449-462,539-545` `[T1]` |
| 模型调用 | OpenAI 兼容 `POST {baseUrl}/chat/completions`；流式/非流式；30s 建连 / 120s 流；**失败不重试、不回退内置**；`model` 事件前移到发请求之前 | `openai_compatible_client.dart:572-579,595,677,439-467` `[T1]` |
| 模型配置 | `AiModelRegistry` + `AiKeyStore`（secure storage）；单选互斥，无降级链 | `openai_compatible_client.dart:33-46,97-155,843` `[T1]` |
| 事件协议 | `model → phase → citations → retrieval → delta → usage → answer → done` / `error` | `[T1]` |
| 提交后钩子 | `QixueAnswerPanel.onCommitted(SubmitOutcome, rawResponse)` 已存在；`SubmitOutcome` 含本次判分与 `allowFeedback` | `qixue_answer_panel.dart:33`；`qixue_answer_flow.dart:55,396-409` `[T1]` |

### 1.3 缺口清单（逐项对照教学闭环所需）

| 闭环所需 | 现状 | 缺口性质 | 处置建议 |
|---|---|---|---|
| 本次对错 | `evaluated[event_id].correct` | 齐备 | 直接用 |
| 自信度 | `qx_attempt.confidence` 四值 | 齐备 | 直接用 |
| 历史错误次数 | `qx_projection.mistakes`（不清零） | 齐备 | 直接用 |
| 是否复测 | `task_id` 前缀 `review:v1:` | 齐备 | 直接用 |
| 错误模式（选了哪个错项） | `response` 为索引串，可解析；选项文本在题库 | 可派生 | 本地解析，不改 Core |
| 答题用时 | **无**（只有 `occurred_at_ms`） | 缺采集 | 可选：UI 层记展示时刻，落教学表，**不进 Core 输入** |
| 知识点 / 主题 | 题目有 `chapterId`；教材**无章节树**；证据不带章节 | 结构性缺口 | 主题覆盖度先在题目侧做，教材侧用「书名+页」术语覆盖 |
| 结构化解析 | `explain` 纯文本；无难度字段 | 缺口 | C 阶段不改；深度由档位决定而非题目难度 |
| 结构化模型输出 | 客户端无 `tools` / `response_format`，请求体只有 `model/messages/stream/temperature` | 缺口 | 用**分段标记文本协议** + 本地校验，不依赖 JSON schema |
| 检索缓存 | **无**，每轮重检索并消耗配额 | 缺口 | 教学路径每档限 1 次教材检索；本地题库零配额 |
| 预算 / 幂等 | 第三方额度返回 `-1`；`request_id` 未写入请求体 | 缺口 | 本地日预算 + 教学表唯一键幂等 |
| 外发许可 | `ai_third_party_textbook_share` **默认 true**，而探针结论是「响应无任何可外发标记，需产品决策」 | 冲突 | 列为决策项；教学路径建议默认**不发教材** |
| 教学后验证通道 | 提前复测被 Core 丢弃；无独立验证题机制 | 结构性缺口 | 只能用「同章节新题」与「到期复测」两类信号（见 §2.9） |

### 1.4 验收判据：凭什么说这不是「聊天 + 个人历史」

后续每一版实现都必须同时满足这六条，缺一条即视为退回普通聊天：

1. **触发由本地判据决定**，不由用户是否提问决定；
2. **上下文是白名单最小集**，不是聊天历史窗口；
3. **证据配方由档位决定**，不是「顺手检索一下」；
4. **讲解深度由档位与既往讲解效果决定**，不由用户自由发挥；
5. **有验证闭环与门禁**，效果不达标可被证伪并降档；
6. **有预算与抑制规则**，可长期运行而不每题调用。

---

## 2. 机制设计

### 2.1 六段闭环与职责边界

| 段 | 运行环境 | 是否调模型 | 读写 |
|---|---|---|---|
| ① 触发 | 本地 | 否 | 只读 `qx_attempt` / `qx_projection` |
| ② 画像 | 本地 | 否 | 只读 Core + 题库元数据；派生结果落教学表 |
| ③ 路由 | 本地规则表 | 否 | 纯函数 |
| ④ 证据 | 本地题库 +（可选）云端教材 | 否 | 只读检索 |
| ⑤ 生成 | 第三方模型 | **是，唯一调用点** | 只写教学表 |
| ⑥ 验证 | 本地 | 否 | 只读 Core 后续事件；写指标表 |

### 2.2 触发器（本地判据，零模型）

档位按「更严重者优先」顺序判定，命中即停：

| 档 | 判据（本地可算） | 教学动作 | 深度 |
|---|---|---|---|
| R7 复测仍错 | `!correct && task_id` 以 `review:v1:` 开头 | 换讲法 + 补前置/相关知识 | L3 |
| R6 反复答错 | `!correct && mistakes >= 2`（非复测） | 分析持续错误模式 | L3 |
| R5 高自信答错 | `!correct && confidence == certain` | 重点纠正错误认知 | L3 |
| R4 首次答错 | `!correct`（其余情况） | 解释错误与正确依据 | L2 |
| R3 蒙对 | `correct && confidence == guess` | 补足推理过程 | L2 |
| R2 模糊答对 | `correct && confidence == uncertain` | 巩固关键判断依据 | L1 |
| R1 确定答对 | `correct && confidence ∈ {certain, unknown}` | **不教学** | — |

判据伪码（设计稿，非实现）：

```
onCommitted(outcome, attempt, projection):
  if outcome.sandbox or not outcome.allowFeedback: return        # 沙箱/未提交成功不教学
  ev = outcome.evaluated[attempt.event_id]; if ev == null: return  # 无判分结果不推断
  isReview = attempt.task_id.startsWith("review:v1:")
  band = route(ev.correct, attempt.confidence, projection.mistakes, isReview)
  if band == R1: return
  if not passesGuards(band, attempt, teachingLog): return        # 抑制规则
  plan = buildPlan(band, itemMeta, history)                      # 动作/深度/证据配方
  evidence = retrieve(plan)                                      # ④
  text = generate(plan, evidence, minimalContext)                # ⑤ 唯一模型调用
  persistTeaching(...)                                           # 只写教学表
```

**抑制规则（避免每题都调）：**

| 规则 | 判据 | 行为 |
|---|---|---|
| 幂等 | 教学表唯一键 `(event_id)` | 已生成过则不重复调用 |
| 冷却 | 同 `item_id` 24h 内已生成，且档位未上升 | 不调用，改为「回看上次讲解」 |
| 指纹去重 | 同 `(chapterId, 错误选项, band)` 已讲过 | 不调用，提示回看 |
| 日预算 | 本地计数，默认 20 次/日（可配） | 超额只显示题库解析；按权重优先（见 §2.4） |
| 教材配额保护 | 当日教材剩余 < 20 | R2/R3/R4 不取教材证据 |
| 失败不重试 | 模型/网络失败 | 不阻塞作答，显示解析 + 「稍后讲解」入口（沿用现有不重试原则） |

### 2.3 教学画像（只读派生，不新增权威字段）

每次触发在教学表里落一份快照，字段全部来自只读派生：

| 字段 | 来源 |
|---|---|
| `band` / `action` / `depth` | §2.2 路由 |
| `correct` / `confidence` | 本次 `evaluated` + `qx_attempt` |
| `mistakes` | `qx_projection.mistakes` |
| `is_review` / `trigger_id` | `task_id` 前缀 + `qx_projection.trigger_id` |
| `picked_indices` / `answer_indices` | 解析 `response` 与题库 `answer` |
| `wrong_option_text` | 题库 `option` JSON 取被选项文本（截断 120 字） |
| `error_pattern` | 同章节近 30 天错题的错误选项聚类，≤3 条，每条 ≤60 字 |
| `taught_count` | 教学表：同 `item_id` / 同指纹历史讲解次数 |
| `last_taught_outcome` | 教学表：上次讲解后该题到期复测是否答对 |

**深度选择不是「讲过还错就加长」**：`taught_count >= 1` 且上次无效时，换讲法（判据 → 机制 → 类比 → 步骤化），而不是升字数。

### 2.4 路由表：动作 × 深度 × 证据配方 × 预算权重

| 档 | 深度 | 字数上限 | 题库解析 | 教材条数 | 相关题目 | 补充检索 | 预算权重 |
|---|---|---|---|---|---|---|---|
| R1 | — | 0 | 0 | 0 | 0 | 否 | 0 |
| R2 | L1 | 80 | 必取 1 | 0 | 0 | 否 | 1 |
| R3 | L2 | 300 | 必取 1 | 1 | 0 | 否 | 2 |
| R4 | L2 | 300 | 必取 1 | 1–2 | 0 | 允许 ≤1 | 3 |
| R5 | L3 | 800 | 必取 1 | **3–5** | 0 | 允许 ≤2 | 5 |
| R6 | L3 | 800 | 必取 1 | 3 | 2–3（同章节） | 允许 ≤2 | 4 |
| R7 | L3 | 800 | 必取 1 | **3–5** | 3（同章节 + 前置） | 允许 ≤2 | 5 |

- 教材 3–5 条的依据：探针实测「临床推理型 top3 全偏」`[T0]`，必须多取并让模型自判，不能只取 top1。
- 题库解析是本地 SQLite，**零配额、零网络**，因此除 R1 外必取。
- 相关题目走现有 `LIKE` 检索（`question_search_repository.dart:141-190`），限同 `chapterId`，条数硬顶 3。

### 2.5 最小必要上下文（外发白名单 / 黑名单）

**允许外发：**

| 字段 | 限制 |
|---|---|
| 题干 | 截断 400 字 |
| 选项文本 | 全量（≤8 项，每项 ≤120 字） |
| 正确答案与学习者所选项 | 索引 + 文本 |
| 本次对错、`confidence` 词表值、`mistakes` 计数 | 原值 |
| 错误模式摘要 | ≤3 条，每条 ≤60 字 |
| 教学动作 / 深度 / 字数上限 | 档位值 |
| 证据片段 | 编号 + 来源 + 900 字片段 |

**禁止外发：**

`learner_id`（用会话内假名）、`event_id`（用局部序号）、精确时间戳（只发「3 天前」这类相对间隔）、完整作答历史、笔记 / 评论全文、其他科目与题库数据、设备标识、题库与教材的内部 ID 原文（可发哈希）。

**教材片段外发**单独受 `ai_third_party_textbook_share` 控制；建议教学路径默认关闭，只发题库解析 + 个人记录，待产品决策（见 §4）。

### 2.6 提示词与输出契约

客户端无结构化输出能力，因此用**分段标记文本协议** + 本地校验：

```
【判据】      一句话给出该题的核心判断依据（≤80 字）
【你的选择错在哪】  针对学习者所选项说明错因（答对时改为【你为什么对】）
【正确依据】  逐条给依据，每条后标 [n]
【鉴别】      仅 L3：易混概念对比
【下一步】    一句话行动建议（不得指定具体题目 ID）
```

规则（写入提示词）：
1. 只使用注入的证据；无依据时写「无教材依据」，禁止编造页码与编号；
2. 每个结论后标 `[n]`，`n` 必须来自注入证据编号；
3. 先说错因，再给依据，不复述题干；
4. 超字数上限时优先保留【判据】与【你的选择错在哪】。

本地校验器（不重试模型）：
- 引用编号越界 → 裁剪该编号并保留正文；
- 缺段 → 按缺段降级显示（缺【判据】则整条降级为「仅解析」）；
- 输出为空或含编造页码特征 → 标记 `status=invalid`，不展示。

### 2.7 证据策略与配额

| 项 | 规则 |
|---|---|
| 教材检索次数 | 每档最多 1 次（r15 口径：首次充分则 `supplement_rounds=0`）；不足时 ≤2 次 |
| 教材配额 | 日 200 / 分钟 6（内置额度，与第三方额度无关）；教学路径预留 20 次缓冲 |
| 题库检索 | 本地，零配额；`maxQuestionEvidence` 硬顶 12 |
| 排序 | 教材保持服务端顺序、不做二次初筛（E6b 已锁）；题库保留 `minRelevance` 初筛 |
| 缓存 | 教学路径按 `(item_id, band, evidence_fingerprint)` 缓存证据，命中则不重复检索 |
| 失败隔离 | 教材失败不阻断题库；全失败则走空证据分支（声明无依据、禁编造） |
| 主题覆盖度 | **留 D 阶段**：把 `_effective < maxEvidence` 的「数量判据」换成「要点覆盖判据」，要点集来自题干术语 + 章节 + 解析术语；教材侧无章节树，先用书名+页的术语覆盖近似 |

### 2.8 权威边界与存储

| 约束 | 落点 |
|---|---|
| 不写 `qx_attempt` / `qx_projection` | 教学机制只读 Core |
| 不改判分与调度 | 不调用 `insertAttempt / upsertProjection / grade / project_training` |
| 不新增掌握度字段 | 指标一律只读派生 |
| 不写 `SpacedReviewItem` / `Question.status` / `collection` / `cut_question` | 教学记录独立 |
| 教学记录落**独立 SQLite**（`teaching.db`） | 避免触碰 Core schema 与冻结基线 |
| 「下一步题目」只作 UI 建议 | 实际出题仍由 Core 队列与 `DailyReviewService.buildQixueDueSession`（只读编排）决定 |
| 挂载点 | `QixueAnswerFlow.submit` 事务提交之后的旁路回调；`QixueAnswerPanel.onCommitted` 已是现成入口 |

`teaching.db` 建议字段（设计稿）：
`teaching_id / event_id(唯一) / learner_id / item_id / bank_id / chapter_id / band / action / depth / picked_indices / answer_indices / mistakes / confidence / correct / evidence_ids / evidence_chars / prompt_chars / output_text / citations / status / model_config_id / model_id / tokens / latency_ms / ab_bucket / created_at_ms`

### 2.9 效果验证与门禁（价值衡量）

**可用的验证信号（受 §1.1 三条规则约束）：**

| 信号 | 可得性 | 用途 |
|---|---|---|
| 教学后同题**到期**复测（24h 后 Core review 事件） | 可得 | 纠错效率 |
| 教学后同章节**新题**（practice 新题，`counted=true`） | 可得 | 迁移 / 未见题表现 |
| 7 / 30 天同章节复测正确率 | 可得 | 延迟保持率 |
| 提前复测 | **不可得**（被 Core 丢弃） | — |
| 教学后同题立即重做 | 会**改写复测计划**，只能用户主动 | 仅作辅助信号，不进主指标 |

**指标定义：**

| 指标 | 定义 |
|---|---|
| 纠错效率 | 教学组「到期复测正确率」− 同 `mistakes` 层对照组「到期复测正确率」 |
| 迁移增益 | 教学组「后续 3 道同章节新题正确率」− 对照组 |
| 延迟保持率 | 7 / 30 天同章节复测正确率差 |
| 成本 | 每千题模型调用次数、平均 token、教材配额消耗、P95 延迟 |
| 无效率 | `status=invalid` + 用户主动关闭讲解的比例 |

**门禁（效果驱动，不是回答长度驱动）：**

- 分流：按 `learner_id` 稳定哈希分教学组 / 对照组；对照组只显示题库解析。
- 达标线：某档位纠错效率显著为正（样本量与显著性在 E 阶段定），否则该档**降级或关闭**（先降深度，再降触发频率，最后关闭）。
- 对照组保护：建议采用「延迟教学」——对照组在复测仍错时补讲，避免用户实质受损（需决策，见 §4）。

---

## 3. 风险与未验证项

| 项 | 状态 | 影响 |
|---|---|---|
| r15「101 项测试全绿」 | **已独立核验**：11 文件 `+101 All tests passed`、exit=0（§6.1） | 基线可信度 |
| 教材检索临床推理型 top1 偏离 | 已实测 `[T0]` | R5/R7 强制取 3–5 条 |
| 教材 `edition` / `isbn` 为空 | 已实测 `[T0]` | 引用只能显示「书名 + 印刷页 + PDF 页」，不编造版次 |
| 教材外发许可 | 未决；代码默认 `true` 与探针结论冲突 | 教学路径建议默认关 |
| 无结构化输出 | 事实 `[T1]` | 文本协议解析风险，需提示词回归集 |
| 真实题库规模与检索质量 | `[未实测]`（仓库内无真实题库文件） | R6/R7 的「相关题目」质量待验 |
| 教材无章节树 / 知识点 | 事实 `[T1]` | 主题覆盖度只能在题目侧做 |
| 第三方模型指令遵循差异 | `[未实测]` | 需固定评测集（每档 5–10 例） |
| 剩余设置验证 | 未完成；本轮定位到具体项：口径外既有测试回归 3 项，根因是设置页新增「第三方模型使用云端教材」开关（§6.2） | 不阻断 C 阶段设计，但需在 D 阶段闭环 |

---

## 4. 待决策项（需要你拍板）

| # | 决策 | 选项 | 我的建议 |
|---|---|---|---|
| 1 | 教学路径是否默认外发教材片段 | A 默认关，只发题库解析 + 个人记录；B 保持现状默认开 | **A**，直到外发许可有产品结论 |
| 2 | 日预算与权重 | 默认 20 次/日，权重 R5/R7=5、R6=4、R4=3、R3=2、R2=1 | 采用默认，E 阶段按成本回调 |
| 3 | 教学记录存储 | A 独立 `teaching.db`；B 并入 `qixue.db` 新表 | **A**，不触碰 Core schema |
| 4 | A/B 对照组 | A 延迟教学（复测仍错时补讲）；B 纯对照 | **A**，避免对照组用户受损 |

---

## 5. 分期建议

| 阶段 | 内容 | 产出 |
|---|---|---|
| C-1 | 能力盘点（本文件） | 本文档 |
| C-2 | 判据与阈值桌面推演：取 20–30 道真实错题，按 §2.2/§2.4 逐题走一遍路由，看档位与证据配方是否合理 | 推演记录 + 阈值修订 |
| C-3 | 提示词回归集：每档 5–10 例固定输入，锁定输出契约 | 评测集 + 判据 |
| D-1 | 旁路钩子 + `teaching.db` + 抑制规则 | 可跑通触发，不调模型 |
| D-2 | 证据配方与缓存 | 按档取证据 |
| D-3 | 生成、输出校验、降级 | 端到端可讲 |
| D-4 | 主题覆盖度改造（替换 `_effective < maxEvidence`） | 检索充分性判据升级 |
| E-1 | 指标、A/B、门禁 | 效果可证伪 |

---

## 6. 本轮独立核验记录（只读复跑，未改动任何代码）

环境：`/workspace/qixue-lab/toolchain/flutter/bin/flutter`（Linux arm64 chroot），`flutter test --no-pub`。

### 6.1 G0.5 口径（11 个测试文件）

| 项 | 结果 |
|---|---|
| 文件 | `qixue_evidence_retriever` / `_integration` / `_questionbank_terms` / `_trace` / `qixue_textbook_citation` / `qixue_third_party_alignment` / `qixue_production_retriever` / `qixue_production_wiring` / `ai_router_gateway` / `ai_model_registry` / `ai_custom_model_form` |
| 结果 | `+101  All tests passed!`，exit=0 |
| 判定 | 与开发端「11 个测试文件 101 项全绿」一致，r15 基线已独立核验 |

### 6.2 口径外 3 个文件（设置页相关）

| 项 | 结果 |
|---|---|
| 文件 | `ai_search_settings_test` / `ai_model_selection_test` / `ai_selection_test` |
| 结果 | `+8 -3` |
| 失败 1 | `ai_search_settings_test`：`expect(values(), [true, true])` 实际 `[true, true, true]`（:308） |
| 失败 2/3 | `ai_selection_test`：`findsNWidgets(7)` 实际 8 个 `IconTile`（两处） |
| 根因 | `0320806`（r14 第一批）在 `lib/widgets/ai_search_settings.dart` 新增 `IconTile(label: '第三方模型使用云端教材', trailing: Switch(...))`；`IconTile` 由 7 → 8、`Switch` 由 2 → 3（与 `fd0cde1` 对比确认）。这两个测试文件最后修改于 G0.5 之前（`a1269c3` / `814a20d`），期望值未同步 |
| 判定 | 真实回归，不是环境问题：G0.5 改动使口径外既有测试失败 3 项。它正落在「剩余设置验证」待验收项内，建议 D 阶段一并处理（更新期望值或复核该开关的默认与文案） |

### 6.3 环境注记（避免误判）

本机 `flutter_tester` 缺 sqlite3 native assets，未设 `LD_PRELOAD` 时 `sqflite_common_ffi` 报 `undefined symbol: sqlite3_initialize`，会让 DB 依赖用例假失败（首轮因此多出 3 项失败）。复跑时使用 `LD_PRELOAD=/lib/aarch64-linux-gnu/libsqlite3.so.0` 后，仅剩 §6.2 的 3 项真实失败。


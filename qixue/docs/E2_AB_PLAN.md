# E-2 · 真实模型回答质量 A/B 对照（设计与就绪状态）

- 性质：评测设计与工具就绪。**本轮未执行真实生成**（缺第三方模型凭据 + 教材外发许可待确认）。
- 上游：E-1 检索质量优化（重排序 + 充分性选取，已认可保留）。
- 约束：暂缓改后端、扩展接口字段、新建检索引擎、多模态。

---

## 0. 结论

A/B 所需的**评测集、两套固定证据、生成脚本、评分脚本、报告脚本全部就绪**，
只差两件事：**第三方模型凭据** 与 **教材外发许可的明确确认**。

---

## 1. 评测设计

| 项 | 固定 | 变量 |
|---|---|---|
| 模型 | `AB_MODEL`（同一模型跑两套） | — |
| 生成参数 | `temperature`（默认 0.2）、非流式 | — |
| 提示词 | system 教学提示词 + 引用规则 + 输出契约 | — |
| 候选证据 | 每个 query 的同一候选池（真实教材 + 真实题库） | — |
| **证据筛选** | — | **baseline 旧筛选 / optimized 新筛选** |

- baseline：教材服务端顺序前 8 + 题库检索顺序前 4（共 ≤12）
- optimized：学科相关性重排序 + 充分性选取（充分即停）

---

## 2. 评测集（16 query，覆盖五类教学意图）

| 类别 | 数量 | query |
|---|---|---|
| 基础概念 | 2 | q07 磷脂双分子层、q11 内环境稳态 |
| 机制 | 3 | q04 凝血途径、q12 心肌动作电位、q16 骨折愈合 |
| 鉴别诊断 | 3 | q03 心包炎体征、q06 IDA vs ACD、q13 阑尾炎 vs 穿孔 |
| 临床病例 | 2 | q05 张力性气胸、q14 糖尿病酮症酸中毒 |
| 考试考点 | 6 | q01 负反馈、q02 红细胞代谢、q08 慢性肝炎、q09 小儿体重、q10 临床试验分期、q15 糖酵解 |

数据来源：

- **教材候选**：生产后端 `/v1/textbooks/search` 真实检索（`collect.py`，16 query 共 159 条，配额记录在 `raw/*.json`）
- **题库候选**：本地真实题库（16 万题）按 `searchWithTerms` **同口径复现**检索（`collect_questionbank.py`），
  非 App 内真实检索（设备上 App 数据目录不可读）

自动推断的教学意图（`intent`）与人工标注类别（`category`）分开记录，便于分层对比。

---

## 3. 两套固定证据（已导出）

```sh
export PATH=/workspace/qixue-lab/toolchain/flutter/bin:$PATH
cd /workspace/qixue-lab/src/yibubang
flutter test --no-pub test/qixue_ab_export_test.dart
# → artifacts/evidence_eval/ab/evidence/<qid>.json 与 ab/manifest.json
```

当前参数下的导出结果：**baseline 共 187 条，optimized 共 64 条**（每题 4 条，全部判为充分）。

实验参数**不固化**，全部可通过环境变量覆盖：

| 参数 | 环境变量 | 当前值 |
|---|---|---|
| 教材上限 | `AB_MAX_TEXTBOOK` | 8 |
| 题库上限 | `AB_MAX_QUESTION` | 4 |
| 总上限 | `AB_MAX_TOTAL` | 12 |
| 无考查点时最少达标条数 | `AB_MIN_QUALIFIED` | 4 |
| 要点覆盖下限 | `AB_COVERAGE_FLOOR` | 0.6 |
| 片段相关性下限 | `AB_SNIPPET_FLOOR` | 0.12 |
| 权重 | `AB_W_SNIPPET` / `AB_W_PAGE` / `AB_W_SUBJECT` / `AB_W_INTENT` / `AB_W_CONTINUITY` / `AB_W_QUESTION` | 0.35 / 0.20 / 0.20 / 0.10 / 0.10 / 0.05 |

---

## 4. 运行（需要凭据）

```sh
cd /workspace/qixue-lab/artifacts/evidence_eval
export AB_BASE_URL=https://api.example.com/v1
export AB_API_KEY=sk-...          # 不写入任何文件
export AB_MODEL=gpt-4o-mini
export AB_TEMPERATURE=0.2         # 可选
python3 ab_run.py                 # 16 query × 2 方案 = 32 次生成，失败不重试、可断点续跑
python3 ab_score.py               # 规则指标 + 可选模型评分 → ab/report.md
```

可选独立评分模型：`AB_JUDGE_MODEL`（默认同 `AB_MODEL`；**同模型自评存在偏差**，报告里会标注）。

---

## 5. 评分维度

### 规则指标（无需模型）

| 指标 | 含义 |
|---|---|
| `citation_valid` | 回答中的 `[n]` 是否全部落在 1..证据条数 内（越界即编造风险） |
| `citation_count` / `citation_coverage` | 被引用编号数 / 证据条数 |
| `structure_ok` | 是否含【判据】【正确依据】【下一步】 |
| `no_evidence_claim` | 证据为空时是否声明「无教材依据」 |
| `answer_chars` / `prompt_tokens` / `completion_tokens` / `total_tokens` / `elapsed_ms` | Token 消耗与生成耗时 |

### 模型评分（可选）

医学准确性、教学清晰度、证据覆盖，各 1–5 分，judge 提示词固定、`temperature=0`。

---

## 6. 未执行原因

1. **缺第三方模型凭据**：工作区与设备上均无可用 key（App 的 key 在安全存储，设备数据目录对当前 root 视图不可见）。
2. **教材外发许可待确认**：A/B 会把真实教材片段（900 字/条）发送给外部模型，
   这属于教材外发许可范畴。**检索性能测试不能替代授权判断**，需独立确认后才运行。


---

## 9. 本轮调整（2026-12-09 追加）

### 9.1 生成模型

指定 **miku · DeepSeek-Flash-1017**（配置名 `miku`，模型 ID `DeepSeek-Flash-1017`）。
凭据由执行环境提供：**不提取安全存储中的密钥、不写入仓库**。

### 9.2 证据范围：教材隔离，题库替代实验

- 教材外发许可未确认，且后端**没有来源级许可字段**，无法区分哪些教材已获许可 → **教材证据整体隔离**。
- 题库为本地资产，B 阶段已允许题库证据外发 → 用作**授权资料替代实验**。
- 导出范围由 `AB_EVIDENCE_SCOPE` 控制：默认 `question_only`；确认教材许可后可设
  `textbook+question` 重跑，无需改代码。

重导出结果（`question_only`）：16 题、baseline 59 条 / optimized 59 条，
**13/16 题的证据集合或顺序与 baseline 不同**（q02、q08、q10 候选少或同分，顺序一致）。
每题在导出文件里记录 `isolated_textbook_count`（被隔离的教材条数）。

### 9.3 记录项扩展

每条运行记录（`ab/runs/<qid>_<variant>.json`）包含：

| 项 | 字段 |
|---|---|
| 实际输入 | `input.system`、`input.user`（全文）、`prompt_chars` |
| 实际输出 | `answer`、`reasoning_content` |
| Token | `prompt_tokens`、`completion_tokens`、`total_tokens`、`reasoning_tokens`、`prompt_cache_hit_tokens`、`usage`（原始全字段） |
| 耗时 | `elapsed_ms` |
| 费用 | `cost` + `cost_source`（`provider` / `computed` / `unconfigured`） |

费用口径：优先用服务商返回的 `cost`/`total_cost`；否则按 `AB_PRICE_IN`/`AB_PRICE_OUT`
（元/百万 Token）计算；两者都没有时记 `null`，**不编造**。

### 9.4 不调用模型评分

主观维度（医学准确性、教学清晰度、知识覆盖、引用准确性）改为**人工盲评**：

```sh
python3 ab_blind.py
# → ab/blind_review.md（每题两份回答，X/Y 随机分配，方案标签隐藏，附各自证据清单）
#   ab/blind_key.json（解盲映射，评完再看）
#   ab/blind_scores_template.csv（评分表）
```

随机种子固定 `20261209`，可复现。规则指标与计量由 `ab_metrics.py` 汇总（不调用模型）。

### 9.5 当前状态：未执行

执行环境**没有配置凭据**（Linux 与 Android 两侧环境变量均无 `AB_*`/`API_KEY`，
无 `.env` 文件），且 miku 的 `base_url` 在 App 配置内、设备数据目录对当前 root 视图不可见。
因此 32 次生成尚未启动。

配置后执行：

```sh
cd /workspace/qixue-lab/artifacts/evidence_eval
export AB_BASE_URL=<miku 的 OpenAI 兼容地址>
export AB_API_KEY=<在执行环境直接配置，不写入仓库>
export AB_MODEL=DeepSeek-Flash-1017
export AB_TEMPERATURE=0.2
export AB_PRICE_IN=<元/百万输入 Token>   # 可选，用于计算费用
export AB_PRICE_OUT=<元/百万输出 Token>  # 可选
python3 ab_run.py      # 16 × 2 = 32 次生成，失败不重试、可断点续跑
python3 ab_metrics.py  # 计量与规则指标 → ab/metrics.md
python3 ab_blind.py    # 人工盲评文档 → ab/blind_review.md
```

---

## 7. 收口条件

确认回答质量改善后：

1. 收口本次检索优化（保留当前重排序方案，参数按 A/B 结果定稿）；
2. 恢复 G0.5-C 个性化教学 UI 接入；
3. 集中构建真机版本并验收。

```
[STATE] 域=C 对象=奇学A/B回答质量 已交付=E2_AB_PLAN.md 下一步=取得模型凭据与外发许可确认后执行A/B
        载=armed pk=off gate=PASS lk=GO zh=on full=on gr=on
```

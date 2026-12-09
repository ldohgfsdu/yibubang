# E-1 · AI 检索质量专项优化（检索后证据处理）

- 性质：实现记录。**未重建检索基础设施，未改 Rust Core，未改刷题 UI。**
- 冻结基线：G0.5-B r15（`e45555f`）；规范：V1.1 RC1.1。
- 证据来源：用户提供的 12 张真机截图 + 本轮新采集的真实检索评测集。

---

## 0. 结论

现有医不帮检索**能准确命中核心教材章节，原文定位正常**（截图证实：PDF 页 / 书页双页码、章节标题、页图均可读）。
问题集中在**检索后的证据处理**：教材证据在客户端 `relevance` 恒为 1、顺序完全由服务端决定，
跨学科资料与核心教材混排；充分性用「条数 ≥ 预算」判断，容易为填满预算而多取。

本轮新增重排序与充分性选取层，真实评测集（10 query / 99 条真实证据）对比：

| 指标 | baseline | optimized | 变化 |
|---|---|---|---|
| 核心教材首位命中 | 80% | **100%** | +20pp |
| 核心教材占比 | 65% | **95%** | +30pp |
| 跨学科噪声条数 | 2.60 | **0.20** | −2.40 |
| 注入字数（Token 代理） | 7119 | **3600** | −49% |
| 证据条数 | 8.00 | 4.00 | −4.00 |
| 检索配额消耗 | 1 次/query | 1 次/query | 不变（未改检索） |

`q07 磷脂双分子层`、`q10 临床试验分期` 由「首位未命中核心教材」变为命中。

---

## 1. 截图证据（用户提供的真机原页）

同一「血液循环 / 负反馈」主题命中的 8 个教材原页：

| 教材 | 章节（页图可见） | 书页 / PDF 页 |
|---|---|---|
| 生理学 | 第四章 血液循环 · 第一节 心脏的泵血功能 | 85 / 112 |
| 医学物理学 | 第五章 血液在循环系统中的流动 | 40 / 71 |
| 医学影像学 | 第五章 循环系统 | 140 / 169 |
| 组织学与胚胎学 | 第四章 血液和淋巴组织及血液的免疫功能 | 251 / 280 |
| 医学物理学 | 第四章 流体运动 | 42 / 73 |
| 生理学 | 第五章 器官循环 | 141 / 168 |
| 医学物理学 | 第三章 液体的表面现象 | 41 / 72 |
| 病理学 | 第三章 局部血液循环障碍 · 第一节 充血和淤血 | 45 / 76 |

**结论**：检索本身没问题（章节、原页、页码都对），但**跨学科资料（医学物理学 / 组织学 / 影像学）与核心教材（生理学）混排**，
这正是本轮要解决的重排序问题。另一张截图显示内置 AI 对「内源性与外源性凝血途径」给出高质量对比表，
说明生成侧无需改动。

---

## 2. 八条要求的落地

| # | 要求 | 实现 |
|---|---|---|
| 1 | 按教学意图与学科相关性重排序 | `QixueEvidenceReranker.rerank`：片段相关性 0.35 + 页面代理 0.20 + 学科 0.20 + 意图 0.10 + 相邻页/章节簇 0.10 + 题库考查内容 0.05 |
| 2 | 核心教材、直接相关章节优先，跨学科按需补充 | 学科分：核心教材 1.0 / 相关学科 0.6 / 跨学科 0.3 / 无提示 0.5；选取顺序 core → 题库 → related → cross，跨学科最后且仅在不足时补 |
| 3 | 题库相关性看实际考查内容 | `_questionFit`：答案/选项术语命中 + 解析中的「（X对）/（X错）」判断结构 + 考查点覆盖，不再只看关键词重合 |
| 4 | 证据充分即停止，不填满 12 条 | `select` 逐条取、逐条判充分：有考查点时「达标 ≥2 且覆盖 ≥0.6」即停；无考查点时「达标 ≥4 且核心 ≥2」即停 |
| 5 | 区分页面整体相关性与注入片段相关性 | 明确区分并如实标记：后端 `search_snippet` 只外发 900 字窗口，**整页文本不外发**，客户端无法算页面级相关性 → `pageTextAvailable=false`，`page` 分用 title+snippet 作代理并写入 `reasons` |
| 6 | 研究元数据能否支持章节级检索与相邻页关联 | 见 §3 |
| 7 | 保留图表理解扩展空间，不新增 OCR/多模态 | items 已含 `image_key` + `page_width/page_height`，`page()` 可取原页图；本轮只预留位，不实现图表解析 |
| 8 | 建立小规模真实检索评测集并比较 | 见 §4（10 query 真实检索，baseline vs optimized 五项指标） |

**未改**：检索词、检索次数、检索引擎、教材网关、题库 SQL、Core、刷题 UI。

---

## 3. 元数据研究结论（要求 6）

### 3.1 现有字段（`/v1/textbooks/search` 返回）

`book_id / book_title / source_version / edition / isbn / image_key / kind / needs_review /
number / page_count / page_height / page_width / pdf_page / printed_page / question_id /
snippet / source_ids / title`

- `title` 实际是 **「书名 · PDF第N页」**，**不含章节名**。
- **无 `page_end`、无 `section_title`、无 heading 层级**。
- `printed_page` 可能为空（q02 首条即空），此时引用只能显示 PDF 页。
- `edition` / `isbn` 全部为空（与 G0.5-B 探针一致）。

### 3.2 章节级检索

**当前不支持。** 章节标题只存在于 OCR 文本里（snippet 开头可见「第一章 绪 论」），元数据没有章节字段。

可行路径（均不重建检索引擎）：

| 方案 | 代价 | 说明 |
|---|---|---|
| A. 后端响应补 `section_title` | 构建期从 OCR blocks 提取标题层级，**需重建索引** | 最彻底，但超出本轮范围 |
| B. 客户端从 snippet 弱识别章节 | 已可做（正则 `第X章/第X节`） | 本轮已用于章节簇判定 |
| C. 后端响应补 `page_end` | 仅响应字段扩展 | 可让片段跨页、避免同页重复 |

### 3.3 相邻页关联

**可做，已实现**：同 `book_id + source_version` 且 `pdf_page` 相差 ≤ 1 视为同簇，簇内成员获得 continuity 加成
（2 个以上邻居 1.0，1 个邻居 0.6）。注意必须用 `pdf_page` 而非 `printed_page`（书页与 PDF 页差异大，且可能为空）。

### 3.4 建议后端补的三个响应字段（不重建检索）

1. `page_end`：片段覆盖的结束页；
2. `section_title`：若索引中已有标题层级则透传；
3. `page_text_len` 或 `match_count`：整页命中统计，用于真正的「页面整体相关性」。

---

## 4. 真实检索评测集（要求 8）

### 4.1 采集

```sh
cd /workspace/qixue-lab/artifacts/evidence_eval
python3 collect.py     # 10 个 query，消耗 10 次教材检索配额（日 200 / 分钟 6）
```

- 身份：评测专用随机设备（后端自助注册 `POST /v1/devices`），不冒充真实用户。
- 产物：`catalog.json`（70 本教材）、`raw/q01..q10.json`（99 条真实证据）、`manifest.json`。
- 配额记录：199 → 190。

### 4.2 对比

```sh
export PATH=/workspace/qixue-lab/toolchain/flutter/bin:$PATH
cd /workspace/qixue-lab/src/yibubang
flutter test --no-pub test/qixue_evidence_eval_test.dart
# 产出 artifacts/evidence_eval/report.md 与 report.json
```

对比口径：baseline = 服务端顺序 + 教材上限 8；optimized = 重排序 + 充分性选取。
指标：核心教材首位命中、核心教材占比、跨学科噪声、注入字数、证据条数、检索配额。

### 4.3 逐题结果

| query | 期望学科 | 首位命中 base→opt | 核心/条数 base→opt | 噪声 base→opt | 字数 base→opt |
|---|---|---|---|---|---|
| q01 负反馈 | 生理学 | ✓→✓ | 7/8 → 4/4 | 1→0 | 7200→3600 |
| q02 红细胞代谢 | 生化 | ✓→✓ | 4/8 → 4/4 | 4→0 | 7200→3600 |
| q03 心包炎 | 诊断学/内科学 | ✓→✓ | 7/8 → 4/4 | 1→0 | 7200→3600 |
| q04 凝血途径 | 生理学/生化 | ✓→✓ | 5/8 → 4/4 | 3→0 | 6791→3600 |
| q05 张力性气胸 | 外科学/急诊 | ✓→✓ | 6/8 → 7/7→4/4 | 2→0 | 7200→3600 |
| q06 IDA vs ACD | 诊断学/内科学 | ✓→✓ | 6/8 → 4/4 | 2→0 | 7200→3600 |
| q07 磷脂双分子层 | 生化/细胞生物 | **✗→✓** | 4/8 → 4/4 | 2→0 | 7200→3600 |
| q08 慢性肝炎 | 病理学 | ✓→✓ | 5/8 → 4/4 | 3→0 | 7200→3600 |
| q09 小儿体重 | 儿科学 | ✓→✓ | 6/8 → 4/4 | 2→0 | 7200→3600 |
| q10 临床试验分期 | 流行病学 | **✗→✓** | 2/8 → 2/4 | 6→2 | 6795→3600 |

q10 核心教材只有 2 条达标，取满 4 条后按需补了 2 条跨学科——符合「核心不足才补」的规则。

---

## 5. 代码改动

### 新增

| 文件 | 职责 |
|---|---|
| `lib/services/qixue_evidence_reranker.dart` | 重排序、充分性判据、选取（核心优先 / 充分即停） |
| `test/qixue_evidence_reranker_test.dart` | 13 项：学科优先级、充分即停、相邻页簇、题库考查内容、回退、意图 |
| `test/qixue_evidence_eval_test.dart` | 真实评测集对比并产出 report |
| `artifacts/evidence_eval/collect.py` | 真实检索评测集采集脚本 |

### 修改

| 文件 | 改动 |
|---|---|
| `lib/services/qixue_evidence_retriever.dart` | `QixueRetrievalOptions.enableRerank`（默认 false）；`retrieve(rerankContext)`；选取阶段分支 `_legacyPick` / `_rerankPick`；stats 增加 `rerank_applied` / `sufficiency` |
| `lib/services/openai_compatible_client.dart` | 生产装配 `_turnRetriever` 开启 `enableRerank: true`（AI 搜索路径生效） |
| `lib/services/qixue_teaching_evidence.dart` | 教学路径自行重排序（避免与教学侧达标判据重复过滤）；bundle 增加 `sufficiency` |

**未改**：Rust Core、调度、刷题 UI、检索词与检索次数、教材网关、题库 SQL、CloudOutbox。

---

## 6. 测试

```sh
export PATH=/workspace/qixue-lab/toolchain/flutter/bin:$PATH
export LD_PRELOAD=/lib/aarch64-linux-gnu/libsqlite3.so.0
cd /workspace/qixue-lab/src/yibubang
flutter test --no-pub \
  test/qixue_evidence_reranker_test.dart test/qixue_evidence_eval_test.dart \
  test/qixue_teaching_router_test.dart test/qixue_teaching_context_test.dart \
  test/qixue_teaching_evidence_test.dart test/qixue_teaching_store_test.dart \
  test/qixue_teaching_service_test.dart \
  test/qixue_evidence_retriever_test.dart test/qixue_evidence_integration_test.dart \
  test/qixue_evidence_questionbank_terms_test.dart test/qixue_evidence_trace_test.dart \
  test/qixue_textbook_citation_test.dart test/qixue_third_party_alignment_test.dart \
  test/qixue_production_retriever_test.dart test/qixue_production_wiring_test.dart \
  test/ai_router_gateway_test.dart test/ai_model_registry_test.dart \
  test/ai_custom_model_form_test.dart
```

`dart analyze`（新增与修改文件）：`No issues found!`

---

## 7. 未验证 / 待验收

| 项 | 状态 |
|---|---|
| 回答质量 | **未实测**：本轮不调用生成模型，评测用「核心教材命中 / 噪声 / Token」作代理指标；需后续用固定问题集跑模型对比 |
| 题库证据评测 | 评测集只含教材（真实检索）；题库侧用合成数据测试 `questionFit`，未建真实题库评测集 |
| 检索配额 | 优化前后都是 1 次/query；补充检索口径未改（r15 数量判据） |
| 页面整体相关性 | 客户端不可得（整页文本不外发），当前为代理值；需后端补字段 |
| 章节级检索 | 元数据不支持；客户端仅做弱章节识别与相邻页簇 |
| 图表理解 | 未实现，仅预留（`image_key` + 页图尺寸已具备） |
| 教材外发许可 | 仍为产品决策未决；本轮不改变继承 B 阶段开关的行为 |
| 既有回归 | 口径外 3 项（`ai_selection_test` ×2、`ai_search_settings_test` ×1）仍未修 |

---

## 8. 下一步建议

1. 用固定问题集跑「优化前 / 优化后」的**模型回答质量**对比（本轮只做了检索侧代理指标）；
2. 后端响应补 `page_end` / `section_title` / `page_text_len`（不重建检索引擎）；
3. 建立真实题库证据评测集，验证 `questionFit`；
4. 视需要把充分性判据接入补充检索（替换 `_effective < maxEvidence` 数量判据）。

```
[STATE] 域=C 对象=奇学检索质量优化 已交付=E1_EVIDENCE_QUALITY.md 下一步=模型回答质量对比与后端字段扩展
        载=armed pk=off gate=PASS lk=GO zh=on full=on gr=on
```

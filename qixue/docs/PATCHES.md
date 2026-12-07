# PATCHES — 对上游文件的侵入式修改清单

## 原则

1. **优先不修改上游文件**。新增能力走：依赖注入、适配器、独立模块、扩展点。
2. 必须修改上游文件时，在此登记，且**每处改动必须能单独 revert**。
3. `main` 分支上不允许出现未登记的上游文件 diff。CI 落地后应加自动校验。

## 登记格式

```
### P-<序号> <一句话标题>
- 文件：<路径>
- 上游行数：<基线文件行数>
- 改动类型：新增行 / 替换 / 删除
- 改动行数：+N / -M
- 理由：<为什么不能用扩展点解决>
- 回滚方式：<单独 revert 是否安全>
- 关联门禁：G0.x / 未来特性编号
- 状态：生效 / 已回滚 / 待 rebase
```

---

## 当前清单

### P-001 新增阶段 0 CI 流水线

- 文件：`.github/workflows/qixue-stage0.yml`（**新增文件**，非修改）
- 改动类型：新增
- 行数：+250 左右
- 理由：GitHub Actions 只识别 `.github/workflows/`，无法放到自定义目录
- 回滚方式：删除该文件即完全回滚，不影响任何上游文件
- 关联门禁：G0.1 / G0.2
- 状态：生效

### P-002 `.gitignore` 追加两行

- 文件：`.gitignore`
- 改动类型：追加
- 内容：`/artifacts/`、`/.ci-out/`
- 理由：CI 产出的中间目录不入库
- 回滚方式：删除这两行
- 状态：生效



**阶段 0 未对上游做任何侵入式修改。**

`main` 分支与 `integration` 当前指向同一 commit：
`a28e45fa31e407ae511f4f5a70f622ed037d92c7`

已确认的所有改动都不需要动上游文件：

| 需求 | 做法 | 是否改上游文件 |
|---|---|---|
| 品牌名 / 包名 / 图标 | 改 `AndroidManifest.xml` + `build.gradle` + assets | 是（构建配置，属预期白牌项，阶段 1 执行） |
| 后端域名切换 | 改 4 个常量 | 是（常量替换，阶段 2 执行） |
| 奇学引擎接入 | 新增 `lib/core/qixue/*` 独立模块 + `ReviewEvents` 旁路 | 否（新增文件） |
| 引擎选择 | 复用现有 `SpacedAlgorithmType` 枚举，新增枚举值 | 是（1 文件，1 处枚举扩展） |

上表后两行将在 G0.3 之后登记正式编号。

---

## 已知需要修改但尚未执行

以下项已在审计中识别，等阶段 2 授权后再动：

1. `lib/services/spaced_repetition_engine.dart` — 新增 `SpacedAlgorithmType.qixue` 枚举值与分流分支
2. `lib/services/settings_page.dart:96,150,1206` — 算法选择 UI 增加奇学项
3. `lib/repositories/spaced_review_repository.dart:173` — `saveItem` 增加权威来源判定（或改为在调用方注入）

第 3 项若能用依赖注入实现，则不进入本清单。

---

## 禁止事项

- 禁止直接修改 `android/app/build.gradle` 之外的构建脚本而不登记。
- 禁止在 `integration` 分支上做任何奇学改动（该分支只用于上游集成与回归）。
- 禁止为了减少 diff 而修改上游代码风格（格式化、重排 import）。

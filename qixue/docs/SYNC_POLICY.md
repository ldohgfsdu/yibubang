# SYNC_POLICY — 上游合并与冲突处理规范

## 一、分支职责

| 分支 | 职责 | 允许的操作 |
|---|---|---|
| `upstream/main` | 只读跟踪，奇学永不提交 | 只 `git fetch upstream` |
| `integration` | 上游更新集成 + 回归测试 | 只做上游合并，不做奇学改动 |
| `main` | 奇学开发主线 | 合并 `integration`、合入 `feature/*` |
| `feature/*` | 单特性开发 | 从 `main` 拉出，合回 `main` |

当前状态（基线 #1）：

```
upstream  https://github.com/nanguaguag/yibubang.git
integration  a28e45f  → 跟踪 upstream/main
main         a28e45f  → 奇学主线，与 integration 同点
```

## 二、上游更新流程

```bash
# 1 取上游（不改本地）
cd src/yibubang
git fetch upstream --tags

# 2 看差异
git log --oneline integration..upstream/main
git diff --stat integration..upstream/main

# 3 生成差异报告（落盘留档）
git diff integration..upstream/main > ../../logs/upstream_diff_$(date +%F).patch
git log integration..upstream/main --format='%h %ci %s' > ../../docs/upstream_log_$(date +%F).txt

# 4 在 integration 上合并（禁止 rebase，上游是公共历史）
git checkout integration
git merge --no-ff upstream/main

# 5 回归（见第四节，任一失败则 integration 保持不合入 main）
git checkout main
git merge --no-ff integration
```

**为什么用 merge 而不是 rebase**：`upstream/main` 是公共历史，rebase 会重写 commit，
导致无法再用上游 hash 校验。integration 必须保留上游原始 topology。

## 三、冲突处理优先级

1. **PATCHES.md 里登记过的修改优先保留**——按登记内容手工重放，不允许「以我方为准」一把梭。
2. 未登记的上游文件 diff 一律视为脏改动，**先 revert 再合并**。
3. 构建配置（`build.gradle` / `AndroidManifest.xml` / `gradle-wrapper.properties`）冲突：
   以上游为准合并，再重放白牌项（包名、label、签名、SDK 版本按 BASELINE 钉住）。
4. `pubspec.yaml` / `pubspec.lock` 冲突：接受上游，然后单独提交奇学新增依赖。
5. **schema 版本冲突**（`database_helper.dart` 的 `schemaVersion`、题库 `schema_version`）：
   停止合并，人工评审。这是破坏性变更，必须走数据迁移设计。

## 四、合入门禁（回归清单）

每次 `integration → main` 必须全绿：

```bash
export PATH=/workspace/qixue-lab/toolchain/flutter/bin:/workspace/qixue-lab/toolchain/jdk/bin:$PATH
export PUB_CACHE=/workspace/qixue-lab/toolchain/pub-cache
export ANDROID_HOME=/workspace/qixue-lab/toolchain/android-sdk

flutter pub get
flutter analyze --no-fatal-infos      # 基准：0 error / 0 warning
flutter test                          # 基准：357 PASS / 3 skip
flutter build apk --release --target-platform android-arm64
```

| 门禁 | 通过判据 |
|---|---|
| analyze | 0 error，warning 数不超过基线 |
| test | PASS 数 ≥ 基线，skip 数 ≤ 基线 |
| build | 产出 `app-release.apk`，`pm install` 成功，启动到首屏 |
| 奇学引擎 | G0.3 之后：`test_ffi.dart` 全 PASS + 端到端事件结果等于测试向量 |

**任一失败 → integration 不合入 main，在 integration 上修，修不好就锁基线。**

## 五、上游更新自动检测（待落地）

目标：每日检测 `upstream/main` 变化，产出差异报告，人工确认后才合并。

草案（GitHub Actions，仓库自有 workflow，不修改上游文件）：

```yaml
name: upstream-watch
on:
  schedule: [{cron: '0 2 * * *'}]
  workflow_dispatch:
jobs:
  diff:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
        with: {fetch-depth: 0, ref: integration}
      - run: |
          git remote add upstream https://github.com/nanguaguag/yibubang.git
          git fetch upstream main
          git log --oneline HEAD..upstream/main > upstream.log
          git diff --stat HEAD..upstream/main > upstream.diff
      - uses: actions/upload-artifact@v4
        with: {name: upstream-diff, path: "upstream.*"}
```

本机暂不具备 GitHub 凭据，此项列为 G0 之后的独立任务。

## 六、奇学侧的边界

- 奇学核心（Rust）独立仓库，**不进 fork**。fork 里只有 FFI 桥接层与 Dart 侧适配。
- 学习业务规范以 **V1.1 RC1.1** 为唯一权威；上游文档不得成为业务依据。
- 品牌与数据资产（题库、Nexus）独立维护，不随上游合并变动。

# 问题登记

独立于阶段 0 门禁的缺陷与风险记录。每条含：现象、证据、影响、建议处置、上游可提交性。

---

## ISSUE-001 · FSRS 算法配置在「每日计划」入口失效

**级别**：中（功能缺陷，非崩溃）
**发现于**：基线 #1 `a28e45fa31e407ae511f4f5a70f622ed037d92c7`
**状态**：已确认，未修复

### 现象

用户在设置中把记忆复习调度算法切到「轻量化 FSRS」后，
从「每日计划」页进入复习，实际仍按 SM-2 默认参数计算。

### 证据

```dart
// lib/screens/daily_review_page.dart:106   ✅ 读用户配置
_engine = await SpacedRepetitionEngine.loadConfigured();
_service = DailyReviewService(engine: _engine);

// lib/widgets/daily_review_card.dart:49     ✅ 读用户配置
final engine = await SpacedRepetitionEngine.loadConfigured();
_service = DailyReviewService(engine: engine);

// lib/screens/daily_plan_page.dart:44       ❌ 不读配置
_service = widget.service ?? DailyReviewService();
```

`DailyReviewService()` 无参构造回落到 `const SpacedRepetitionEngine()`，
即 `algorithmType = SpacedAlgorithmType.sm2` + 全部默认参数。

### 影响

1. 用户设置不生效，行为与预期不一致（同一份数据在不同入口算出不同 dueDate）
2. **对奇学接入的直接影响**：算法配置不可作为「当前权威引擎」的判据，
   奇学模式必须自己持有独立的引擎实例，不能依赖 `loadConfigured()` 的全局状态

### 建议处置

上游修复思路（两选一）：

- **方案 A（最小）**：`DailyPlanPage` 与其它入口一致，改为
  `_service = widget.service ?? DailyReviewService(engine: await SpacedRepetitionEngine.loadConfigured())`
- **方案 B（更彻底）**：把引擎实例提升到应用级 Provider，所有页面从同一处注入，
  彻底消除「页内 new」的可能

### 上游可提交性

**高**。这是纯 bug 修复，不涉及产品决策，不与奇学品牌绑定，
适合作为独立 PR 提交给 `nanguaguag/yibubang`。

### 奇学侧临时对策（G0.3 之前）

奇学模式不使用 `SpacedRepetitionEngine` 的全局配置，而是从 FFI 桥接层拿独立引擎句柄，
因此**不受此缺陷影响**，但也不能借此把 `SpacedReviewItem` 当权威存储（见 AUDIT 第四节）。

---

## ISSUE-002 · 测试在缺少 `libsqlite3.so` 的环境下大面积失败

**级别**：低（环境依赖，非代码缺陷）
**状态**：已定位，环境侧已修复

### 现象

`flutter test` 出现 262 个失败，典型报错：

```
DatabaseException(ffi error: Invalid argument(s): Couldn't resolve native function
'sqlite3_initialize' in 'package:sqlite3/src/ffi/libsqlite3.g.dart':
No asset with id 'package:sqlite3/src/ffi/libsqlite3.g.dart' found.
No available native assets. Attempted to fallback to process lookup.
flutter_tester: undefined symbol: sqlite3_initialize.)
```

### 根因

`sqflite_common_ffi` 在桌面/测试环境通过 `DynamicLibrary.open('libsqlite3.so')` 加载，
需要**不带版本号的 `libsqlite3.so` 符号链接**。Debian 默认只装 `libsqlite3.so.0`。

### 处置

```bash
apt-get install -y libsqlite3-0 libsqlite3-dev   # 提供 /usr/lib/*/libsqlite3.so
```

CI 侧 `ubuntu-24.04` 镜像自带，无需额外安装。

### 备注

此问题会让「测试全绿」的判据在本地环境失效，**CI 的测试结果才是准的**。
本地复跑必须确认 `libsqlite3.so` 存在。

### 后续实测（2026-12-07）

装上 `libsqlite3-0 libsqlite3-dev` 后重跑，**仍然 262 失败**，报错退化为：

```
LateInitializationError: Local 'db' has not been initialized.
flutter_tester: undefined symbol: sqlite3_initialize
No asset with id 'package:sqlite3/src/ffi/libsqlite3.g.dart' found.
```

根因升级为：`sqlite3` 包走 **Dart native assets** 机制加载，
而本机 `flutter_tester` 是 `linux-arm64` 产物、`dart` 是 x86_64（走 qemu），
混合架构下 native asset 解析失败，且 dlopen 回退也拿不到符号。

**判定：这是本地 ARM64 + QEMU 环境的特有问题，不是上游代码缺陷。**
以 GitHub Actions（ubuntu-24.04 / x86_64 纯血）的 `flutter test` 结果为准。

---

## ISSUE-003 · ARM64 宿主无法原生运行上游 x86_64 工具链

**级别**：中（构建环境限制）
**状态**：已用 qemu 绕过，正式构建改 CI

### 现象

```
dart: cannot execute binary file: Exec format error
```

### 根因

- Flutter 官方 Linux SDK 只有 x86-64（`releases_linux.json` 无 arm64 archive）
- Android build-tools 的 `aapt2` 只有 x86_64
- NDK host 工具链为 linux-x86_64

### 处置

1. **正式构建**：GitHub Actions `ubuntu-24.04`（x86_64，与上游官方环境一致）
2. **本地开发/应急**：`binfmt_misc` + `qemu-x86_64-static` 透明执行
   （`toolchain/enable_qemu.sh`），代价是 Dart AOT 编译慢 5–10 倍

---

## 待登记（后续阶段）

| 编号 | 主题 | 触发阶段 |
|---|---|---|
| ISSUE-004 | `toggleFlashcardMastered` 绕过引擎直接改状态 | G0.3 |
| ISSUE-005 | 同步回写无权威来源判定，可能覆盖派生状态 | G0.3 |
| ISSUE-006 | `extra['authority']` 无写入权限控制 | G0.3 |
| ISSUE-007 | 记忆留存率为启发式估算，不可作真实效果指标 | 奇学评价体系设计时 |

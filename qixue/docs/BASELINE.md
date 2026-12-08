# BASELINE — 上游基线记录

每次 base 到新的上游版本，追加一节。当前生效基线是**最后一节**。

---

## 基线 #1 · 2026-12-07 建立

### 上游身份

| 项 | 值 |
|---|---|
| 仓库 | `https://github.com/nanguaguag/yibubang` |
| Commit | `a28e45fa31e407ae511f4f5a70f622ed037d92c7` |
| 提交时间 | 2026-12-06 17:26:14 +0800 |
| 提交标题 | `fix(pager): 避免 QuestionWheelPager 在 dispose 时延迟初始化 AnimationController` |
| 父提交 | `6d3d614dfc2cc8023440089c614a1aa6cae94626` |
| 应用版本 | `2.2.6+216` |
| 许可证 | MIT，Copyright (c) 2025 南瓜瓜 |
| 克隆方式 | `git clone --depth 1 --single-branch --branch main`（浅克隆，非 unshallow） |

### 规模基线

| 项 | 计数 |
|---|---|
| 仓库文件总数 | 582 |
| `lib/` dart 文件 | 176 |
| `lib/` 代码行 | 69,304 |
| 测试文件 | 92（`test/` + `integration_test/`） |
| 自动化用例 | 357 PASS / 3 skip（上游文档记录，本机未复跑） |
| 文档 | `docs/` 92 个文件 |
| 运行时依赖 | 29 |
| 开发依赖 | 4 |

### 工具链基线

| 件 | 版本 | 备注 |
|---|---|---|
| Flutter | 3.44.6 (stable, 2026-07-09) | Engine revision `83675ed276`，Dart 3.12.2 |
| Dart SDK | 3.12.2 | |
| JDK | Temurin 17.0.21.1+2 | CI 指定 `java-version: '17'` / `distribution: 'temurin'` |
| Gradle | 9.5.0-all | `android/gradle/wrapper/gradle-wrapper.properties` |
| AGP | **9.1.1** | `android/settings.gradle:21`（文档里写的 8.11.1 是旧记录，已修正） |
| Kotlin | 2.2.20 | `android/settings.gradle:22`（构建日志里出现的 2.3.20 是 Flutter Gradle 插件自带的 kotlin-build-tools，非项目版本） |
| compileSdk / targetSdk | 36 / 36 | |
| minSdk | 24 | |
| NDK | 28.2.13676358 | |
| Rust | 1.91.1 | 奇学 Core 指定 |
| Rust target | `aarch64-linux-android` | Android ARM64 |
| panic 策略 | `unwind`（FFI 边界必须 `catch_unwind`） | |
| cargo-ndk | 4.1.2 | |

### 构建环境备注（重要）

本机为 **ARM64 (aarch64) Debian 13 chroot**，而上游发行的是 x86_64 工具链：

- Flutter 官方 Linux SDK 只有 x86-64，`releases_linux.json` 中无 arm64 archive
- Android build-tools 的 `aapt2` 只有 x86_64
- NDK host 工具链为 linux-x86_64

因此本机通过 `binfmt_misc` 注册 `qemu-x86_64-static` 透明执行（见 `toolchain/enable_qemu.sh`）。
已验证：`dart --version` 与 `flutter --version` 均可运行。

**代价**：Dart AOT 编译走模拟，构建耗时显著高于原生 x86_64。若耗时不可接受，
改用上游原生环境（GitHub Actions `ubuntu-latest`）属于**更忠实**的复现，需另行评估。

### 门禁状态

| 门禁 | 状态 |
|---|---|
| G0.1 原版 Release APK 编译 + 真机运行 | 进行中 |
| G0.2 Dart → Rust C ABI 探针 | 待执行（代码已就绪） |
| G0.3 奇学 Core 端到端闭环 | 未开始 |

---

## 追加规则

新增基线时必须记录：

1. 上游 commit 全哈希 + 提交时间 + 标题
2. 与上一基线的差异（文件增删、依赖变化、schema 版本变化）
3. 工具链是否变动
4. 该基线下 PATCHES.md 是否全部需要 rebase

---

## 构建产物标记规则

本机（ARM64 + QEMU）产出的 APK **必须**标注为：

```
上游源码 + 冻结候选依赖 + QEMU 兼容环境构建
```

不得宣称与上游官方发布包一致。原因：

| 维度 | 上游官方包 | 本机构建 |
|---|---|---|
| 源码 | `a28e45f` | 同 |
| 依赖 | 作者构建时解析（未提交 lock） | 本地 `pub get` 解析，lock sha256 `a24c95c5…` |
| 构建机 | GitHub Actions ubuntu x86_64 | Debian 13 aarch64 + qemu-x86_64 |
| 工具链 | 当时 stable | 钉死 Flutter 3.44.6 |
| 签名 | Yibubang Team（50 年） | Android Debug |
| 包名 | `com.melonhu.yibubang` | 归档版同；真机验收版为 `com.melonhu.yibubang.g0proof` |

真机验收版改包名的原因：设备上已有 `com.melonhu.yibubang`（含已下载题库）
与 `com.m1racle.study`（奇学正式包），禁止覆盖或影响其数据。

## 已知产物

| 文件 | 包名 | 用途 | sha256 |
|---|---|---|---|
| `artifacts/g0.1/yibubang-upstream-53676fe-arm64.apk` | `com.melonhu.yibubang` | 归档，与上游同包名 | `24862ad9…` |
| `artifacts/g0.1/yibubang-g0proof-53676fe-arm64.apk` | `com.melonhu.yibubang.g0proof` | 真机验收 | 见 SHA256SUMS |

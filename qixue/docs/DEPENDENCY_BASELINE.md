# 依赖基线（奇学冻结候选）

状态：**候选基线 #1**，未经 CI 完整验证前不得标为正式冻结。

---

## 一、为什么需要这份文件

上游仓库**没有提交 `pubspec.lock`**（`.gitignore:57` 忽略），因此：

- 上游每次构建解析到的依赖版本都可能不同
- 本地构建的依赖集合无法与作者出包时的版本对账
- 任何基于「上游源码」的构建，其依赖是「当前 pub 服务器解析结果」，不是「上游发布时的依赖」

奇学侧从本基线起**跟踪 `pubspec.lock`**，并在 CI 使用 `flutter pub get --enforce-lockfile`，
把依赖从「浮动」变成「可复现」。

## 二、候选基线 #1 记录

| 项 | 值 |
|---|---|
| 生成时间 | 2026-12-07 |
| 源码 commit | `53676feb00d288db38e3c7080fd3c9100f6509c6` |
| 上游基线 | `a28e45fa31e407ae511f4f5a70f622ed037d92c7` |
| `pubspec.yaml` | 与上游逐字节一致（未改动） |
| `pubspec.lock` sha256 | `a24c95c5d9865bc35ccaac6c780d5495967d72a17433e9ca977f3ce6a2c91d6e` |
| `pubspec.lock` 大小 | 34,859 B |
| 解析包数 | 148 |
| 生成命令 | `flutter pub get`（Flutter 3.44.6 / Dart 3.12.2） |

## 三、其他锁文件

| 文件 | 是否上游提交 | sha256 | 说明 |
|---|---|---|---|
| `pubspec.lock` | ❌ 上游未提交 | `a24c95c5…` | 本基线开始跟踪 |
| `package-lock.json`（根） | ✅ 上游有 | `42f4db82…` | 87 B，几乎为空，仅占位 |
| `backend/package-lock.json` | ✅ 上游有 | `bc41ff0f…` | 51,414 B，可对账 |
| `Cargo.lock`（rust-probe） | — | `e9d61bcc…` | 奇学新增，无上游对应 |

## 四、冻结流程

```
1 本文件记录候选（当前）
2 CI 首次完整跑通 verify + build 后，标记为「已冻结」
3 此后任何依赖变更必须：
  a 单独 commit，只改 pubspec.yaml / pubspec.lock
  b 在本文件追加变更记录（谁、为什么、影响哪些模块）
  c CI 通过后更新 sha256
4 禁止在功能提交里夹带依赖升级
```

## 五、当前 CI 约束

`.github/workflows/qixue-stage0.yml` 中三处：

```yaml
- run: flutter pub get --enforce-lockfile
```

作用：lock 与 pubspec 不一致时**直接失败**，不允许静默重解析。

## 六、已知风险

1. **候选基线未验证**：当前 lock 是本地 `pub get` 产物，尚未在纯 x86_64 环境跑过。
   若 CI 上 `--enforce-lockfile` 报冲突，说明本地解析含平台相关项，需要重新生成并记录原因。
2. **148 个包中含 46 个「有更新但不兼容当前约束」**（`flutter pub get` 提示），
   这些是上游 `^x.y.z` 约束的上界，冻结后不再自动跟进。
3. **`sqlite3_flutter_libs: ^0.6.0+eol`** 标了 EOL，冻结不代表安全，长期需替换（已登记 ISSUE）。

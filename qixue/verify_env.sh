#!/bin/bash
# 工具链实际版本核验：不信任「安装了什么」，只输出「跑起来是什么」
# 用法：bash toolchain/verify_env.sh [输出文件]
set -uo pipefail

T=/workspace/qixue-lab/toolchain
OUT=${1:-/workspace/qixue-lab/logs/env_actual.md}

export JAVA_HOME="$T/jdk"
export PATH="$T/flutter/bin:$JAVA_HOME/bin:/root/.cargo/bin:$PATH"
export PUB_CACHE="$T/pub-cache"
export ANDROID_HOME="$T/android-sdk"
export ANDROID_SDK_ROOT="$ANDROID_HOME"
export GRADLE_USER_HOME="$T/gradle-home"

SDKM="$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager"

{
echo "# 工具链实际版本核验"
echo
echo "生成时间：$(date -Is)"
echo "主机：$(uname -srm)"
echo "发行版：$(grep PRETTY_NAME /etc/os-release | cut -d= -f2 | tr -d '\"')"
echo
echo '## 期望值 vs 实测值'
echo
echo '| 件 | 期望 | 实测 | 结果 |'
echo '|---|---|---|---|'

chk() {
  local name="$1" expect="$2" actual="$3"
  local ok="FAIL"
  case "$actual" in *"$expect"*) ok="PASS";; esac
  printf '| %s | %s | %s | %s |\n' "$name" "$expect" "${actual:-未取得}" "$ok"
}

# Java
JV=$(java -version 2>&1 | head -1)
chk "JDK" "17" "$JV"
JAVAC=$(javac -version 2>&1)
chk "javac" "17" "$JAVAC"
echo "| JDK 完整版本 | — | $(java -XshowSettings:properties -version 2>&1 | grep -E 'java\.version =' | head -1 | sed 's/.*= //') | — |"

# Flutter / Dart
FL=$(flutter --version 2>/dev/null | head -1)
chk "Flutter" "3.44.6" "$FL"
DA=$(dart --version 2>&1)
chk "Dart" "3.12" "$DA"
ENG=$(flutter --version 2>/dev/null | grep -E '^Engine' | head -1)
echo "| Flutter Engine | — | ${ENG:-未取得} | — |"

# Android
PT=$("$ANDROID_HOME/platform-tools/adb" --version 2>/dev/null | head -1)
echo "| platform-tools | — | ${PT:-未取得} | — |"
BT=$(ls "$ANDROID_HOME/build-tools" 2>/dev/null | tr '\n' ' ')
chk "build-tools" "36.0.0" "$BT"
PL=$(ls "$ANDROID_HOME/platforms" 2>/dev/null | tr '\n' ' ')
chk "platforms" "android-36" "$PL"
ND=$(ls "$ANDROID_HOME/ndk" 2>/dev/null | tr '\n' ' ')
chk "NDK" "28.2.13676358" "$ND"

# Gradle（wrapper 声明值）
GR=$(grep distributionUrl /workspace/qixue-lab/src/yibubang/android/gradle/wrapper/gradle-wrapper.properties 2>/dev/null | sed 's/.*gradle-\(.*\)-all.zip/\1/')
chk "Gradle (wrapper)" "9.5.0" "$GR"
# Gradle 实际运行版本（需要先跑过一次构建）
if [ -d "$GRADLE_USER_HOME/wrapper/dists" ]; then
  GRACT=$(ls "$GRADLE_USER_HOME/wrapper/dists" 2>/dev/null | tr '\n' ' ')
  echo "| Gradle 已解压分发 | — | ${GRACT:-未取得} | — |"
fi

# Rust
RS=$(rustc --version 2>/dev/null)
chk "rustc" "1.91.1" "$RS"
CG=$(cargo --version 2>/dev/null)
echo "| cargo | — | ${CG:-未取得} | — |"
CN=$(cargo ndk --version 2>/dev/null)
chk "cargo-ndk" "4.1.2" "$CN"
TG=$(rustup target list --installed 2>/dev/null | tr '\n' ' ')
chk "rust target" "aarch64-linux-android" "$TG"

echo
echo '## 依赖锁文件'
echo
echo '| 文件 | sha256 | 大小 |'
echo '|---|---|---|'
for f in /workspace/qixue-lab/src/yibubang/pubspec.lock \
         /workspace/qixue-lab/src/yibubang/package-lock.json \
         /workspace/qixue-lab/src/yibubang/backend/package-lock.json \
         /workspace/qixue-lab/src/rust-probe/Cargo.lock ; do
  if [ -f "$f" ]; then
    echo "| $(basename "$f") | $(sha256sum "$f" | cut -d' ' -f1) | $(stat -c%s "$f") |"
  else
    echo "| $(basename "$f") | 不存在 | — |"
  fi
done

echo
echo '## 源码基线'
echo
cd /workspace/qixue-lab/src/yibubang 2>/dev/null && {
  echo "- commit: \`$(git rev-parse HEAD)\`"
  echo "- 短哈希: \`$(git rev-parse --short HEAD)\`"
  echo "- 提交时间: $(git log -1 --format=%cI)"
  echo "- 分支: $(git rev-parse --abbrev-ref HEAD)"
  echo "- 工作区: $([ -z "$(git status --porcelain)" ] && echo 干净 || echo 有未提交改动)"
}

echo
echo '## 环境特化说明'
echo
echo "- 宿主为 aarch64，上游工具链为 x86_64，通过 binfmt_misc + qemu-x86_64-static 透明执行"
echo "- qemu 状态: $(ls /proc/sys/fs/binfmt_misc/ 2>/dev/null | grep -c qemu-x86_64 || echo 0) 个已注册"
echo "- 因此 Dart AOT 编译耗时显著高于原生 x86_64；正式构建以 GitHub Actions ubuntu-24.04 为准"
} | tee "$OUT"

echo
echo "已写入 $OUT"

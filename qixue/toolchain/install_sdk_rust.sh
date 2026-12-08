#!/bin/bash
# 阶段 0 工具链续装：Android SDK 36 + NDK 28.2.13676358 + Rust 1.91.1 + cargo-ndk 4.1.2
# 前提：binfmt_misc 已注册 qemu-x86_64（见 toolchain/enable_qemu.sh）
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T="${QIXUE_TOOLCHAIN:-$SCRIPT_DIR}"
export JAVA_HOME="$T/jdk"
export PATH="$JAVA_HOME/bin:$T/flutter/bin:$PATH"
export PUB_CACHE="$T/pub-cache"
export ANDROID_HOME="$T/android-sdk"
export ANDROID_SDK_ROOT="$ANDROID_HOME"

step() { echo; echo "======== $* ========"; }

step "1. cmdline-tools"
mkdir -p "$ANDROID_HOME/cmdline-tools"
if [ ! -x "$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager" ]; then
  curl -fsSL --max-time 600 -o /tmp/cmdtools.zip \
    "https://dl.google.com/android/repository/commandlinetools-linux-11076708_latest.zip"
  rm -rf /tmp/cmdtools && mkdir -p /tmp/cmdtools
  unzip -q /tmp/cmdtools.zip -d /tmp/cmdtools
  mv /tmp/cmdtools/cmdline-tools "$ANDROID_HOME/cmdline-tools/latest"
  rm -f /tmp/cmdtools.zip
fi
SDKM="$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager"
echo "sdkmanager: $SDKM"

step "2. licenses"
yes | "$SDKM" --licenses >/dev/null 2>&1 || true

step "3. 安装 platform-tools / android-36 / build-tools 36 / NDK 28.2"
"$SDKM" "platform-tools" "platforms;android-36" "build-tools;36.0.0" "ndk;28.2.13676358" 2>&1 | tail -25

step "4. Rust 1.91.1"
export RUSTUP_HOME=/root/.rustup
export CARGO_HOME=/root/.cargo
if [ ! -x "$CARGO_HOME/bin/rustc" ]; then
  curl -fsSL --max-time 300 https://sh.rustup.rs -o /tmp/rustup.sh
  sh /tmp/rustup.sh -y --default-toolchain 1.91.1 --profile minimal >/dev/null
fi
export PATH="$CARGO_HOME/bin:$PATH"
rustup toolchain install 1.91.1 --profile minimal 2>&1 | tail -3
rustup default 1.91.1
rustup target add aarch64-linux-android --toolchain 1.91.1 2>&1 | tail -2
echo "rustc: $(rustc --version)"

step "5. cargo-ndk 4.1.2"
cargo install cargo-ndk --version 4.1.2 --locked 2>&1 | tail -5
echo "cargo-ndk: $(cargo ndk --version 2>&1 || echo FAILED)"

step "6. 汇总"
"$SDKM" --list_installed 2>/dev/null | head -12
echo "JAVA=$(java -version 2>&1 | head -1)"
echo "RUST=$(rustc --version)"
echo "续装完成"

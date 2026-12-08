#!/bin/bash
# ARM64 + QEMU 环境的 Flutter 引擎路径补丁（幂等）
#
# 问题：Flutter 按 uname -m 判定 host 架构。宿主为 aarch64 时它会去找
#       bin/cache/artifacts/engine/<target>/linux-arm64/，但官方 SDK 里
#       这些目录实际叫 linux-x64/（引擎产物只有 x86_64 一种）。
#       结果：android_aot_release_android-arm64 找不到 gen_snapshot 而失败。
#
# 处理：给每个含 linux-x64 的引擎目录补一个 linux-arm64 软链。
#       gen_snapshot 本身是 x86_64 ELF，靠 binfmt_misc + qemu-x86_64 透明执行。
#
# 作用域：仅本地 ARM64 + QEMU 环境。标准 x86_64 CI 上本脚本直接跳过，不产生任何改动。
#
# 用法：bash toolchain/fix_engine_symlinks.sh [--check]

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FLUTTER_ROOT="${FLUTTER_ROOT:-$SCRIPT_DIR/../flutter}"
ENGINE="$FLUTTER_ROOT/bin/cache/artifacts/engine"
CHECK_ONLY=0
[ "${1:-}" = "--check" ] && CHECK_ONLY=1

ARCH=$(uname -m)
if [ "$ARCH" != "aarch64" ] && [ "$ARCH" != "arm64" ]; then
  echo "[skip] host=$ARCH，非 ARM64，不需要此补丁"
  exit 0
fi

if [ ! -d "$ENGINE" ]; then
  echo "[error] 引擎目录不存在：$ENGINE"
  echo "        先跑一次 flutter --version 让 SDK 下载 artifacts"
  exit 1
fi

created=0
existed=0
missing_x64=0

for d in "$ENGINE"/*/; do
  name=$(basename "$d")
  case "$name" in android-*) ;; *) continue ;; esac
  if [ -d "$d/linux-x64" ]; then
    if [ -L "$d/linux-arm64" ] || [ -d "$d/linux-arm64" ]; then
      existed=$((existed+1))
    else
      if [ "$CHECK_ONLY" -eq 0 ]; then
        ln -s linux-x64 "$d/linux-arm64"
      fi
      created=$((created+1))
      echo "  $name/linux-arm64 -> linux-x64"
    fi
  else
    missing_x64=$((missing_x64+1))
  fi
done

echo "host=$ARCH  已存在=$existed  新建=$created  无 x64 源=$missing_x64"

if [ "$CHECK_ONLY" -eq 1 ] && [ "$created" -gt 0 ]; then
  echo "[check] 有 $created 个软链缺失，需要执行本脚本"
  exit 2
fi

# 验证 gen_snapshot 可执行（走 binfmt qemu）
GS="$ENGINE/android-arm64-release/linux-arm64/gen_snapshot"
if [ -x "$GS" ]; then
  if "$GS" --version >/dev/null 2>&1; then
    echo "[ok] gen_snapshot 可执行：$("$GS" --version 2>&1 | head -1)"
  else
    echo "[warn] gen_snapshot 存在但无法执行，检查 binfmt_misc：bash toolchain/enable_qemu.sh"
    exit 3
  fi
else
  echo "[warn] 未找到 $GS（若未构建过 android-arm64 release 可忽略）"
fi

#!/bin/bash
# 让 ARM64 宿主透明执行 x86_64 二进制（Flutter SDK / Android build-tools 均为 x86_64 发行版）
# 依据：Flutter 官方 Linux SDK 只有 x86-64；Android build-tools 的 aapt2 亦只有 x86_64
# 做法：挂载 binfmt_misc 并注册 qemu-x86_64-static 作为 ELF x86-64 的解释器
set -euo pipefail

if [ ! -e /proc/sys/fs/binfmt_misc/register ]; then
  mount -t binfmt_misc none /proc/sys/fs/binfmt_misc
fi

REG=/proc/sys/fs/binfmt_misc/register
if grep -q qemu-x86_64 /proc/sys/fs/binfmt_misc/status 2>/dev/null; then
  echo "qemu-x86_64 已注册"
  exit 0
fi

# magic: \x7fELF + class64 + LE + version1 + pad + e_type=2 + e_machine=0x3e(x86-64)
echo ':qemu-x86_64:M::\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\x3e\x00:\xff\xff\xff\xff\xff\xff\xff\x00\xff\xff\xff\xff\xff\xff\xff\xff\xfe\xff\xff\xff:/usr/bin/qemu-x86_64-static:F' > "$REG"
echo "已注册 qemu-x86_64 → /usr/bin/qemu-x86_64-static"
cat /proc/sys/fs/binfmt_misc/qemu-x86_64

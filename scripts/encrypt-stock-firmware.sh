#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# ==============================================================================
# Encrypt U60 Pro stock WCN7850 firmware archive (u60-fw.tar.gz) for GitHub Actions
#
# Output: firmware/u60-fw.tar.gz.enc (AES-256-CBC + PBKDF2)
# Usage:
#   ./scripts/encrypt-stock-firmware.sh /path/to/u60-fw.tar.gz
#   U60_FW_PASSPHRASE='your-strong-password' ./scripts/encrypt-stock-firmware.sh /path/to/u60-fw.tar.gz
# ==============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_FILE="$REPO_ROOT/firmware/u60-fw.tar.gz.enc"

if [ "$#" -lt 1 ] || [ "$1" = "-h" ] || [ "$1" = "--help" ]; then
    cat <<'EOF'
用法:
  ./scripts/encrypt-stock-firmware.sh <u60-fw.tar.gz 路径> [输出文件路径]

说明:
  将从 U60 Pro 原厂系统打包导出的 u60-fw.tar.gz 使用 AES-256-CBC (PBKDF2)
  加密保存到 firmware/u60-fw.tar.gz.enc，供 GitHub Actions 自动编译时解密使用。

  可通过环境变量 U60_FW_PASSPHRASE 指定密码，或运行后交互输入。
  请将同一密码添加到 GitHub 仓库的 Secret: U60_FW_PASSPHRASE
EOF
    exit 0
fi

IN_FILE="$1"
[ "$#" -ge 2 ] && OUT_FILE="$2"

if [ ! -f "$IN_FILE" ]; then
    echo "ERROR: 找不到输入的固件压缩包: $IN_FILE" >&2
    exit 1
fi

command -v openssl >/dev/null 2>&1 || { echo "ERROR: 未安装 openssl" >&2; exit 1; }

# 校验压缩包内是否包含必须的 4 个原厂固件文件
LISTING="$(tar -tzf "$IN_FILE" 2>/dev/null || true)"
for req in amss20.bin phy_ucode20.elf bdwlan.elf regdb.bin; do
    if ! printf '%s\n' "$LISTING" | grep -Eq "(^|/)${req}$"; then
        echo "ERROR: $IN_FILE 中缺少必须文件: $req" >&2
        exit 1
    fi
done

mkdir -p "$(dirname "$OUT_FILE")"

if [ -n "${U60_FW_PASSPHRASE:-}" ]; then
    openssl enc -aes-256-cbc -pbkdf2 -iter 100000 -salt \
        -in "$IN_FILE" \
        -out "$OUT_FILE" \
        -pass env:U60_FW_PASSPHRASE
else
    echo "请输入加密密码（后续需将该密码配置到 GitHub Secret: U60_FW_PASSPHRASE）："
    openssl enc -aes-256-cbc -pbkdf2 -iter 100000 -salt \
        -in "$IN_FILE" \
        -out "$OUT_FILE"
fi

echo "[OK] 已生成加密固件文件: $OUT_FILE ($(du -h "$OUT_FILE" | awk '{print $1}'))"
echo "下一步："
echo "  1. 在 GitHub 仓库 Settings -> Secrets and variables -> Actions 中新增 Secret: U60_FW_PASSPHRASE"
echo "  2. git add firmware/u60-fw.tar.gz.enc && git commit -m 'chore: add encrypted stock wifi firmware' && git push"

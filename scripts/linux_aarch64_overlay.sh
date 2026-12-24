#!/usr/bin/env bash
# Writes the Linux aarch64 variant of src/ to <out-dir>.
#
# Constants passed straight to libc and struct offsets in src/ are the x86_64 ones, and
# Rul has no conditional compilation. This script rewrites exactly the lines that differ
# on aarch64. (SysOpenAt / SysStat opcodes are translated by Rul; leave them alone.)
#
# Usage: scripts/linux_aarch64_overlay.sh <out-dir>
set -euo pipefail

OUT_DIR="${1:?usage: linux_aarch64_overlay.sh <out-dir>}"
OVERLAY_NAME="linux aarch64 overlay"
# shellcheck source=scripts/overlay_lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/overlay_lib.sh"

# --- fstatat: st_mode is at offset 16 of struct stat (x86_64: 24) --------------------
edit server/tenant_pool.rul 1 'const OFF_STAT_MODE = 13400' 'const OFF_STAT_MODE = 13392'
edit server/tenant_pool.rul 1 'const O_NOFOLLOW = 131072' 'const O_NOFOLLOW = 32768'

# --- openat: O_DIRECTORY (0x4000) | O_NOFOLLOW (0x8000) | O_CLOEXEC ------------------
# On aarch64 the x86_64 value means O_DIRECT | O_LARGEFILE | O_CLOEXEC.
edit core/canonical.rul 1 'const OPENAT_DIR_FLAGS = 720896' 'const OPENAT_DIR_FLAGS = 573440'

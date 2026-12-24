#!/usr/bin/env bash
# Writes the macOS (Apple Silicon) variant of src/ to <out-dir>.
#
# FFI symbol names, constants passed to libc and struct offsets in src/ are the Linux
# ones, and Rul has no conditional compilation. This script rewrites exactly the lines
# that differ on Darwin. Every edit states how many lines it must match; a mismatch
# fails the build, so a change in src/ cannot silently skip the macOS edit.
#
# Usage: scripts/darwin_overlay.sh <out-dir>
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${1:?usage: darwin_overlay.sh <out-dir>}"

rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR"
cp -R "$ROOT_DIR/src/." "$OUT_DIR/"

# edit <file> <count> <old-line> <new-text>: whole-line match ignoring indentation.
edit() {
  local file="$OUT_DIR/$1" count="$2"
  if ! OLD="$3" NEW="$4" WANT="$count" awk '
    {
      body = $0; sub(/^[ \t]+/, "", body)
      if (body == ENVIRON["OLD"]) {
        indent = substr($0, 1, length($0) - length(body))
        n = split(ENVIRON["NEW"], lines, "\n")
        for (i = 1; i <= n; i++) print indent lines[i]
        hits++
        next
      }
      print
    }
    END { if (hits + 0 != ENVIRON["WANT"] + 0) exit 1 }
  ' "$file" >"$file.tmp"; then
    echo "error: darwin overlay: $1: expected $count line(s) equal to: $3" >&2
    exit 1
  fi
  mv "$file.tmp" "$file"
}

LIBC='lib="libc.so.6"'

# --- errno: glibc __errno_location() is __error() on Darwin --------------------------
edit server/tenant_pool.rul 1 \
  "ffi 5 $LIBC sym=\"__errno_location\" params=none ret=i64 worker_safe=true" \
  "ffi 5 $LIBC sym=\"__error\" params=none ret=i64 worker_safe=true"
edit server/extractor.rul 1 \
  "ffi 9 $LIBC sym=\"__errno_location\" params=none ret=i64 worker_safe=true" \
  "ffi 9 $LIBC sym=\"__error\" params=none ret=i64 worker_safe=true"

# --- fstatat: AT_FDCWD, AT_SYMLINK_NOFOLLOW, st_mode at offset 4 of struct stat ------
edit server/tenant_pool.rul 1 'const AT_SYMLINK_NOFOLLOW = 256' 'const AT_SYMLINK_NOFOLLOW = 32'
edit server/tenant_pool.rul 1 'const OFF_STAT_MODE = 13400' 'const OFF_STAT_MODE = 13380'
edit server/tenant_pool.rul 1 '$h13_atcwd = ConstI64 AT_FDCWD' '$h13_atcwd = ConstI64 -2'
edit server/tenant_pool.rul 1 '$f22_atcwd = ConstI64 AT_FDCWD' '$f22_atcwd = ConstI64 -2'

# --- openat: AT_FDCWD and O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC ---------------------------
# (SysOpenAt / SysStat opcodes take the Linux values on every target; leave them alone.)
edit core/canonical.rul 1 '$f31_oa_atcwd = ConstI64 AT_FDCWD' '$f31_oa_atcwd = ConstI64 -2'
edit core/canonical.rul 1 'const OPENAT_DIR_FLAGS = 720896' 'const OPENAT_DIR_FLAGS = 17826048'

# --- directory listing: getdents64 -> __getdirentries64(fd, buf, len, &position) -----
# struct dirent keeps d_reclen at +16 but has d_name at +21 (Linux: +19). The position
# output goes to scratch_a (slot 10): the verifier forbids aliasing the dents slot.
edit core/canonical.rul 1 \
  "ffi 1 $LIBC sym=\"getdents64\" params=i64,ptr_mut,i64 ret=i64 worker_safe=true" \
  "ffi 1 $LIBC sym=\"__getdirentries64\" params=i64,ptr_mut,i64,ptr_mut ret=i64 worker_safe=true"
edit core/canonical.rul 1 \
  '%nread = FfiCall i64x1 a=1 b=$f31_gd_fd c=$f31_gd_buf d=$f31_gd_cap' \
  '$f31_gd_posoff = ConstI64 0
$f31_gd_poslen = ConstI64 8
$f31_gd_pos = FfiBuf i64x1 a=10 b=ptr_mut c=$f31_gd_posoff d=$f31_gd_poslen
CallArg i64x1 proof=1 a=$f31_gd_pos b=none c=none
%nread = FfiCall i64x1 a=1 b=$f31_gd_fd c=$f31_gd_buf d=$f31_gd_cap'
edit core/canonical.rul 1 '$f31_hdr_end = Add %dent_pos 19' '$f31_hdr_end = Add %dent_pos 21'
edit core/canonical.rul 1 '$f31_rl_sm = CmpLt %reclen 20' '$f31_rl_sm = CmpLt %reclen 22'
edit core/canonical.rul 1 '%name_off = Add $f31_rec_off 19' '%name_off = Add $f31_rec_off 21'
edit core/canonical.rul 1 '$f31_max_nlen = Sub %reclen 19' '$f31_max_nlen = Sub %reclen 21'

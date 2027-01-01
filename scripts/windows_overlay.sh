#!/usr/bin/env bash
# Writes the Windows x86_64 variant of src/ to <out-dir>.
#
# src/ calls glibc and uses Linux constants and struct layouts. This script rewrites
# the lines that differ on Windows: UCRT names, Winsock, directory listing, paths and
# stop signals. Every edit states how many lines it must match; a mismatch fails the
# build, so a change in src/ cannot silently skip the Windows edit.
#
# FFI `int` returns are not sign-extended by the Rul Windows backend: every call whose
# result is compared with zero must pass through a sext32 function first.
#
# Usage: scripts/windows_overlay.sh <out-dir>
set -euo pipefail

OUT_DIR="${1:?usage: windows_overlay.sh <out-dir>}"
OVERLAY_NAME="windows overlay"
# shellcheck source=scripts/overlay_lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/overlay_lib.sh"

LIBC='lib="libc.so.6"'
WS='lib="ws2_32.dll"'
K32='lib="kernel32.dll"'

# decl <file> <id> <glibc-symbol> <new-declaration-after-"ffi <id> ">
decl() {
  local params
  params="$(grep -E "^ffi $2 $LIBC sym=\"$3\" " "$OUT_DIR/$1" || true)"
  edit "$1" 1 "$params" "ffi $2 $4"
}
# rename <file> <id> <glibc-symbol> <ucrt-symbol>: same signature, other export.
rename() {
  local line
  line="$(grep -E "^ffi $2 $LIBC sym=\"$3\" " "$OUT_DIR/$1" || true)"
  edit "$1" 1 "$line" "${line/sym=\"$3\"/sym=\"$4\"}"
}

# --- home directory: Windows sets USERPROFILE, not HOME ------------------------------
for f in bin/hook.rul bin/nepd.rul bin/cli_ops.rul bin/cli_io.rul bin/cli_import.rul; do
  edit "$f" 1 'ENV_HOME = "HOME"' 'ENV_HOME = "USERPROFILE"'
done

# --- file system: UCRT names ---------------------------------------------------------
# declared, never called; the signature must match the other modules
decl bin/hook.rul 3 realpath "$LIBC sym=\"_fullpath\" params=ptr_mut,ptr_nul,i64 ret=i64 worker_safe=true"
rename bin/hook.rul 4 lseek _lseeki64    # declared, never called
rename bin/cli_import.rul 3 mkdir _mkdir
rename bin/cli_ops.rul 3 mkdir _mkdir
rename bin/cli_ops.rul 4 access _access
rename bin/nepd.rul 3 getcwd _getcwd
rename bin/nepd.rul 4 mkdir _mkdir
rename bin/cli_io.rul 3 mkdir _mkdir
rename bin/cli_io.rul 4 access _access
decl bin/cli_io.rul 5 open "$LIBC sym=\"_open\" params=i64,ptr_nul,i64,i64 ret=i64 worker_safe=true" # never called
rename bin/cli_io.rul 6 close _close # declared, never called
rename bin/cli_io.rul 8 unlink _unlink
rename bin/cli_io.rul 9 chmod _chmod # only the read-only bit; see README

# _access() has no execute bit and aborts on mode 1: test for existence instead.
edit bin/cli_ops.rul 1 '$f40_xok = ConstI64 1' '$f40_xok = ConstI64 0'

# getcwd() returns backslashes: both separators end the project directory name.
edit bin/nepd.rul 1 '$w5_tsl = CmpEq $w5_tc 47' '$w5_tsa = CmpEq $w5_tc 47
$w5_tsb = CmpEq $w5_tc 92
$w5_tsl = MaskOr $w5_tsa $w5_tsb'
edit bin/nepd.rul 1 '$w5_bsl = CmpEq $w5_bc 47' '$w5_bsa = CmpEq $w5_bc 47
$w5_bsb = CmpEq $w5_bc 92
$w5_bsl = MaskOr $w5_bsa $w5_bsb'

# mkdir_parent across all 4 CLI modules: recognize both '/' and '\', skip _mkdir("C:").
for spec in \
  "bin/cli_ops.rul f35 4 OFF_TMP 3" \
  "bin/cli_io.rul f43 4 OFF_TMP 3" \
  "bin/cli_import.rul mk 4 OFF_TMP 3" \
  "bin/nepd.rul f40 0 0 4"; do
  read -r f p reg base fid <<<"$spec"
  edit "$f" 1 "\$${p}_is = CmpEq %ch 47" "\$w_${p}_isa = CmpEq %ch 47
\$w_${p}_isb = CmpEq %ch 92
\$${p}_is = MaskOr \$w_${p}_isa \$w_${p}_isb"
  edit "$f" 1 "\$${p}_sl = CmpEq %ch 47" "\$w_${p}_sla = CmpEq %ch 47
\$w_${p}_slb = CmpEq %ch 92
\$${p}_sl = MaskOr \$w_${p}_sla \$w_${p}_slb"
  if [[ "$base" == "0" ]]; then
    load_b1="\$w_${p}_b1 = RegionLoad u8x1 ${reg} 1"
    load_eb1="\$w_${p}_eb1 = RegionLoad u8x1 ${reg} 1"
  else
    load_b1="\$w_${p}_p1 = Add ${base} 1
\$w_${p}_b1 = RegionLoad u8x1 ${reg} \$w_${p}_p1"
    load_eb1="\$w_${p}_ep1 = Add ${base} 1
\$w_${p}_eb1 = RegionLoad u8x1 ${reg} \$w_${p}_ep1"
  fi
  edit "$f" 1 "\$${p}_mk = MaskAnd \$${p}_sl \$${p}_gt0" "\$w_${p}_mk0 = MaskAnd \$${p}_sl \$${p}_gt0
\$w_${p}_i2 = CmpEq %i 2
${load_b1}
\$w_${p}_c1 = Cast \$w_${p}_b1
\$w_${p}_col = CmpEq \$w_${p}_c1 58
\$w_${p}_drv = MaskAnd \$w_${p}_i2 \$w_${p}_col
\$w_${p}_ndrv = MaskNot \$w_${p}_drv
\$${p}_mk = MaskAnd \$w_${p}_mk0 \$w_${p}_ndrv"
  edit "$f" 1 "_ = FfiCall i64x1 a=${fid} b=\$${p}_pb2 c=\$${p}_md2 d=none" "\$w_${p}_e2 = CmpEq %last_sl 2
${load_eb1}
\$w_${p}_ec1 = Cast \$w_${p}_eb1
\$w_${p}_ecol = CmpEq \$w_${p}_ec1 58
\$w_${p}_edrv = MaskAnd \$w_${p}_e2 \$w_${p}_ecol
\$w_${p}_edo = MaskNot \$w_${p}_edrv
If \$w_${p}_edo
  _ = FfiCall i64x1 a=${fid} b=\$${p}_pb2 c=\$${p}_md2 d=none
End"
done

# hook transcriptPath safety: accept both '/' and '\', reject UNC & drive-relative paths,
# and skip SysStat("C:") at index 2 while still lstat'ing every real path component.
edit bin/hook.rul 1 '$f34_sl = CmpEq %ch 47' '$w34_sla = CmpEq %ch 47
$w34_slb = CmpEq %ch 92
$f34_sl = MaskOr $w34_sla $w34_slb'
edit bin/hook.rul 1 '%hl = Call 17(ENV_HOME.off, ENV_HOME.len, OFF_DD, DD_MAX)' '$w42_ge2 = CmpGt %len 1
If $w42_ge2
  $w42_b0 = RegionLoad u8x1 4 OFF_TP
  $w42_c0 = Cast $w42_b0
  $w42_p1 = Add OFF_TP 1
  $w42_b1 = RegionLoad u8x1 4 $w42_p1
  $w42_c1 = Cast $w42_b1
  $w42_s0a = CmpEq $w42_c0 47
  $w42_s0b = CmpEq $w42_c0 92
  $w42_s0 = MaskOr $w42_s0a $w42_s0b
  $w42_s1a = CmpEq $w42_c1 47
  $w42_s1b = CmpEq $w42_c1 92
  $w42_s1 = MaskOr $w42_s1a $w42_s1b
  $w42_unc = MaskAnd $w42_s0 $w42_s1
  If $w42_unc
    Return 0
  End
  $w42_col = CmpEq $w42_c1 58
  If $w42_col
    $w42_lt3 = CmpLt %len 3
    If $w42_lt3
      Return 0
    End
    $w42_p2 = Add OFF_TP 2
    $w42_b2 = RegionLoad u8x1 4 $w42_p2
    $w42_c2 = Cast $w42_b2
    $w42_s2a = CmpEq $w42_c2 47
    $w42_s2b = CmpEq $w42_c2 92
    $w42_s2 = MaskOr $w42_s2a $w42_s2b
    $w42_nots2 = MaskNot $w42_s2
    If $w42_nots2
      Return 0
    End
  End
End
%hl = Call 17(ENV_HOME.off, ENV_HOME.len, OFF_DD, DD_MAX)'
edit bin/hook.rul 1 '$f42_sl = CmpEq $f42_sc 47' '$w42_hla = CmpEq $f42_sc 47
$w42_hlb = CmpEq $f42_sc 92
$f42_sl = MaskOr $w42_hla $w42_hlb'
edit bin/hook.rul 1 '$f42_isslash = CmpEq %ch 47' '$w42_isa = CmpEq %ch 47
$w42_isb = CmpEq %ch 92
$f42_isslash = MaskOr $w42_isa $w42_isb'
edit bin/hook.rul 1 '$f42_chk = MaskAnd $f42_chk0 $f42_deep' '$w42_chk1 = MaskAnd $f42_chk0 $f42_deep
$w42_i2 = CmpEq %i 2
$w42_d1p = Add OFF_TP 1
$w42_d1b = RegionLoad u8x1 4 $w42_d1p
$w42_d1c = Cast $w42_d1b
$w42_dcol = CmpEq $w42_d1c 58
$w42_skip = MaskAnd $w42_i2 $w42_dcol
$w42_keep = MaskNot $w42_skip
$f42_chk = MaskAnd $w42_chk1 $w42_keep'

# rename() does not replace an existing file: MoveFileExA(REPLACE_EXISTING), 0 = failed.
decl bin/cli_io.rul 7 rename "$K32 sym=\"MoveFileExA\" params=ptr_nul,ptr_nul,i64 ret=i64 worker_safe=true"
for p in f46 f55; do
  edit bin/cli_io.rul 1 "\$${p}_rr = FfiCall i64x1 a=7 b=\$${p}_old c=\$${p}_new d=none" \
    "\$w_${p}_mvf = ConstI64 1
\$${p}_rr = FfiCall i64x1 a=7 b=\$${p}_old c=\$${p}_new d=\$w_${p}_mvf"
  edit bin/cli_io.rul 1 "%rc = Call 33(\$${p}_rr)" "\$w_${p}_mv = Call 33(\$${p}_rr)
\$w_${p}_mvz = CmpEq \$w_${p}_mv 0
%rc = 0
If \$w_${p}_mvz
  %rc = -1
End"
done

# --- shared libraries probed by doctor -----------------------------------------------
decl bin/cli_ops.rul 5 dlopen "$K32 sym=\"LoadLibraryA\" params=ptr_nul,i64 ret=i64 worker_safe=true"
decl bin/cli_ops.rul 6 dlclose "$K32 sym=\"FreeLibrary\" params=i64 ret=i64 worker_safe=true"
edit bin/cli_ops.rul 1 'SEG_LIBSSL = "libssl.so.3"' 'SEG_LIBSSL = "libssl-3-x64.dll"'

# --- tenant pool: realpath, fstatat, errno, usleep -----------------------------------
T=server/tenant_pool.rul
rename $T 0 mkdir _mkdir
rename $T 2 openat _open   # declared, never called
rename $T 3 close _close   # declared, never called
rename $T 5 __errno_location _errno
decl $T 1 realpath "$LIBC sym=\"_fullpath\" params=ptr_mut,ptr_nul,i64 ret=i64 worker_safe=true"
edit $T 1 '%ret = FfiCall i64x1 a=1 b=$f22_rin c=$f22_rout d=none' \
  '%ret = FfiCall i64x1 a=1 b=$f22_rout c=$f22_rin d=$f22_pmax'
# fstatat -> SysStat (reparse points report S_IFLNK with AT_SYMLINK_NOFOLLOW).
# SysStat writes 8 i64 words; nep.tp_meta[4000..4008) is unused.
rename $T 4 fstatat _abs64 # no longer called
edit $T 1 'func_region_effect func=13 slots=1,2 pre=owned post=owned' \
  'func_region_effect func=13 slots=0..=2 pre=owned post=owned'
edit $T 1 'const OFF_ERRNO_BUF = 13520' 'const OFF_ERRNO_BUF = 13520
const STAT_OUT = 4000
const STAT_OUT_MODE = 4001'
edit $T 1 'CallArg i64x1 proof=1 a=$h13_atnf b=none c=none' \
  '$w13_out = ConstI64 STAT_OUT
CallArg i64x1 a=$h13_z0 b=%plen c=$h13_atnf'
edit $T 1 '%rc = FfiCall i64x1 a=4 b=$h13_atcwd c=$h13_pbuf d=$h13_sbuf' \
  '%rc = SysStat i64x1 a=$h13_atcwd b=2 c=0 d=$w13_out'
edit $T 1 'CallArg i64x1 proof=1 a=$f22_atnf b=none c=none' \
  '$w22_out = ConstI64 STAT_OUT
CallArg i64x1 a=$f22_z0 b=%rlen c=$f22_atnf'
edit $T 1 '%rc = FfiCall i64x1 a=4 b=$f22_atcwd c=$f22_sp d=$f22_sb' \
  '%rc = SysStat i64x1 a=$f22_atcwd b=2 c=0 d=$w22_out'
edit $T 2 '%st_mode = Call 4(OFF_STAT_MODE)' '%st_mode = RegionLoad i64x1 0 STAT_OUT_MODE'
# SysStat returns -errno directly rather than setting UCRT _errno().
edit $T 1 '%err = Call 5()' '%err = Sub 0 %rc'
decl $T 7 usleep "$K32 sym=\"Sleep\" params=i64 ret=i64 worker_safe=true" # milliseconds
for v in f23_us0 f23_us1 f24_us0 f24_us1; do
  edit $T 1 "\$$v = ConstI64 10000" "\$$v = ConstI64 10"
done

# --- canonical sync: _fullpath, _findfirst64 listing, no symlinks --------------------
C=core/canonical.rul
decl $C 3 realpath "$LIBC sym=\"_fullpath\" params=ptr_mut,ptr_nul,i64 ret=i64 worker_safe=true"
edit $C 1 '%ret = FfiCall i64x1 a=3 b=$f18_in c=$f18_out d=none' \
  '%ret = FfiCall i64x1 a=3 b=$f18_out c=$f18_in d=$f18_pmax'
# _fullpath returns backslashes; the inside-root check compares with '/'.
edit $C 1 '$f18_is_z = CmpEq $f18_ri 0' '$w18_bs = CmpEq $f18_ri 92
If $w18_bs
  $w18_fs = Cast u8x1 47
  RegionStore u8x1 0 $f18_rp $w18_fs
End
$f18_is_z = CmpEq $f18_ri 0'
# _fullpath does not resolve links, so no symlink or junction below the root is
# followed (stricter than Linux, which accepts links that stay inside the root).
# Br 5 exits the directory-read Block so _findclose runs before the DFS aborts.
edit $C 1 '%is_lnk = 1' '%err = -2
Br 5'
decl $C 0 openat "$LIBC sym=\"_findfirst64\" params=ptr_nul,ptr_mut ret=i64 worker_safe=true"
decl $C 1 getdents64 "$LIBC sym=\"_findnext64\" params=i64,ptr_mut ret=i64 worker_safe=true"
decl $C 2 close "$LIBC sym=\"_findclose\" params=i64 ret=i64 worker_safe=true"
line="$(grep -E '^ffi 3 ' "$OUT_DIR/$C")"
edit $C 1 "$line" "$line
ffi 4 $LIBC sym=\"setlocale\" params=i64,ptr_nul ret=i64 worker_safe=true"
# File names are UTF-8 only under a UTF-8 locale. ".UTF8" is built at OFF_UTF8.
# Set it before _fullpath so non-ASCII --dir arguments resolve as UTF-8 too.
edit $C 1 '%root_len = Call 18(OFF_INPUT_DIR, %dir_len, OFF_ROOT_REAL)' '$w31_w_lst = Call 32()
%root_len = Call 18(OFF_INPUT_DIR, %dir_len, OFF_ROOT_REAL)'
# The pattern is "<dir>/*"; O_NOFOLLOW becomes an lstat of every directory below the root.
edit $C 1 '$f31_oa_nlen = Add %full_dir_len 1' '$w31_w_below = CmpGt %full_dir_len %root_len
If $w31_w_below
  $w31_w_da = ConstI64 AT_FDCWD
  $w31_w_do2 = ConstI64 OFF_FULL_DIR
  $w31_w_df = ConstI64 AT_SYMLINK_NOFOLLOW
  $w31_w_dout = ConstI64 0
  CallArg i64x1 a=$w31_w_do2 b=%full_dir_len c=$w31_w_df
  %rc = SysStat i64x1 a=$w31_w_da b=0 c=1 d=$w31_w_dout
  $w31_w_dbad = CmpLt %rc 0
  If $w31_w_dbad
    %err = -2
    Br 3
  End
  $w31_w_dmode = RegionLoad i64x1 1 STAT_MODE
  $w31_w_dft = BitAnd $w31_w_dmode S_IFMT
  $w31_w_dlnk = CmpEq $w31_w_dft S_IFLNK
  If $w31_w_dlnk
    %err = -2
    Br 3
  End
End
$w31_sl = Cast u8x1 47
RegionStore u8x1 10 %full_dir_len $w31_sl
$w31_p1 = Add %full_dir_len 1
$w31_star = Cast u8x1 42
RegionStore u8x1 10 $w31_p1 $w31_star
$w31_p2 = Add %full_dir_len 2
RegionStore u8x1 10 $w31_p2 $f31_nulb
$f31_oa_nlen = Add %full_dir_len 3'
edit $C 1 'CallArg i64x1 proof=1 a=$f31_oa_mode b=none c=none' \
  '$w31_oa_doff = ConstI64 OFF_DENTS
$w31_oa_dlen = ConstI64 FIND_DATA_LEN
$w31_oa_data = FfiBuf i64x1 a=0 b=ptr_mut c=$w31_oa_doff d=$w31_oa_dlen'
edit $C 1 '%os_fd = FfiCall i64x1 a=0 b=$f31_oa_atcwd c=$f31_oa_buf d=$f31_oa_flags' \
  '%os_fd = FfiCall i64x1 a=0 b=$f31_oa_buf c=$w31_oa_data d=none
$w31_one = Cast u8x1 1
RegionStore u8x1 0 OFF_FIND_FIRST $w31_one'
edit $C 1 '$f31_gd_cap = ConstI64 DENTS_CAP' '$f31_gd_cap = ConstI64 FIND_DATA_LEN'
edit $C 1 '%nread = FfiCall i64x1 a=1 b=$f31_gd_fd c=$f31_gd_buf d=$f31_gd_cap' \
  '%nread = FIND_DATA_LEN
$w31_fb = RegionLoad u8x1 0 OFF_FIND_FIRST
$w31_fi = Cast $w31_fb
$w31_isfirst = CmpEq $w31_fi 1
If $w31_isfirst
  $w31_zb = Cast u8x1 0
  RegionStore u8x1 0 OFF_FIND_FIRST $w31_zb
Else
  $w31_nx = FfiCall i64x1 a=1 b=$f31_gd_fd c=$f31_gd_buf d=none
  $w31_nxl = BitAnd $w31_nx 4294967295
  $w31_nxe = CmpEq $w31_nxl 0
  $w31_end = MaskNot $w31_nxe
  If $w31_end
    %nread = 0
  End
End'
# struct __finddata64_t: name[260] at offset 40, one record per call.
edit $C 1 '$f31_hdr_end = Add %dent_pos 19' '$f31_hdr_end = Add %dent_pos 40'
edit $C 1 '%reclen = Call 13($f31_rec_len_p)' '%reclen = FIND_DATA_LEN'
edit $C 1 '%name_off = Add $f31_rec_off 19' '%name_off = Add $f31_rec_off 40'
edit $C 1 '$f31_max_nlen = Sub %reclen 19' '$f31_max_nlen = Sub %reclen 40'
edit $C 1 'const DENTS_CAP = 65536' 'const DENTS_CAP = 65536
const FIND_DATA_LEN = 304
const OFF_FIND_FIRST = 37184
const OFF_UTF8 = 37264'
edit $C 1 'proof auto rule=func_sig target=29 lo=0 hi=0 witness=i64' 'proof auto rule=func_sig target=29 lo=0 hi=0 witness=i64
proof auto rule=func_sig target=32 lo=0 hi=0 witness=i64'
line="$(grep -m1 -E '^func_region_effect func=12 ' "$OUT_DIR/$C")"
edit $C 1 "$line" "$line
func_region_effect func=32 slot=0 pre=owned post=owned"
cat >>"$OUT_DIR/$C" <<'RUL'

# Func 32 (Windows): setlocale(LC_ALL, ".UTF8")
Func 32
$w32_dot = Cast u8x1 46
$w32_u = Cast u8x1 85
$w32_t = Cast u8x1 84
$w32_f = Cast u8x1 70
$w32_8 = Cast u8x1 56
$w32_z = Cast u8x1 0
RegionStore u8x1 0 37264 $w32_dot
RegionStore u8x1 0 37265 $w32_u
RegionStore u8x1 0 37266 $w32_t
RegionStore u8x1 0 37267 $w32_f
RegionStore u8x1 0 37268 $w32_8
RegionStore u8x1 0 37269 $w32_z
$w32_all = ConstI64 0
$w32_off = ConstI64 OFF_UTF8
$w32_len = ConstI64 6
RegionLease u8x1 a=0 b=0
$w32_s = FfiBuf i64x1 a=0 b=ptr_nul c=$w32_off d=$w32_len
$w32_r = FfiCall i64x1 a=4 b=$w32_all c=$w32_s d=none
RegionEndLease u8x1 a=0 b=0
End 0
RUL

# --- stop signals: Windows has none; the process is ended by its parent --------------
rename bin/nepd.rul 5 sighold llabs # no longer called
for v in f32_term f32_int; do
  edit bin/nepd.rul 1 "_ = FfiCall i64x1 a=5 b=\$$v c=none d=none" ''
done
H=server/http_mcp_loop.rul
rename $H 0 sigpending abs # no longer called
rename $H 1 sigismember labs
rename $H 3 alarm _rotl
edit $H 1 '$f95_rc = FfiCall i64x1 a=0 b=$f95_b0 c=none d=none' ''
edit $H 1 '$f95_r1 = FfiCall i64x1 a=1 b=$f95_b1 c=$f95_term d=none' '$f95_r1 = ConstI64 0'
edit $H 1 '$f95_r2 = FfiCall i64x1 a=1 b=$f95_b2 c=$f95_int d=none' '$f95_r2 = ConstI64 0'
edit $H 1 '_ = FfiCall i64x1 a=3 b=$f97_s c=none d=none' ''

# --- stdio MCP: poll() does not accept a pipe; wait with PeekNamedPipe ---------------
decl $H 2 poll "$WS sym=\"WSAPoll\" params=ptr_mut,i64,i64 ret=i64 worker_safe=true"
line="$(grep -E '^ffi 3 ' "$OUT_DIR/$H")"
edit $H 1 "$line" "$line
ffi 4 $K32 sym=\"GetStdHandle\" params=i64 ret=i64 worker_safe=true
ffi 5 $K32 sym=\"PeekNamedPipe\" params=i64,i64,i64,i64,ptr_mut,i64 ret=i64 worker_safe=true
ffi 6 $K32 sym=\"Sleep\" params=i64 ret=i64 worker_safe=true"
# 1 = data, end of stream or not a pipe (the read then blocks); 0 = quiet for the timeout.
edit $H 1 '$f99_r = Call 49(0, MAIN_EPOLL_TMO_MS)' '%waited = 0
%r = 0
$w99_in = ConstI64 -10
$w99_h = FfiCall i64x1 a=4 b=$w99_in c=none d=none
Block
  Loop
    $w99_n = ConstI64 0
    $w99_o = ConstI64 OFF_POLLFD
    $w99_l = ConstI64 4
    $w99_z = Cast u8x1 0
    RegionStore u8x1 0 OFF_POLLFD $w99_z
    $w99_o1 = Add OFF_POLLFD 1
    RegionStore u8x1 0 $w99_o1 $w99_z
    $w99_o2 = Add OFF_POLLFD 2
    RegionStore u8x1 0 $w99_o2 $w99_z
    $w99_o3 = Add OFF_POLLFD 3
    RegionStore u8x1 0 $w99_o3 $w99_z
    $w99_av = FfiBuf i64x1 a=0 b=ptr_mut c=$w99_o d=$w99_l
    CallArg i64x1 proof=1 a=$w99_n b=$w99_av c=$w99_n
    $w99_ok = FfiCall i64x1 a=5 b=$w99_h c=$w99_n d=$w99_n
    $w99_okl = BitAnd $w99_ok 4294967295
    $w99_bad = CmpEq $w99_okl 0
    $w99_b0 = RegionLoad u8x1 0 OFF_POLLFD
    $w99_b1 = RegionLoad u8x1 0 $w99_o1
    $w99_b2 = RegionLoad u8x1 0 $w99_o2
    $w99_b3 = RegionLoad u8x1 0 $w99_o3
    $w99_i0 = Cast $w99_b0
    $w99_i1 = Cast $w99_b1
    $w99_i2 = Cast $w99_b2
    $w99_i3 = Cast $w99_b3
    $w99_a = BitOr $w99_i0 $w99_i1
    $w99_b = BitOr $w99_i2 $w99_i3
    $w99_any = BitOr $w99_a $w99_b
    $w99_has = CmpGt $w99_any 0
    $w99_go = MaskOr $w99_bad $w99_has
    If $w99_go
      %r = 1
      Br 2
    End
    $w99_more = CmpLt %waited MAIN_EPOLL_TMO_MS
    $w99_late = MaskNot $w99_more
    BrIf $w99_late 1
    $w99_ms = ConstI64 20
    _ = FfiCall i64x1 a=6 b=$w99_ms c=none d=none
    %waited = Add %waited 20
    Br 0
  End
End
$f99_r = LocalGet 1'
edit $H 1 'Func 99' 'Func 99
local %waited = 0
local %r = 1'

# --- LLM / embedding client (Winsock) ------------------------------------------------
E=server/extractor.rul
for pair in "2 socket socket" "3 connect connect" "5 getsockopt getsockopt" "6 send send" "7 recv recv" "0 getaddrinfo getaddrinfo" "1 freeaddrinfo freeaddrinfo" "4 poll WSAPoll" "8 close closesocket"; do
  read -r id old new <<<"$pair"
  line="$(grep -E "^ffi $id $LIBC sym=\"$old\" " "$OUT_DIR/$E")"
  line="${line/$LIBC/$WS}"
  edit $E 1 "${line/$WS/$LIBC}" "${line/sym=\"$old\"/sym=\"$new\"}"
done
decl $E 9 __errno_location "$WS sym=\"WSAGetLastError\" params=none ret=i64 worker_safe=true"
line="$(grep -E '^ffi 10 ' "$OUT_DIR/$E")"
edit $E 1 "$line" "$line
ffi 11 $WS sym=\"ioctlsocket\" params=i64,i64,ptr_mut ret=i64 worker_safe=true
ffi 12 $WS sym=\"WSAStartup\" params=i64,ptr_mut ret=i64 worker_safe=true"
edit $E 1 '%ep = FfiCall i64x1 a=9 b=none c=none d=none' '$w47_e = FfiCall i64x1 a=9 b=none c=none d=none
$w47_es = Call 42($w47_e)
%ep = 0
Return $w47_es'
edit $E 1 'const AF_INET6 = 10' 'const AF_INET6 = 23'
edit $E 1 'const SOCK_FLAGS = 526337' 'const SOCK_FLAGS = 1'
edit $E 1 'const SOL_SOCKET = 1' 'const SOL_SOCKET = 65535'
edit $E 1 'const SO_ERROR = 4' 'const SO_ERROR = 4103'
edit $E 1 'const MSG_NOSIGNAL = 16384' 'const MSG_NOSIGNAL = 0'
edit $E 1 'const POLLIN = 1' 'const POLLIN = 768'
edit $E 1 'const POLLOUT = 4' 'const POLLOUT = 16'
edit $E 1 'const EINTR = 4' 'const EINTR = 10004'
edit $E 1 'const EAGAIN = 11' 'const EAGAIN = 10035'
edit $E 1 'const EINPROGRESS = 115' 'const EINPROGRESS = 10035'
# struct addrinfo: ai_canonname and ai_addr are in the other order.
edit $E 1 '$f56_a_o = Add OFF_AI_CUR 24' '$f56_a_o = Add OFF_AI_CUR 32'
# WSAPOLLFD: 8-byte SOCKET, events at +8, revents at +10.
edit $E 1 '_ = Call 46(OFF_POLLFD, %fd)' '_ = Call 46(OFF_POLLFD, %fd)
$w48_hi = Add OFF_POLLFD 4
_ = Call 46($w48_hi, 0)'
edit $E 1 '$f48_p4 = Add OFF_POLLFD 4' '$f48_p4 = Add OFF_POLLFD 8'
edit $E 1 '$f48_p5 = Add OFF_POLLFD 5' '$f48_p5 = Add OFF_POLLFD 9'
edit $E 1 '$f48_p6 = Add OFF_POLLFD 6' '$f48_p6 = Add OFF_POLLFD 10'
edit $E 1 '$f48_p7 = Add OFF_POLLFD 7' '$f48_p7 = Add OFF_POLLFD 11'
edit $E 1 '$f48_p8 = ConstI64 8' '$f48_p8 = ConstI64 16'
# Winsock sockets are made non-blocking after creation.
edit $E 1 '%fd = Call 42($f56_fd_raw)' '%fd = Call 42($f56_fd_raw)
_ = Call 46(OFF_SO_ERR, 1)
$w56_cmd = ConstI64 2147772030
$w56_ao = ConstI64 OFF_SO_ERR
$w56_al = ConstI64 4
$w56_arg = FfiBuf i64x1 a=0 b=ptr_mut c=$w56_ao d=$w56_al
$w56_nb = FfiCall i64x1 a=11 b=%fd c=$w56_cmd d=$w56_arg'
# Winsock must be started before getaddrinfo (WSADATA goes to the end of ext.buf).
edit $E 1 '$f56_grc_raw = FfiCall i64x1 a=0 b=$f56_bh c=$f56_bp d=$f56_bhi' \
  '$w56_ver = ConstI64 514
$w56_wo = ConstI64 261632
$w56_wl = ConstI64 512
$w56_wd = FfiBuf i64x1 a=0 b=ptr_mut c=$w56_wo d=$w56_wl
$w56_ws = FfiCall i64x1 a=12 b=$w56_ver c=$w56_wd d=none
CallArg i64x1 proof=1 a=$f56_bres b=none c=none
$f56_grc_raw = FfiCall i64x1 a=0 b=$f56_bh c=$f56_bp d=$f56_bhi'
edit $E 1 '_ = CallArg i64x1 proof=1 a=$f56_bres b=none c=none' ''
# send/recv return C int.
edit $E 1 '%n = FfiCall i64x1 a=6 b=$f57_fdv c=$f57_sb d=$f57_remv' \
  '$w57_n = FfiCall i64x1 a=6 b=$f57_fdv c=$f57_sb d=$f57_remv
%n = Call 42($w57_n)'
for spec in 'f58_sn 6 $f58_fdv1 $f58_sb $f58_srem' 'f58_rn 7 $f58_fdv2 $f58_rbuf $f58_c16k' \
  'f58_hrn 7 $f58_fdv3 $f58_hcb $f58_h16' 'f58_rrn 7 $f58_fdv4 $f58_rcb $f58_r16'; do
  read -r v id b c d <<<"$spec"
  edit $E 1 "\$$v = FfiCall i64x1 a=$id b=$b c=$c d=$d" \
    "\$${v}w = FfiCall i64x1 a=$id b=$b c=$c d=$d
\$$v = Call 42(\$${v}w)"
done

# --- doctor's local HTTP probe (Winsock) ---------------------------------------------
O=bin/cli_ops.rul
for pair in "7 socket socket" "8 connect connect" "9 poll WSAPoll" "10 getsockopt getsockopt" "11 send send" "12 recv recv" "13 close closesocket"; do
  read -r id old new <<<"$pair"
  line="$(grep -E "^ffi $id $LIBC sym=\"$old\" " "$OUT_DIR/$O")"
  moved="${line/$LIBC/$WS}"
  edit $O 1 "$line" "${moved/sym=\"$old\"/sym=\"$new\"}"
done
line="$(grep -E '^ffi 13 ' "$OUT_DIR/$O")"
edit $O 1 "$line" "$line
ffi 14 $WS sym=\"WSAStartup\" params=i64,ptr_mut ret=i64 worker_safe=true"
edit $O 1 'const SOCK_FLAGS = 526337' 'const SOCK_FLAGS = 1'
edit $O 1 'const SOL_SOCKET = 1' 'const SOL_SOCKET = 65535'
edit $O 1 'const SO_ERROR = 4' 'const SO_ERROR = 4103'
edit $O 1 'const POLLIN = 1' 'const POLLIN = 768'
edit $O 1 'const POLLOUT = 4' 'const POLLOUT = 16'
edit $O 1 'const MSG_NOSIGNAL = 16384' 'const MSG_NOSIGNAL = 0'
# The socket is blocking: a refused connect ends the probe, and WSAPoll guards recv.
edit $O 1 '$f39_rfd = FfiCall i64x1 a=7 b=$f39_af c=$f39_sf d=$f39_z0' \
  '$w39_ver = ConstI64 514
$w39_wo = ConstI64 1048000
$w39_wl = ConstI64 512
$w39_wd = FfiBuf i64x1 a=4 b=ptr_mut c=$w39_wo d=$w39_wl
$w39_ws = FfiCall i64x1 a=14 b=$w39_ver c=$w39_wd d=none
$f39_rfd = FfiCall i64x1 a=7 b=$f39_af c=$f39_sf d=$f39_z0'
edit $O 1 '# Poll POLLOUT up to 250ms' '$w39_cbad = CmpLt %rc 0
If $w39_cbad
  _ = FfiCall i64x1 a=13 b=%fd c=none d=none
  Return 0
End'
# WSAPOLLFD for recv: upper half of the SOCKET is zero, events at +8.
edit $O 1 '$f39_ev2 = Cast u8x1 POLLIN' '$f39_ev2 = Cast u8x1 0
$w39_ev3 = Cast u8x1 3
%i = 0
Block
  Loop
    $w39_lt = CmpLt %i 16
    $w39_dn = MaskNot $w39_lt
    BrIf $w39_dn 1
    $w39_p = Add OFF_POLLFD %i
    RegionStore u8x1 4 $w39_p $f39_ev2
    %i = Add %i 1
    Br 0
  End
End'
edit $O 1 '$f39_p8b = ConstI64 8' '$f39_p8b = ConstI64 16'
edit $O 1 '$f39_po2 = ConstI64 OFF_POLLFD' '$w39_p9 = Add OFF_POLLFD 9
RegionStore u8x1 4 $w39_p9 $w39_ev3
$f39_po2 = ConstI64 OFF_POLLFD'
edit $O 1 '%n = FfiCall i64x1 a=11 b=$f39_fdv2 c=$f39_sb d=$f39_rlv' \
  '$w39_sn = FfiCall i64x1 a=11 b=$f39_fdv2 c=$f39_sb d=$f39_rlv
%n = Call 26($w39_sn)'
edit $O 1 '%n = FfiCall i64x1 a=12 b=$f39_fdv3 c=$f39_rb d=$f39_rbl' \
  '$w39_rn = FfiCall i64x1 a=12 b=$f39_fdv3 c=$f39_rb d=$f39_rbl
%n = Call 26($w39_rn)'

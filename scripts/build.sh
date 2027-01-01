#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

RUL_BIN="${RUL_BIN:-rul}"
RUL_STDLIB="${RUL_STDLIB:-}"
RUL_EXT="${RUL_EXT:-}"
RUL_ENZY="${RUL_ENZY:-}"
MAX_REGIONS=64
REGION_BUDGET="${REGION_BUDGET:-60}"

CORE_MODULES=(
  "src/core/vietnamese.rul"
  "src/core/router.rul"
  "src/core/vector_simd.rul"
  "src/core/scorer.rul"
  "src/core/guardrails.rul"
  "src/core/extract_codec.rul"
  "src/core/flush_stats.rul"
)

# Core modules exported through the RLFX v1 C-ABI shared library (no I/O, no extract codec).
SHARED_MODULES=(
  "src/core/vietnamese.rul"
  "src/core/router.rul"
  "src/core/vector_simd.rul"
  "src/core/scorer.rul"
  "src/core/guardrails.rul"
  "src/bin/libnep_core.rul"
)

# <rul --target value>:<expected `file` signature>
# aarch64-macos and x86_64-windows also have their import tables compared with
# scripts/imports/<target>.txt. x86_64-windows is built from build/windows-src (see
# scripts/windows_overlay.sh).
CROSS_TARGETS=(
  "x86_64:ELF 64-bit LSB.*x86-64"
  "aarch64:ELF 64-bit LSB.*ARM aarch64"
  "aarch64-macos:Mach-O 64-bit arm64"
  "x86_64-windows:PE32\\+ executable"
)

require_rul() {
  if ! command -v "$RUL_BIN" >/dev/null 2>&1; then
    echo "error: Rul compiler not found (RUL_BIN=${RUL_BIN}). Install rul v1.3.1+ or set RUL_BIN." >&2
    exit 1
  fi
}

resolve_stdlib() {
  if [[ -n "$RUL_STDLIB" ]]; then
    if [[ ! -d "$RUL_STDLIB" ]]; then
      echo "error: RUL_STDLIB directory does not exist: ${RUL_STDLIB}" >&2
      exit 1
    fi
    return 0
  fi

  local candidate
  for candidate in "$ROOT_DIR/../rul/stdlib" "$ROOT_DIR/../../rul/stdlib"; do
    if [[ -d "$candidate" ]]; then
      RUL_STDLIB="$(cd "$candidate" && pwd)"
      return 0
    fi
  done

  echo "error: RUL_STDLIB is not set and no relative ../rul/stdlib directory was found." >&2
  echo "hint: export RUL_STDLIB=/path/to/rul/stdlib before running ./scripts/build.sh" >&2
  exit 1
}

resolve_rul_ext() {
  if [[ -n "$RUL_EXT" ]]; then
    if [[ ! -d "$RUL_EXT" ]]; then
      echo "error: RUL_EXT directory does not exist: ${RUL_EXT}" >&2
      exit 1
    fi
    if [[ ! -f "${RUL_EXT}/time_iso/time_iso.rul" ]]; then
      echo "error: required rul-ext module not found: ${RUL_EXT}/time_iso/time_iso.rul" >&2
      exit 1
    fi
    return 0
  fi

  local candidate
  for candidate in "$ROOT_DIR/../rul-ext" "$ROOT_DIR/../../rul-ext"; do
    if [[ -f "${candidate}/time_iso/time_iso.rul" ]]; then
      RUL_EXT="$(cd "$candidate" && pwd)"
      return 0
    fi
  done

  echo "error: RUL_EXT is not set and no relative ../rul-ext or ../../rul-ext directory was found." >&2
  echo "hint: export RUL_EXT=/path/to/rul-ext before running ./scripts/build.sh" >&2
  exit 1
}

resolve_enzy() {
  if [[ -n "$RUL_ENZY" ]]; then
    if [[ ! -d "$RUL_ENZY" ]]; then
      echo "error: RUL_ENZY directory does not exist: ${RUL_ENZY}" >&2
      exit 1
    fi
    if [[ ! -f "${RUL_ENZY}/src/wire/enzy_wire.rul" || ! -f "${RUL_ENZY}/src/reactor/enzy_reactor.rul" ]]; then
      echo "error: required Enzy modules not found under: ${RUL_ENZY}/src/{wire,reactor}" >&2
      exit 1
    fi
    return 0
  fi

  local candidate
  for candidate in "$ROOT_DIR/../enzy" "$ROOT_DIR/../../enzy"; do
    if [[ -f "${candidate}/src/wire/enzy_wire.rul" && -f "${candidate}/src/reactor/enzy_reactor.rul" ]]; then
      RUL_ENZY="$(cd "$candidate" && pwd)"
      return 0
    fi
  done

  echo "error: RUL_ENZY is not set and no relative ../enzy or ../../enzy directory was found." >&2
  echo "hint: export RUL_ENZY=/path/to/enzy before running ./scripts/build.sh" >&2
  exit 1
}

cmd_check() {
  require_rul
  local files=()
  local f

  shopt -s nullglob
  for f in src/core/*.rul src/server/*.rul; do
    files+=("$f")
  done
  shopt -u nullglob

  files+=("src/bin/hook.rul" "src/bin/cli_ops.rul" "src/bin/cli_io.rul" "src/bin/cli_import.rul" "src/bin/nepd.rul" "src/bin/libnep_core.rul" "tests/core_diff_test.rul")

  if (( ${#files[@]} == 0 )); then
    echo "error: no .rul source files found to check." >&2
    exit 1
  fi

  # Fma compiles to FMA3 on x86-64 and dies with SIGILL on CPUs that lack it.
  # Every CI runner has FMA3, so the test suites cannot catch this.
  if grep -rnE --include='*.rul' '=[[:space:]]*Fma([[:space:]]|$)' src; then
    echo "error: Fma op found in src/; use Mul + Add (x86-64 baseline has no FMA3)." >&2
    exit 1
  fi

  echo "==> Checking ${#files[@]} Rul modules..."
  for f in "${files[@]}"; do
    if [[ ! -f "$f" ]]; then
      echo "error: missing required module: $f" >&2
      exit 1
    fi
    "$RUL_BIN" check --module "$f"
  done
  echo "==> All module checks passed."
}

cmd_test_core() {
  require_rul
  resolve_stdlib
  resolve_rul_ext
  mkdir -p build

  local req
  for req in "$RUL_STDLIB/sha256.rul" "$RUL_STDLIB/json_tape.rul"; do
    if [[ ! -f "$req" ]]; then
      echo "error: required stdlib module not found: $req" >&2
      exit 1
    fi
  done

  echo "==> Linking core differential test harness (RUL_STDLIB=${RUL_STDLIB}, RUL_EXT=${RUL_EXT})..."
  "$RUL_BIN" link --optimize \
    "$RUL_STDLIB/sha256.rul" \
    "$RUL_STDLIB/json_tape.rul" \
    "$RUL_EXT/time_iso/time_iso.rul" \
    "${CORE_MODULES[@]}" \
    src/server/http_wire.rul \
    src/server/mcp_proto.rul \
    tests/core_diff_test.rul \
    -o build/core_diff_test.rl

  echo "==> Running dual-execution differential test (Tier 0 == Native AOT)..."
  local diff_out
  diff_out="$("$RUL_BIN" run --diff-ro build/core_diff_test.rl 2>&1)"
  printf '%s\n' "$diff_out"
  local test_rc
  test_rc="$(printf '%s\n' "$diff_out" | sed -nE 's/.*Output_i64=(-?[0-9]+).*/\1/p' | tail -n 1)"
  if [[ -z "$test_rc" ]] || (( test_rc <= 0 )); then
    echo "error: core differential test suite failed (Output_i64=${test_rc:-missing})." >&2
    exit 1
  fi
  echo "==> Core differential tests passed (${test_rc} assertions, Tier 0 == Native AOT bit-exact)."
}

# link_nepd <source-dir> <output.rl>: link nepd and enforce the static region budget.
link_nepd() {
  local src="$1" out="$2"
  require_rul
  resolve_stdlib
  resolve_rul_ext
  resolve_enzy
  mkdir -p build

  local stdlib_files=(
    "$RUL_STDLIB/sqlite_stmt.rul"
    "$RUL_STDLIB/json_tape.rul"
    "$RUL_STDLIB/sha256.rul"
    "$RUL_STDLIB/http_client.rul"
    "$RUL_STDLIB/tls.rul"
    "$RUL_STDLIB/slab.rul"
  )
  local f
  for f in "${stdlib_files[@]}"; do
    if [[ ! -f "$f" ]]; then
      echo "error: required stdlib module not found: $f" >&2
      exit 1
    fi
  done

  echo "==> Linking ${out} from ${src} (RUL_STDLIB=${RUL_STDLIB}, RUL_EXT=${RUL_EXT}, RUL_ENZY=${RUL_ENZY})..."
  local link_json
  if ! link_json="$("$RUL_BIN" link --json --optimize \
    "${stdlib_files[@]}" \
    "$RUL_EXT/time_iso/time_iso.rul" \
    "$RUL_ENZY/src/wire/enzy_wire.rul" \
    "$RUL_ENZY/src/reactor/enzy_reactor.rul" \
    "${CORE_MODULES[@]/#src/$src}" \
    "$src"/core/bitemporal.rul \
    "$src"/core/sqlite_repo.rul \
    "$src"/core/canonical.rul \
    "$src"/server/http_wire.rul \
    "$src"/server/tenant_pool.rul \
    "$src"/server/writer_worker.rul \
    "$src"/server/extractor.rul \
    "$src"/server/debounce.rul \
    "$src"/server/mcp_proto.rul \
    "$src"/server/http_mcp_loop.rul \
    "$src"/bin/hook.rul \
    "$src"/bin/cli_ops.rul \
    "$src"/bin/cli_io.rul \
    "$src"/bin/cli_import.rul \
    "$src"/bin/nepd.rul \
    -o "$out" 2>&1)"; then
    printf '%s\n' "$link_json" >&2
    exit 1
  fi

  local region_count
  region_count="$(printf '%s\n' "$link_json" | sed -nE 's/.*"region_count"[[:space:]]*:[[:space:]]*([0-9]+).*/\1/p' | head -n 1)"
  if [[ -z "$region_count" ]]; then
    echo "error: failed to parse region_count from rul link --json output:" >&2
    printf '%s\n' "$link_json" >&2
    exit 1
  fi

  echo "==> Linked ${out} | Regions: ${region_count} / ${MAX_REGIONS} (budget: <= ${REGION_BUDGET})"
  if (( region_count > MAX_REGIONS )); then
    echo "error: static region limit exceeded (${region_count} > ${MAX_REGIONS})." >&2
    exit 1
  fi
  if (( region_count > REGION_BUDGET )); then
    echo "error: wave region budget exceeded (${region_count} > ${REGION_BUDGET}; hard limit ${MAX_REGIONS})." >&2
    exit 1
  fi

}

# Writes build/darwin-src and links the macOS variant of nepd from it.
link_nepd_darwin() {
  ./scripts/darwin_overlay.sh build/darwin-src
  link_nepd build/darwin-src "$1"
}

# Writes build/linux-aarch64-src and links the Linux aarch64 variant of nepd from it.
link_nepd_linux_aarch64() {
  ./scripts/linux_aarch64_overlay.sh build/linux-aarch64-src
  link_nepd build/linux-aarch64-src "$1"
}

# Writes build/windows-src and links the Windows x86_64 variant of nepd from it.
link_nepd_windows() {
  ./scripts/windows_overlay.sh build/windows-src
  link_nepd build/windows-src "$1"
}

# The variant this machine runs: aarch64-macos, aarch64 (Linux) or x86_64.
host_variant() {
  case "$(uname -s)/$(uname -m)" in
    Darwin/*) echo "aarch64-macos" ;;
    */aarch64 | */arm64) echo "aarch64" ;;
    *) echo "x86_64" ;;
  esac
}

# link_nepd_target <target> <output.rl>: link the source variant for a --target value.
link_nepd_target() {
  case "$1" in
    *macos) link_nepd_darwin "$2" ;;
    *windows) link_nepd_windows "$2" ;;
    aarch64) link_nepd_linux_aarch64 "$2" ;;
    *) link_nepd src "$2" ;;
  esac
}

cmd_build() {
  link_nepd_target "$(host_variant)" build/nepd.rl

  echo "==> Compiling native binary build/nepd..."
  "$RUL_BIN" build --optimize -o build/nepd build/nepd.rl
  echo "==> Build complete: build/nepd"
}

file_size() {
  stat -c '%s' "$1" 2>/dev/null || stat -f '%z' "$1"
}

cmd_cross() {
  require_rul
  if [[ ! -f build/nepd.rl ]]; then
    echo "==> build/nepd.rl missing; running build first..."
    cmd_build
  fi
  if ! command -v file >/dev/null 2>&1; then
    echo "error: 'file' is required to verify binary formats." >&2
    exit 1
  fi

  local entry target pattern out desc rl host
  host="$(host_variant)"
  for entry in "${CROSS_TARGETS[@]}"; do
    target="${entry%%:*}"
    pattern="${entry#*:}"
    out="build/nepd-${target}"
    if [[ "$target" == *windows* ]]; then
      out="${out}.exe"
    fi
    echo "==> Cross-compiling ${out} (--target ${target})..."
    rm -f "$out"
    # build/nepd.rl is the host variant; reuse it only for targets sharing its sources
    # (only x86_64 is built from src/ unchanged).
    rl="build/nepd.rl"
    if [[ "$target" == *macos* || "$target" == "aarch64" || "$target" == *windows* ||
      ("$host" != "x86_64" && "$target" != "$host") ]]; then
      rl="build/nepd-${target}.rl"
      link_nepd_target "$target" "$rl"
    fi
    "$RUL_BIN" build --optimize --target "$target" -o "$out" "$rl"
    if [[ ! -s "$out" ]]; then
      echo "error: ${out} was not produced." >&2
      exit 1
    fi
    desc="$(file -b "$out")"
    if ! printf '%s\n' "$desc" | grep -Eq "$pattern"; then
      echo "error: ${out} has unexpected format: ${desc}" >&2
      echo "       expected to match: ${pattern}" >&2
      exit 1
    fi
    echo "    ${out}: $(file_size "$out") bytes | ${desc}"
    if [[ "$target" == *macos* || "$target" == *windows* ]]; then
      ./scripts/check_imports.sh "$target" "$out"
    fi
  done
  echo "==> Cross-compile complete: ${#CROSS_TARGETS[@]} targets, formats and imports verified."
}

cmd_shared() {
  require_rul
  mkdir -p build

  local so="build/libnep_core.so"
  case "$(uname -s)" in
    Darwin) so="build/libnep_core.dylib" ;;
  esac

  echo "==> Linking build/libnep_core.rl (core modules only)..."
  "$RUL_BIN" link --shared "${SHARED_MODULES[@]}" -o build/libnep_core.rl

  echo "==> Building ${so} + build/nep_core.h (RLFX v1 C-ABI)..."
  "$RUL_BIN" build --shared --header build/nep_core.h -o "$so" build/libnep_core.rl
  echo "    ${so}: $(file_size "$so") bytes | $(file -b "$so" 2>/dev/null || echo unknown)"
  echo "    build/nep_core.h: $(file_size build/nep_core.h) bytes"

  if ! command -v cc >/dev/null 2>&1; then
    echo "error: a C compiler (cc) is required to run the C-ABI harness." >&2
    exit 1
  fi
  echo "==> Compiling and running C-ABI harness (happy path + fail-closed boundaries)..."
  cc -O1 -Wall -Wextra -Werror -I build -o build/cabi_test tests/cabi/cabi_test.c \
    -L build -lnep_core -lm -Wl,-rpath,"$ROOT_DIR/build"
  ./build/cabi_test
}

cmd_e2e() {
  if [[ ! -f tests/integration_e2e.sh ]]; then
    echo "error: tests/integration_e2e.sh not found." >&2
    exit 1
  fi
  echo "==> Running end-to-end integration tests..."
  if [[ -x tests/integration_e2e.sh ]]; then
    ./tests/integration_e2e.sh
  else
    bash ./tests/integration_e2e.sh
  fi
  bash ./tests/mcp_embed_e2e.sh
  bash ./tests/wal_limit_e2e.sh
  bash ./tests/wal_checkpoint_e2e.sh
  bash ./tests/graceful_stop_e2e.sh
  bash ./tests/durable_extraction_e2e.sh
  bash ./tests/nep78_79_e2e.sh
  bash ./tests/nep81_e2e.sh
}

usage() {
  cat <<'EOF'
Usage: ./scripts/build.sh [check|test-core|build|cross|shared|e2e|all]

Commands:
  check      Run static O(N) verification on all core, server, binary, and test modules
  test-core  Link and run core differential tests (Tier 0 == Native AOT)
  build      Link build/nepd.rl, enforce static region budget (<= 60 / 64), and AOT-compile build/nepd
  cross      AOT-compile nepd for x86_64, aarch64, aarch64-macos and x86_64-windows; verify formats and macOS/Windows import lists
  shared     Build build/libnep_core.so + build/nep_core.h (RLFX v1 C-ABI) and run tests/cabi harness
  e2e        Run the tests/*_e2e.sh suites
  all        Run check -> test-core -> build -> cross -> shared (default when no command is specified)

Environment variables:
  RUL_BIN        Path to rul compiler binary (default: rul)
  RUL_STDLIB     Path to rul stdlib directory (auto-detects ../rul/stdlib or ../../rul/stdlib if unset)
  RUL_EXT        Path to rul-ext repository (auto-detects ../rul-ext or ../../rul-ext if unset)
  RUL_ENZY       Path to Enzy repository (auto-detects ../enzy or ../../enzy if unset)
  REGION_BUDGET  Wave static region budget ceiling (default: 60; hard limit: 64)
EOF
}

main() {
  local action="${1:-all}"
  case "$action" in
    check)
      cmd_check
      ;;
    test-core)
      cmd_test_core
      ;;
    build)
      cmd_build
      ;;
    cross)
      cmd_cross
      ;;
    shared)
      cmd_shared
      ;;
    e2e)
      cmd_e2e
      ;;
    all)
      cmd_check
      cmd_test_core
      cmd_build
      cmd_cross
      cmd_shared
      ;;
    -h|--help|help)
      usage
      ;;
    *)
      echo "error: unknown command '${action}'" >&2
      usage >&2
      exit 1
      ;;
  esac
}

main "$@"

#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

RUL_BIN="${RUL_BIN:-rul}"
RUL_STDLIB="${RUL_STDLIB:-}"
RUL_EXT="${RUL_EXT:-}"
MAX_REGIONS=64
REGION_BUDGET="${REGION_BUDGET:-55}"

CORE_MODULES=(
  "src/core/vietnamese.rul"
  "src/core/router.rul"
  "src/core/vector_simd.rul"
  "src/core/scorer.rul"
  "src/core/guardrails.rul"
  "src/core/extract_codec.rul"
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

cmd_check() {
  require_rul
  local files=()
  local f

  shopt -s nullglob
  for f in src/core/*.rul src/server/*.rul; do
    files+=("$f")
  done
  shopt -u nullglob

  files+=("src/bin/nepd.rul" "tests/core_diff_test.rul")

  if (( ${#files[@]} == 0 )); then
    echo "error: no .rul source files found to check." >&2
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

cmd_build() {
  require_rul
  resolve_stdlib
  resolve_rul_ext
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

  echo "==> Linking build/nepd.rl (RUL_STDLIB=${RUL_STDLIB}, RUL_EXT=${RUL_EXT})..."
  local link_json
  if ! link_json="$("$RUL_BIN" link --json --optimize \
    "${stdlib_files[@]}" \
    "$RUL_EXT/time_iso/time_iso.rul" \
    "${CORE_MODULES[@]}" \
    src/core/bitemporal.rul \
    src/core/sqlite_repo.rul \
    src/core/canonical.rul \
    src/server/http_wire.rul \
    src/server/tenant_pool.rul \
    src/server/writer_worker.rul \
    src/server/extractor.rul \
    src/server/debounce.rul \
    src/server/mcp_proto.rul \
    src/server/http_mcp_loop.rul \
    src/bin/nepd.rul \
    -o build/nepd.rl 2>&1)"; then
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

  echo "==> Linked build/nepd.rl | Regions: ${region_count} / ${MAX_REGIONS} (budget: <= ${REGION_BUDGET})"
  if (( region_count > MAX_REGIONS )); then
    echo "error: static region limit exceeded (${region_count} > ${MAX_REGIONS})." >&2
    exit 1
  fi
  if (( region_count > REGION_BUDGET )); then
    echo "error: wave region budget exceeded (${region_count} > ${REGION_BUDGET}; hard limit ${MAX_REGIONS})." >&2
    exit 1
  fi

  echo "==> Compiling native binary build/nepd..."
  "$RUL_BIN" build --optimize -o build/nepd build/nepd.rl
  echo "==> Build complete: build/nepd"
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
}

usage() {
  cat <<'EOF'
Usage: ./scripts/build.sh [check|test-core|build|e2e|all]

Commands:
  check      Run static O(N) verification on all core, server, binary, and test modules
  test-core  Link and run core differential tests (Tier 0 == Native AOT)
  build      Link build/nepd.rl, enforce static region budget (<= 55 / 64), and AOT-compile build/nepd
  e2e        Run ./tests/integration_e2e.sh
  all        Run check -> test-core -> build (default when no command is specified)

Environment variables:
  RUL_BIN        Path to rul compiler binary (default: rul)
  RUL_STDLIB     Path to rul stdlib directory (auto-detects ../rul/stdlib or ../../rul/stdlib if unset)
  RUL_EXT        Path to rul-ext repository (auto-detects ../rul-ext or ../../rul-ext if unset)
  REGION_BUDGET  Wave static region budget ceiling (default: 55; hard limit: 64)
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
    e2e)
      cmd_e2e
      ;;
    all)
      cmd_check
      cmd_test_core
      cmd_build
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

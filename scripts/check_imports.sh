#!/usr/bin/env bash
# Compares the import table of a cross-built nepd with the reviewed list in
# scripts/imports/<target>.txt. A format check alone does not show whether the
# loader can resolve the symbols (#21, #25).
#
# List format, one import per line: "<library> <symbol>", followed by " unresolved"
# when the target system does not export it (the executable then cannot start).
#
# Usage: scripts/check_imports.sh <aarch64-macos|x86_64-windows> <binary> [--update]
#   --update rewrites the list, keeping the "unresolved" marks of unchanged lines.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
target="${1:?usage: check_imports.sh <target> <binary> [--update]}"
binary="${2:?usage: check_imports.sh <target> <binary> [--update]}"
expected="$ROOT_DIR/scripts/imports/${target}.txt"
export LC_ALL=C

objdump="$(command -v llvm-objdump || ls /usr/bin/llvm-objdump-* 2>/dev/null | sort -V | tail -n 1 || true)"
if [[ -z "$objdump" ]]; then
  echo "error: llvm-objdump is required to read the import table." >&2
  exit 1
fi

case "$target" in
  *macos)
    actual="$("$objdump" --macho --bind "$binary" |
      awk '$1 ~ /^__/ && NF >= 7 { print $(NF-1), $NF }' | sort -u)"
    ;;
  *windows)
    actual="$("$objdump" -p "$binary" |
      awk '/DLL Name:/ { dll = tolower($3); names = 0; next }
           /Hint\/Ord +Name/ { names = 1; next }
           NF != 2 { names = 0; next }
           names { print dll, $2 }' | sort -u)"
    ;;
  *)
    echo "error: no import check for target ${target}" >&2
    exit 1
    ;;
esac

if [[ -z "$actual" ]]; then
  echo "error: no imports read from ${binary}" >&2
  exit 1
fi

if [[ "${3:-}" == "--update" ]]; then
  marked="$(awk '$3 == "unresolved" { print $1, $2 }' "$expected" 2>/dev/null || true)"
  while read -r lib sym; do
    if grep -qxF "$lib $sym" <<<"$marked"; then
      echo "$lib $sym unresolved"
    else
      echo "$lib $sym"
    fi
  done <<<"$actual" >"$expected"
  echo "    wrote ${expected}"
  exit 0
fi

listed="$(awk '{ print $1, $2 }' "$expected" | sort -u)"
added="$(comm -23 <(printf '%s\n' "$actual") <(printf '%s\n' "$listed"))"
removed="$(comm -13 <(printf '%s\n' "$actual") <(printf '%s\n' "$listed"))"
if [[ -n "$added" || -n "$removed" ]]; then
  echo "error: ${target} imports differ from scripts/imports/${target}.txt" >&2
  [[ -n "$added" ]] && printf 'not in the list:\n%s\n' "$added" >&2
  [[ -n "$removed" ]] && printf 'listed but no longer imported:\n%s\n' "$removed" >&2
  echo "Confirm every new symbol exists on the target, then run with --update." >&2
  exit 1
fi

unresolved="$(grep -c ' unresolved$' "$expected" || true)"
echo "    ${target}: $(wc -l <"$expected" | tr -d ' ') imports match the list (${unresolved} marked unresolved)"

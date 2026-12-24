# Sourced by the *_overlay.sh scripts. Expects OUT_DIR and OVERLAY_NAME.
# Copies src/ to OUT_DIR and provides edit(), which fails the build on a count mismatch.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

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
    echo "error: ${OVERLAY_NAME}: $1: expected $count line(s) equal to: $3" >&2
    exit 1
  fi
  mv "$file.tmp" "$file"
}

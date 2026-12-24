#!/usr/bin/env bash
# Portable smoke test (Linux and macOS): the binary loads, a saved memory is recalled,
# canonical sync walks a directory tree, and `serve --data-dir` opens a tenant database.
# Uses only a throwaway directory; never touches the default store.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NEPD_BIN="${NEPD_BIN:-${ROOT_DIR}/build/nepd}"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/nep-smoke.XXXXXX")"
SERVER_PID=""
cleanup() {
  if [[ -n "$SERVER_PID" ]]; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT
export HOME="$TMP_DIR/home"
mkdir -p "$HOME"
unset NEP_DB NEP_DATA_DIR NEP_CANONICAL_DIR NEP_LLM_PROVIDER NEP_EMBED_PROVIDER NEP_QDRANT_URL
DB="$TMP_DIR/smoke.db"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

echo "==> --version"
"$NEPD_BIN" --version | grep -q '^nepd ' || fail "--version"

echo "==> save / recall round trip"
"$NEPD_BIN" init --db "$DB"
"$NEPD_BIN" save smoke_entity "the blue heron lands at platform seven" --db "$DB"
out="$("$NEPD_BIN" recall smoke_entity "blue heron" --db "$DB" --json)"
printf '%s\n' "$out"
grep -q 'platform seven' <<<"$out" || fail "saved memory was not recalled"

echo "==> sync-canonical over a directory tree (400 files)"
docs="$TMP_DIR/docs"
mkdir -p "$docs/sub/deeper"
for i in $(seq 1 399); do
  printf '# Doc %d\nbody %d\n' "$i" "$i" >"$docs/sub/document-with-a-fairly-long-file-name-$i.md"
done
printf '# Deep\nnested body\n' >"$docs/sub/deeper/deep.md"
out="$("$NEPD_BIN" sync-canonical --dir "$docs" --db "$DB")"
printf '%s\n' "$out"
grep -Eq '"scanned": ?400,' <<<"$out" || fail "expected 400 scanned documents"
grep -Eq '"inserted": ?400,' <<<"$out" || fail "expected 400 inserted documents"

echo "==> sync-canonical rejects a symlink that leaves the directory"
printf '# Outside\n' >"$TMP_DIR/outside.md"
ln -s "$TMP_DIR/outside.md" "$docs/escape.md"
if "$NEPD_BIN" sync-canonical --dir "$docs" --db "$DB" >/dev/null 2>&1; then
  fail "symlink escape was accepted"
fi

echo "==> serve --data-dir: tenant database write and read"
data="$TMP_DIR/tenants"
port=$((20000 + RANDOM % 20000))
"$NEPD_BIN" serve --data-dir "$data" --listen "127.0.0.1:$port" >"$TMP_DIR/serve.log" 2>&1 &
SERVER_PID=$!
up=0
for _ in $(seq 1 50); do
  if curl -fsS "http://127.0.0.1:$port/health" >/dev/null 2>&1; then
    up=1
    break
  fi
  sleep 0.2
done
[[ $up == 1 ]] || { cat "$TMP_DIR/serve.log" >&2; fail "server did not become healthy"; }
post() {
  curl -sS -X POST "http://127.0.0.1:$port$1" -H 'Content-Type: application/json' -d "$2"
}
out="$(post /v1/ingest '{"tenant_id":"acme","entity_id":"smoke_entity","facts":[{"op":"ADD","fact_text":"the green kettle is on shelf nine","tier":"core"}]}')"
printf '%s\n' "$out"
out="$(post /v1/recall '{"tenant_id":"acme","entity_id":"smoke_entity","query":"green kettle"}')"
printf '%s\n' "$out"
grep -q 'shelf nine' <<<"$out" || { cat "$TMP_DIR/serve.log" >&2; fail "tenant recall did not return the fact"; }
[[ -f "$data/acme.db" ]] || fail "tenant database file was not created"
# Second request against an existing tenant file takes the stat-an-existing-file path.
out="$(post /v1/recall '{"tenant_id":"acme","entity_id":"smoke_entity","query":"green kettle"}')"
grep -q 'shelf nine' <<<"$out" || fail "second tenant recall failed"

echo "PASS: portable smoke test"

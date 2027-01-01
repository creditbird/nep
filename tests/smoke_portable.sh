#!/usr/bin/env bash
# Portable smoke test (Linux, macOS and Windows under Git Bash): the binary loads, a saved memory is recalled,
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
case "$(uname -s)" in
  MINGW* | MSYS*)
    export MSYS=winsymlinks:nativestrict       # real symlinks, not copies
    TMP_DIR="$(cygpath -m "$TMP_DIR")"         # paths a native executable understands
    ;;
esac
export HOME="$TMP_DIR/home"
export USERPROFILE="$HOME"                     # the home directory on Windows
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

rm "$docs/escape.md"
echo "==> sync-canonical rejects a linked directory that leaves the directory"
mkdir -p "$TMP_DIR/outside-dir"
printf '# Outside\n' >"$TMP_DIR/outside-dir/secret.md"
ln -s "$TMP_DIR/outside-dir" "$docs/jump"
if "$NEPD_BIN" sync-canonical --dir "$docs" --db "$DB" >/dev/null 2>&1; then
  fail "directory link escape was accepted"
fi
rm "$docs/jump"

echo "==> serve --data-dir: tenant database write and read"
data="$TMP_DIR/tenants"
# Stay below the ephemeral ports (from 32768 on Linux, 49152 on macOS): a client socket that an
# earlier test left in TIME_WAIT on the same port makes the server's bind fail.
port=$((20000 + RANDOM % 12000))
start_server() {
  "$NEPD_BIN" serve --data-dir "$data" --listen "127.0.0.1:$port" >"$TMP_DIR/serve.log" 2>&1 &
  SERVER_PID=$!
  local up=0 _
  for _ in $(seq 1 50); do
    if curl -fsS "http://127.0.0.1:$port/health" >/dev/null 2>&1; then
      up=1
      break
    fi
    sleep 0.2
  done
  [[ $up == 1 ]] || { cat "$TMP_DIR/serve.log" >&2; fail "server did not become healthy"; }
}
start_server
post() {
  curl -sS -X POST "http://127.0.0.1:$port$1" -H 'Content-Type: application/json' -d "$2"
}
out="$(post /v1/ingest '{"tenant_id":"acme","entity_id":"smoke_entity","facts":[{"op":"ADD","fact_text":"the green kettle is on shelf nine","tier":"core"}]}')"
printf '%s\n' "$out"
out="$(post /v1/recall '{"tenant_id":"acme","entity_id":"smoke_entity","query":"green kettle"}')"
printf '%s\n' "$out"
grep -q 'shelf nine' <<<"$out" || { cat "$TMP_DIR/serve.log" >&2; fail "tenant recall did not return the fact"; }
[[ -f "$data/acme.db" ]] || fail "tenant database file was not created"
# After a restart, opening the tenant stats the existing file and must accept it.
kill "$SERVER_PID"
wait "$SERVER_PID" 2>/dev/null || true
start_server
out="$(post /v1/recall '{"tenant_id":"acme","entity_id":"smoke_entity","query":"green kettle"}')"
grep -q 'shelf nine' <<<"$out" || { cat "$TMP_DIR/serve.log" >&2; fail "existing tenant file was not reopened"; }

echo "==> serve --data-dir rejects a symlinked tenant database"
ln -s "$data/acme.db" "$data/linked.db"
out="$(post /v1/recall '{"tenant_id":"linked","entity_id":"smoke_entity","query":"green kettle"}')"
printf '%s\n' "$out"
if grep -q 'shelf nine' <<<"$out"; then
  fail "symlinked tenant database was opened"
fi

echo "PASS: portable smoke test"

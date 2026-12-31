#!/usr/bin/env bash
# NEP #78 & #79 End-to-End Regression Suite
# - #78: episodic/working created_at decay + 1.15 Hebbian cap, core/preference durability,
#        and CLI `nepd recall` parity with HTTP POST /mcp and stdio `nepd mcp`.
# - #79: --force-entity / NEP_FORCE_ENTITY fail-closed startup validation (exit 2),
#        precedence (--force-entity > NEP_FORCE_ENTITY), entity pinning across HTTP POST /mcp
#        and stdio `nepd mcp` (including overriding "*" and omitted entity_id),
#        and NEP_DEFAULT_ENTITY parity across HTTP POST /mcp and stdio `nepd mcp`.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NEPD="${NEPD:-$ROOT_DIR/build/nepd}"

if [[ ! -x "$NEPD" ]]; then
  echo "error: nepd binary not found or not executable: $NEPD" >&2
  exit 1
fi

TMP_DIR="$(mktemp -d)"
PIDS=()
cleanup() {
  for p in "${PIDS[@]:-}"; do
    if [[ -n "$p" ]] && kill -0 "$p" 2>/dev/null; then
      kill "$p" 2>/dev/null || true
      wait "$p" 2>/dev/null || true
    fi
  done
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

pick_port() {
  python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()'
}

wait_health() {
  local port="$1"
  local i
  for i in $(seq 1 60); do
    if curl -fsS "http://127.0.0.1:${port}/health" >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.05
  done
  echo "error: server on port ${port} did not become healthy" >&2
  return 1
}

echo "=== [1/4] NEP #78: Episodic decay, Hebbian cap, core/preference durability & CLI recall parity ==="
DB78="$TMP_DIR/nep78.db"
PORT78="$(pick_port)"
"$NEPD" init --db "$DB78" >/dev/null

python3 - "$DB78" <<'PY'
import sqlite3, sys, time
db = sys.argv[1]
now = int(time.time())
old45 = now - 45 * 86400
fresh1h = now - 3600
con = sqlite3.connect(db)
rows = [
    # id 1: stale episodic, huge access_count=120, just accessed, weaker lexical match (1 token hit vs 3)
    ("team", "orbitalpha legacy meeting note about staging", "orbitalpha legacy meeting note about staging", "episodic", 120, now, 0.5, old45, "2026-11-15T00:00:00Z"),
    # id 2: fresh episodic, access_count=1, created 1h ago, stronger lexical match
    ("team", "orbitalpha deploy checklist orbitalpha rollout", "orbitalpha deploy checklist orbitalpha rollout", "episodic", 1, fresh1h, 0.5, fresh1h, "2026-12-31T23:00:00Z"),
    # id 3: stale episodic, access_count=500, identical text & age to id 1 (tests 1.15 Hebbian cap)
    ("team", "orbitalpha legacy meeting note about staging", "orbitalpha legacy meeting note about staging", "episodic", 500, now, 0.5, old45, "2026-11-15T00:00:00Z"),
    # id 4: durable core fact, old created_at, high access_count=50 -> stays top-ranked
    ("team", "orbitalpha core production invariant", "orbitalpha core production invariant", "core", 50, now, 0.5, old45, "2026-11-15T00:00:00Z"),
    # id 5: durable preference fact, old created_at, recent last_accessed_at, access_count=50 -> uncapped & durable
    ("team", "orbitalpha preference dark terminal output", "orbitalpha preference dark terminal output", "preference", 50, now, 0.5, old45, "2026-11-15T00:00:00Z"),
    # id 6: old working fact, created 45d ago, recent last_accessed_at=now, access_count=50 -> decays sharply (~0.00117)
    ("team", "orbitalpha working scratchpad deploy checklist", "orbitalpha working scratchpad deploy checklist", "working", 50, now, 0.5, old45, "2026-11-15T00:00:00Z"),
]
con.executemany(
    "INSERT INTO memories(entity_id,fact_text,fact_normalized,tier,access_count,last_accessed_at,feedback_weight,created_at,valid_from) VALUES(?,?,?,?,?,?,?,?,?)",
    rows,
)
con.commit()
con.close()
PY

# Measure CLI `nepd recall --json` BEFORE HTTP recall mutates access_count/last_accessed_at
CLI_OUT="$("$NEPD" recall team "orbitalpha deploy checklist" --limit 10 --json --db "$DB78")"

# Also measure HTTP POST /mcp and stdio `nepd mcp` on pristine copies of DB78
DB78_HTTP="$TMP_DIR/nep78_http.db"
DB78_STDIO="$TMP_DIR/nep78_stdio.db"
cp "$DB78" "$DB78_HTTP"
cp "$DB78" "$DB78_STDIO"

"$NEPD" serve --db "$DB78_HTTP" --listen "127.0.0.1:${PORT78}" >/dev/null 2>"$TMP_DIR/srv78.err" &
PIDS+=($!)
wait_health "$PORT78"

HTTP_OUT="$(curl -fsS -X POST "http://127.0.0.1:${PORT78}/mcp" \
  -H 'Content-Type: application/json' \
  -H 'Accept: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"memory_recall","arguments":{"entity_id":"team","query":"orbitalpha deploy checklist","limit":10}}}')"

STDIO_OUT="$(printf '%s\n' \
  '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"memory_recall","arguments":{"entity_id":"team","query":"orbitalpha deploy checklist","limit":10}}}' \
  | "$NEPD" mcp --db "$DB78_STDIO" 2>"$TMP_DIR/stdio78.err")"

python3 - "$CLI_OUT" "$HTTP_OUT" "$STDIO_OUT" <<'PY'
import json, sys

cli = json.loads(sys.argv[1])
http_rpc = json.loads(sys.argv[2])
stdio_rpc = json.loads(sys.argv[3])

assert not http_rpc["result"]["isError"], http_rpc
assert not stdio_rpc["result"]["isError"], stdio_rpc
http = json.loads(http_rpc["result"]["content"][0]["text"])
stdio = json.loads(stdio_rpc["result"]["content"][0]["text"])

for label, data in [("CLI", cli), ("HTTP /mcp", http), ("stdio mcp", stdio)]:
    hits = {h["id"]: h for h in data["hits"]}
    order = [h["id"] for h in data["hits"]]
    assert set(hits.keys()) == {1, 2, 3, 4, 5, 6}, f"{label}: unexpected hits {order}"
    # Fresh episodic (id=2) MUST beat stale high-access episodic (id=1, id=3)
    assert order.index(2) < order.index(1), f"{label}: fresh episodic (2) did not beat stale episodic (1): {order}"
    assert order.index(2) < order.index(3), f"{label}: fresh episodic (2) did not beat stale episodic (3): {order}"
    # Durable core (4) and preference (5) stay above stale episodic (1, 3) and old working (6)
    assert order.index(4) < order.index(1), f"{label}: core (4) fell below stale episodic (1): {order}"
    assert order.index(5) < order.index(1), f"{label}: preference (5) fell below stale episodic (1): {order}"
    # Old working (6) decays sharply based on created_at -> dead last and score < 0.001
    assert order[-1] == 6, f"{label}: old working (6) not last: {order}"
    assert hits[6]["final_score"] < 0.001, f"{label}: old working score not decayed ({hits[6]['final_score']})"
    # Episodic Hebbian cap (1.15): id=1 (ac=120) and id=3 (ac=500) have equal multiplier final_score*(60+fts_rank)
    m1 = hits[1]["final_score"] * (60 + hits[1]["fts_rank"])
    m3 = hits[3]["final_score"] * (60 + hits[3]["fts_rank"])
    assert abs(m1 - m3) < 1e-4, (
        f"{label}: episodic Hebbian cap mismatch: m1={m1} vs m3={m3}"
    )

# Verify CLI nepd recall matches HTTP /mcp and stdio mcp scores closely (proving CLI no longer uses now_sec=0)
cli_scores = {h["id"]: h["final_score"] for h in cli["hits"]}
http_scores = {h["id"]: h["final_score"] for h in http["hits"]}
stdio_scores = {h["id"]: h["final_score"] for h in stdio["hits"]}
for mid in (1, 2, 3, 4, 5, 6):
    rel_h = abs(cli_scores[mid] - http_scores[mid]) / max(http_scores[mid], 1e-9)
    rel_s = abs(cli_scores[mid] - stdio_scores[mid]) / max(stdio_scores[mid], 1e-9)
    assert rel_h < 0.01, f"CLI vs HTTP score drift on id={mid}: {cli_scores[mid]} vs {http_scores[mid]}"
    assert rel_s < 0.01, f"CLI vs stdio score drift on id={mid}: {cli_scores[mid]} vs {stdio_scores[mid]}"
print("PASS: NEP #78 ranking, Hebbian cap, durability, and CLI/HTTP/stdio parity verified")
PY

echo "=== [2/4] NEP #79: Fail-closed startup validation (exit code 2) ==="
DB79_VAL="$TMP_DIR/nep79_val.db"
expect_exit2() {
  local desc="$1"
  shift
  set +e
  "$@" </dev/null >/dev/null 2>&1
  local rc=$?
  set -e
  if [[ "$rc" -ne 2 ]]; then
    echo "FAIL: ${desc}: expected exit code 2, got ${rc}" >&2
    exit 1
  fi
}

LONG257="$(printf 'a%.0s' {1..257})"
for mode in serve mcp; do
  expect_exit2 "${mode} NEP_FORCE_ENTITY of 257 chars" env NEP_FORCE_ENTITY="$LONG257" "$NEPD" "$mode" --db "$DB79_VAL"
  expect_exit2 "${mode} --force-entity of 257 chars" "$NEPD" "$mode" --db "$DB79_VAL" --force-entity "$LONG257"
  expect_exit2 "${mode} NEP_FORCE_ENTITY=''" env NEP_FORCE_ENTITY="" "$NEPD" "$mode" --db "$DB79_VAL"
  expect_exit2 "${mode} NEP_FORCE_ENTITY='*'" env NEP_FORCE_ENTITY="*" "$NEPD" "$mode" --db "$DB79_VAL"
  expect_exit2 "${mode} NEP_FORCE_ENTITY='..'" env NEP_FORCE_ENTITY=".." "$NEPD" "$mode" --db "$DB79_VAL"
  expect_exit2 "${mode} NEP_FORCE_ENTITY='.'" env NEP_FORCE_ENTITY="." "$NEPD" "$mode" --db "$DB79_VAL"
  expect_exit2 "${mode} NEP_FORCE_ENTITY='../etc'" env NEP_FORCE_ENTITY="../etc" "$NEPD" "$mode" --db "$DB79_VAL"
  expect_exit2 "${mode} NEP_FORCE_ENTITY='a/b'" env NEP_FORCE_ENTITY="a/b" "$NEPD" "$mode" --db "$DB79_VAL"
  expect_exit2 "${mode} NEP_FORCE_ENTITY='bad space'" env NEP_FORCE_ENTITY="bad space" "$NEPD" "$mode" --db "$DB79_VAL"
  expect_exit2 "${mode} --force-entity ''" "$NEPD" "$mode" --db "$DB79_VAL" --force-entity ""
  expect_exit2 "${mode} --force-entity '*'" "$NEPD" "$mode" --db "$DB79_VAL" --force-entity "*"
  expect_exit2 "${mode} --force-entity '..'" "$NEPD" "$mode" --db "$DB79_VAL" --force-entity ".."
  expect_exit2 "${mode} --force-entity 'a..b'" "$NEPD" "$mode" --db "$DB79_VAL" --force-entity "a..b"
  expect_exit2 "${mode} --force-entity 'a/b'" "$NEPD" "$mode" --db "$DB79_VAL" --force-entity "a/b"
  expect_exit2 "${mode} --force-entity missing arg" "$NEPD" "$mode" --db "$DB79_VAL" --force-entity
done
echo "PASS: all 30 invalid --force-entity / NEP_FORCE_ENTITY cases exited with code 2"

echo "=== [3/4] NEP #79: --force-entity / NEP_FORCE_ENTITY pinning on HTTP /mcp and stdio mcp ==="
DB79_HTTP="$TMP_DIR/nep79_http.db"
DB79_STDIO="$TMP_DIR/nep79_stdio.db"
DB79_PREC="$TMP_DIR/nep79_prec.db"
"$NEPD" init --db "$DB79_HTTP" >/dev/null
"$NEPD" save secret_other "zephyrsecret confidential note in another entity" --tier core --db "$DB79_HTTP" >/dev/null
cp "$DB79_HTTP" "$DB79_STDIO"

PORT79="$(pick_port)"
"$NEPD" serve --db "$DB79_HTTP" --listen "127.0.0.1:${PORT79}" --force-entity pinned_team >/dev/null 2>"$TMP_DIR/srv79.err" &
PIDS+=($!)
wait_health "$PORT79"

python3 - "$PORT79" "$DB79_HTTP" "$NEPD" "$DB79_STDIO" "$DB79_PREC" <<'PY'
import json, sqlite3, subprocess, sys, urllib.request

port, db_http, nepd, db_stdio, db_prec = sys.argv[1:6]

def http_mcp(req):
    body = json.dumps(req).encode()
    r = urllib.request.Request(
        f"http://127.0.0.1:{port}/mcp",
        data=body,
        headers={"Content-Type": "application/json", "Accept": "application/json"},
        method="POST",
    )
    with urllib.request.urlopen(r, timeout=10) as resp:
        rpc = json.loads(resp.read().decode())
    assert not rpc["result"]["isError"], f"HTTP MCP error: {rpc}"
    return json.loads(rpc["result"]["content"][0]["text"])

def check_pinned_flow(call_fn, db_path, label):
    # 1. memory_save with omitted entity_id, rogue entity_id, and "*" -> all land in pinned_team
    s1 = call_fn({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"memory_save","arguments":{"content":"zephyrpin saved with omitted entity"}}})
    s2 = call_fn({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"memory_save","arguments":{"entity_id":"rogue_agent","content":"zephyrpin saved with rogue entity"}}})
    s3 = call_fn({"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"memory_save","arguments":{"entity_id":"*","content":"zephyrpin saved with star entity"}}})
    for s in (s1, s2, s3):
        assert s["entity_id"] == "pinned_team", f"{label}: save entity mismatch: {s}"
    mid1 = s1["memory_ids"][0]
    mid2 = s2["memory_ids"][0]

    # Check DB rows directly: rogue_agent and * have 0 rows; pinned_team has 3
    con = sqlite3.connect(db_path)
    ents = dict(con.execute("SELECT entity_id, COUNT(*) FROM memories GROUP BY entity_id").fetchall())
    secret_id = con.execute("SELECT id FROM memories WHERE entity_id='secret_other'").fetchone()[0]
    con.close()
    assert ents.get("pinned_team") == 3, f"{label}: expected 3 pinned_team rows, got {ents}"
    assert "rogue_agent" not in ents and "*" not in ents, f"{label}: leaked entity rows: {ents}"

    # 2. memory_recall with omitted, secret_other, and "*" -> NEVER leaks secret_other
    for q_args in [
        {"query": "zephyrpin"},
        {"entity_id": "secret_other", "query": "zephyrpin"},
        {"entity_id": "*", "query": "zephyrpin"},
        {"entity_id": "secret_other", "query": "zephyrsecret"},
        {"entity_id": "*", "query": "zephyrsecret"},
    ]:
        r = call_fn({"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"memory_recall","arguments":q_args}})
        assert r["entity_id"] == "pinned_team", f"{label}: recall entity mismatch for {q_args}: {r}"
        for h in r["hits"]:
            assert h["entity_id"] == "pinned_team", f"{label}: leaked hit entity: {h}"
            assert "zephyrsecret" not in h["fact_text"], f"{label}: leaked secret_other fact: {h}"
        if q_args["query"] == "zephyrpin":
            assert len(r["hits"]) == 3, f"{label}: expected 3 pinned_team hits, got {len(r['hits'])}"
        else:
            assert len(r["hits"]) == 0, f"{label}: expected 0 secret hits, got {r['hits']}"

    # 3. memory_get_context_bundle with omitted, secret_other, and "*" -> always pinned_team, never secret_other
    for c_args in [{}, {"entity_id": "secret_other"}, {"entity_id": "*"}]:
        c = call_fn({"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"memory_get_context_bundle","arguments":c_args}})
        assert c["entity_id"] == "pinned_team", f"{label}: context entity mismatch for {c_args}: {c}"
        assert "zephyrsecret" not in c["xml_context"], f"{label}: context leaked secret_other: {c}"

    # 4. memory_record_feedback with rogue entity_id updates pinned_team's mid1
    fb = call_fn({"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"memory_record_feedback","arguments":{"entity_id":"rogue_agent","memory_ids":[mid1],"reward":1.0,"explicit":True}}})
    assert fb["entity_id"] == "pinned_team", f"{label}: feedback entity mismatch: {fb}"
    con = sqlite3.connect(db_path)
    fw = con.execute("SELECT feedback_weight FROM memories WHERE id=?", (mid1,)).fetchone()[0]
    con.close()
    assert fw > 0.6, f"{label}: feedback did not update pinned_team row: {fw}"

    # 5. memory_invalidate_fact with rogue entity_id closes pinned_team's mid2, and CANNOT close secret_other's row
    inv = call_fn({"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"memory_invalidate_fact","arguments":{"entity_id":"rogue_agent","memory_id":mid2}}})
    assert inv["entity_id"] == "pinned_team", f"{label}: invalidate entity mismatch: {inv}"
    con = sqlite3.connect(db_path)
    vu2 = con.execute("SELECT valid_until FROM memories WHERE id=?", (mid2,)).fetchone()[0]
    assert vu2 is not None, f"{label}: mid2 was not invalidated"
    con.close()

    # Attempt to invalidate secret_other's fact -> must fail (not found in pinned_team) and leave secret_other open
    inv_secret_req = {"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"memory_invalidate_fact","arguments":{"entity_id":"secret_other","memory_id":secret_id}}}
    try:
        call_fn(inv_secret_req)
        raise AssertionError(f"{label}: expected error invalidating secret_other fact under pinned entity")
    except AssertionError as e:
        if "MCP error" not in str(e):
            raise
    con = sqlite3.connect(db_path)
    vu_sec = con.execute("SELECT valid_until FROM memories WHERE id=?", (secret_id,)).fetchone()[0]
    con.close()
    assert vu_sec is None, f"{label}: secret_other fact was wrongly invalidated!"

    # 6. memory_flush with rogue entity_id and "*" succeeds cleanly under pinned entity
    fl1 = call_fn({"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"memory_flush","arguments":{"entity_id":"rogue_agent"}}})
    fl2 = call_fn({"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"memory_flush","arguments":{"entity_id":"*"}}})
    assert "flushed_sessions" in fl1 and "flushed_sessions" in fl2, f"{label}: flush failed: {fl1} {fl2}"

check_pinned_flow(http_mcp, db_http, "HTTP /mcp --force-entity")

# Run exact same flow over stdio `nepd mcp` using NEP_FORCE_ENTITY=pinned_team
proc = subprocess.Popen(
    [nepd, "mcp", "--db", db_stdio],
    stdin=subprocess.PIPE,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    text=True,
    env={"PATH": "/usr/bin:/bin", "NEP_FORCE_ENTITY": "pinned_team"},
)
try:
    def stdio_mcp(req):
        proc.stdin.write(json.dumps(req) + "\n")
        proc.stdin.flush()
        line = proc.stdout.readline()
        assert line, "stdio MCP EOF"
        rpc = json.loads(line)
        assert not rpc["result"]["isError"], f"stdio MCP error: {rpc}"
        return json.loads(rpc["result"]["content"][0]["text"])
    check_pinned_flow(stdio_mcp, db_stdio, "stdio mcp NEP_FORCE_ENTITY")
finally:
    proc.stdin.close()
    proc.wait(timeout=10)

# Precedence check: --force-entity overrides NEP_FORCE_ENTITY (including invalid/empty env)
for env_val in ("env_loser", ""):
    out = subprocess.check_output(
        [nepd, "mcp", "--db", db_prec, "--force-entity", "cli_winner"],
        input='{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"memory_save","arguments":{"entity_id":"ignored","content":"precedence check"}}}\n',
        text=True,
        stderr=subprocess.PIPE,
        env={"PATH": "/usr/bin:/bin", "NEP_FORCE_ENTITY": env_val},
        timeout=10,
    )
    rpc = json.loads(out.strip())
    assert not rpc["result"]["isError"], rpc
    res = json.loads(rpc["result"]["content"][0]["text"])
    assert res["entity_id"] == "cli_winner", f"precedence failed for env={env_val!r}: {res}"

print("PASS: NEP #79 --force-entity / NEP_FORCE_ENTITY pinning & precedence verified on HTTP /mcp and stdio")
PY

echo "=== [4/4] NEP #79: NEP_DEFAULT_ENTITY parity on HTTP POST /mcp vs stdio nepd mcp ==="
DB79_DEF_HTTP="$TMP_DIR/nep79_def_http.db"
DB79_DEF_STDIO="$TMP_DIR/nep79_def_stdio.db"
PORT79_DEF="$(pick_port)"
NEP_DEFAULT_ENTITY="shared_default" "$NEPD" serve --db "$DB79_DEF_HTTP" --listen "127.0.0.1:${PORT79_DEF}" >/dev/null 2>"$TMP_DIR/srv79_def.err" &
PIDS+=($!)
wait_health "$PORT79_DEF"

python3 - "$PORT79_DEF" "$NEPD" "$DB79_DEF_STDIO" <<'PY'
import json, subprocess, sys, urllib.request

port, nepd, db_stdio = sys.argv[1:4]

def http_mcp(req):
    r = urllib.request.Request(
        f"http://127.0.0.1:{port}/mcp",
        data=json.dumps(req).encode(),
        headers={"Content-Type": "application/json", "Accept": "application/json"},
        method="POST",
    )
    with urllib.request.urlopen(r, timeout=10) as resp:
        rpc = json.loads(resp.read().decode())
    assert not rpc["result"]["isError"], f"HTTP default MCP error: {rpc}"
    return json.loads(rpc["result"]["content"][0]["text"])

def check_default_flow(call_fn, label):
    # Omitted entity_id -> uses NEP_DEFAULT_ENTITY ("shared_default")
    s1 = call_fn({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"memory_save","arguments":{"content":"defparity fact in default bucket"}}})
    assert s1["entity_id"] == "shared_default", f"{label}: omitted save entity={s1}"
    # Explicit entity_id -> honored when force-entity is not set
    s2 = call_fn({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"memory_save","arguments":{"entity_id":"custom_bucket","content":"defparity fact in custom bucket"}}})
    assert s2["entity_id"] == "custom_bucket", f"{label}: explicit save entity={s2}"
    # Omitted recall -> only shared_default
    r_def = call_fn({"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"memory_recall","arguments":{"query":"defparity"}}})
    assert r_def["entity_id"] == "shared_default" and len(r_def["hits"]) == 1, f"{label}: default recall={r_def}"
    # "*" recall -> sees both buckets
    r_star = call_fn({"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"memory_recall","arguments":{"entity_id":"*","query":"defparity"}}})
    ents = sorted(h["entity_id"] for h in r_star["hits"])
    assert ents == ["custom_bucket", "shared_default"], f"{label}: star recall={ents}"
    # Omitted context -> shared_default
    ctx = call_fn({"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"memory_get_context_bundle","arguments":{}}})
    assert ctx["entity_id"] == "shared_default", f"{label}: default context={ctx}"

check_default_flow(http_mcp, "HTTP /mcp NEP_DEFAULT_ENTITY")

proc = subprocess.Popen(
    [nepd, "mcp", "--db", db_stdio],
    stdin=subprocess.PIPE,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    text=True,
    env={"PATH": "/usr/bin:/bin", "NEP_DEFAULT_ENTITY": "shared_default"},
)
try:
    def stdio_mcp(req):
        proc.stdin.write(json.dumps(req) + "\n")
        proc.stdin.flush()
        rpc = json.loads(proc.stdout.readline())
        assert not rpc["result"]["isError"], f"stdio default MCP error: {rpc}"
        return json.loads(rpc["result"]["content"][0]["text"])
    check_default_flow(stdio_mcp, "stdio mcp NEP_DEFAULT_ENTITY")
finally:
    proc.stdin.close()
    proc.wait(timeout=10)

print("PASS: NEP #79 NEP_DEFAULT_ENTITY parity verified across HTTP /mcp and stdio")
PY

echo "=== ALL NEP #78 & #79 E2E TESTS PASSED ==="

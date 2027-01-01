#!/usr/bin/env bash
# NEP #81 End-to-End Regression Suite
# - One-shot CLI commands (`recall`, `save`, `import`, `export`, `status`, `doctor`, `init`,
#   `sync-canonical`) enforce NEP_FORCE_ENTITY and fail closed with exit code 2 on invalid values.
# - `nepd hook` (`session-start`, `pre-invocation`, `pre-compact`, `on-stop` across `agy`,
#   `claude`, `codex`, both `--db`/`--data-dir` and `--server`) enforces NEP_FORCE_ENTITY and
#   degrades safely on invalid values (exit 0, stdout `{}`, stderr warning, no DB/server I/O).
# - `memory_list_entities` on pinned HTTP `POST /mcp` and stdio `nepd mcp` returns only the
#   pinned entity (or an empty list when absent), while unpinned servers still list all entities.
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

LONG257="$(printf 'a%.0s' {1..257})"
INVALID_VALS=("" "*" "." ".." "../x" "a/b" "bad space" "$LONG257")

echo "=== [1/5] NEP #81: One-shot CLI pinning (recall, save, export, status, import) ==="
DB_CLI="$TMP_DIR/cli.db"
"$NEPD" init --db "$DB_CLI" >/dev/null
"$NEPD" save team "quartz81 shared team alpha fact" --tier core --db "$DB_CLI" >/dev/null
"$NEPD" save other "quartz81 private other beta fact" --tier core --db "$DB_CLI" >/dev/null
"$NEPD" save other "quartz81 private other episodic note" --tier episodic --db "$DB_CLI" >/dev/null

python3 - "$DB_CLI" "$NEPD" "$TMP_DIR" <<'PY'
import json, os, sqlite3, subprocess, sys

db, nepd, tmp = sys.argv[1:4]

# Seed summaries and edges for both entities so export/status/import cover all tables
con = sqlite3.connect(db)
t_mid = con.execute("SELECT id FROM memories WHERE entity_id='team' LIMIT 1").fetchone()[0]
o_mid = con.execute("SELECT id FROM memories WHERE entity_id='other' LIMIT 1").fetchone()[0]
con.execute("INSERT INTO entity_summaries(entity_id,entity_type,summary_text,last_summarized_memory_id,updated_at) VALUES('team','customer','team summary alpha',?,1700000100)", (t_mid,))
con.execute("INSERT INTO entity_summaries(entity_id,entity_type,summary_text,last_summarized_memory_id,updated_at) VALUES('other','customer','other summary beta',?,1700000200)", (o_mid,))
con.execute("INSERT INTO memory_edges(entity_id,subject_name,predicate,object_name,memory_id) VALUES('team','alpha','uses','nep',?)", (t_mid,))
con.execute("INSERT INTO memory_edges(entity_id,subject_name,predicate,object_name,memory_id) VALUES('other','beta','holds','secret',?)", (o_mid,))
con.commit()
con.close()

def run_cmd(args, env_extra=None):
    env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": tmp}
    if env_extra:
        env.update(env_extra)
    return subprocess.run([nepd] + args, capture_output=True, text=True, env=env, timeout=15)

# 1. recall with other, "*", --all-entities under NEP_FORCE_ENTITY=team
for recall_args in [
    ["recall", "other", "quartz81", "--json", "--db", db],
    ["recall", "*", "quartz81", "--json", "--db", db],
    ["recall", "--all-entities", "quartz81", "--json", "--db", db],
]:
    r = run_cmd(recall_args, {"NEP_FORCE_ENTITY": "team"})
    assert r.returncode == 0, f"{recall_args}: rc={r.returncode} err={r.stderr}"
    data = json.loads(r.stdout)
    assert data["entity_id"] == "team", f"{recall_args}: entity_id={data}"
    assert len(data["hits"]) == 1, f"{recall_args}: hits={data['hits']}"
    assert data["hits"][0]["entity_id"] == "team", data
    assert "beta" not in r.stdout and "other" not in r.stdout, f"leaked other in {recall_args}: {r.stdout}"

# Human-readable recall also stays pinned
r_hum = run_cmd(["recall", "other", "quartz81", "--db", db], {"NEP_FORCE_ENTITY": "team"})
assert r_hum.returncode == 0 and "alpha" in r_hum.stdout and "beta" not in r_hum.stdout, r_hum.stdout

# Query matching only 'other' returns 0 hits when pinned to 'team'
r_none = run_cmd(["recall", "other", "beta", "--json", "--db", db], {"NEP_FORCE_ENTITY": "team"})
assert r_none.returncode == 0
d_none = json.loads(r_none.stdout)
assert d_none["entity_id"] == "team" and len(d_none["hits"]) == 0, d_none

# 2. save with other and "*" under NEP_FORCE_ENTITY=team -> lands in team only
for target_ent, text in [("other", "quartz81 saved via other arg"), ("*", "quartz81 saved via star arg")]:
    rs = run_cmd(["save", target_ent, text, "--db", db], {"NEP_FORCE_ENTITY": "team"})
    assert rs.returncode == 0, f"save {target_ent}: rc={rs.returncode} err={rs.stderr}"
    js = json.loads(rs.stdout)
    assert js["entity_id"] == "team", f"save {target_ent}: {js}"

con = sqlite3.connect(db)
counts = dict(con.execute("SELECT entity_id, COUNT(*) FROM memories GROUP BY entity_id").fetchall())
con.close()
assert counts == {"team": 3, "other": 2}, f"unexpected memory counts after pinned save: {counts}"

# 3. export under NEP_FORCE_ENTITY=team -> only team rows
rexp = run_cmd(["export", "--db", db], {"NEP_FORCE_ENTITY": "team"})
assert rexp.returncode == 0, rexp.stderr
exp = json.loads(rexp.stdout)
assert {s["entity_id"] for s in exp["summaries"]} == {"team"}, exp["summaries"]
assert {m["entity_id"] for m in exp["memories"]} == {"team"} and len(exp["memories"]) == 3, exp["memories"]
assert {e["entity_id"] for e in exp["edges"]} == {"team"}, exp["edges"]
assert "beta" not in rexp.stdout and "secret" not in rexp.stdout, rexp.stdout

# export --out <file> stays pinned too
out_file = os.path.join(tmp, "pinned_export.json")
rexpf = run_cmd(["export", "--out", out_file, "--db", db], {"NEP_FORCE_ENTITY": "team"})
assert rexpf.returncode == 0, rexpf.stderr
with open(out_file) as f:
    raw_file = f.read()
expf = json.loads(raw_file)
for section in ("summaries", "memories", "edges"):
    assert {row["entity_id"] for row in expf[section]} == {"team"}, (section, expf[section])
assert len(expf["memories"]) == 3, expf["memories"]
assert "beta" not in raw_file and "secret" not in raw_file, raw_file

# 4. status under NEP_FORCE_ENTITY=team -> only team counts
rst = run_cmd(["status", "--db", db], {"NEP_FORCE_ENTITY": "team"})
assert rst.returncode == 0, rst.stderr
st = json.loads(rst.stdout)
assert st["entities"] == 1, st
assert st["memories"]["total"] == 3 and st["memories"]["active"] == 3, st
assert st["memories"]["core"] == 1 and st["memories"]["episodic"] == 2, st

# Unpinned status still sees both entities (5 total memories)
rst_un = run_cmd(["status", "--db", db])
assert rst_un.returncode == 0
st_un = json.loads(rst_un.stdout)
assert st_un["entities"] == 2 and st_un["memories"]["total"] == 5, st_un

# 5. import under NEP_FORCE_ENTITY=team overrides both --entity other and file entity_id="other"
unpinned_exp = run_cmd(["export", "--db", db])
assert unpinned_exp.returncode == 0
exp_file = os.path.join(tmp, "full_export.json")
with open(exp_file, "w") as f:
    f.write(unpinned_exp.stdout)

db_imp = os.path.join(tmp, "imported.db")
rimp = run_cmd(["import", exp_file, "--entity", "other", "--db", db_imp], {"NEP_FORCE_ENTITY": "team"})
assert rimp.returncode == 0, f"import failed: {rimp.stdout} {rimp.stderr}"
con = sqlite3.connect(db_imp)
imp_ents_m = [r[0] for r in con.execute("SELECT DISTINCT entity_id FROM memories").fetchall()]
imp_ents_s = [r[0] for r in con.execute("SELECT DISTINCT entity_id FROM entity_summaries").fetchall()]
imp_ents_e = [r[0] for r in con.execute("SELECT DISTINCT entity_id FROM memory_edges").fetchall()]
con.close()
assert imp_ents_m == ["team"], f"import leaked memory entities: {imp_ents_m}"
assert imp_ents_s == ["team"], f"import leaked summary entities: {imp_ents_s}"
assert imp_ents_e == ["team"], f"import leaked edge entities: {imp_ents_e}"

print("PASS: CLI one-shot NEP_FORCE_ENTITY pinning verified across recall, save, export, status, import")
PY

echo "=== [2/5] NEP #81: One-shot CLI fail-closed validation (exit code 2, DB untouched) ==="
DB_UNTOUCHED="$TMP_DIR/never_created.db"
CANON_DIR="$TMP_DIR/canon_dir"
mkdir -p "$CANON_DIR"
IMP_DUMMY="$TMP_DIR/imp_dummy.json"
printf '{"format":"nep","version":1,"memories":[{"entity_id":"other","fact_text":"should not import"}]}\n' > "$IMP_DUMMY"

expect_cli_exit2() {
  local desc="$1"
  local val="$2"
  shift 2
  local err_file="$TMP_DIR/cli_val.err"
  set +e
  NEP_FORCE_ENTITY="$val" "$NEPD" "$@" </dev/null >/dev/null 2>"$err_file"
  local rc=$?
  set -e
  if [[ "$rc" -ne 2 ]]; then
    echo "FAIL: ${desc} (val='${val:0:20}'): expected exit 2, got ${rc}" >&2
    cat "$err_file" >&2
    exit 1
  fi
  if ! grep -q "NEP_FORCE_ENTITY" "$err_file"; then
    echo "FAIL: ${desc}: stderr did not mention NEP_FORCE_ENTITY: $(cat "$err_file")" >&2
    exit 1
  fi
}

BEFORE_CNT="$(sqlite3 "$DB_CLI" 'SELECT COUNT(*) FROM memories')"
for val in "${INVALID_VALS[@]}"; do
  expect_cli_exit2 "recall" "$val" recall other "quartz81" --db "$DB_CLI"
  expect_cli_exit2 "save" "$val" save other "must not write" --db "$DB_CLI"
  expect_cli_exit2 "status" "$val" status --db "$DB_CLI"
  expect_cli_exit2 "export" "$val" export --db "$DB_CLI"
  expect_cli_exit2 "import" "$val" import "$IMP_DUMMY" --db "$DB_UNTOUCHED"
  expect_cli_exit2 "init" "$val" init --db "$DB_UNTOUCHED"
  expect_cli_exit2 "doctor" "$val" doctor --db "$DB_CLI"
  expect_cli_exit2 "sync-canonical" "$val" sync-canonical --dir "$CANON_DIR" --db "$DB_UNTOUCHED"
done
AFTER_CNT="$(sqlite3 "$DB_CLI" 'SELECT COUNT(*) FROM memories')"
if [[ "$BEFORE_CNT" != "$AFTER_CNT" ]]; then
  echo "FAIL: DB row count mutated on invalid NEP_FORCE_ENTITY (${BEFORE_CNT} -> ${AFTER_CNT})" >&2
  exit 1
fi
if [[ -e "$DB_UNTOUCHED" ]]; then
  echo "FAIL: nonexistent DB was created on invalid NEP_FORCE_ENTITY" >&2
  exit 1
fi
echo "PASS: all 64 invalid NEP_FORCE_ENTITY CLI cases exited 2 with stderr error and 0 DB writes"

echo "=== [3/5] NEP #81: nepd hook pinning (all 4 modes, 3 formats, --db, --data-dir, --server) ==="
DB_HOOK="$TMP_DIR/hook.db"
DD_HOOK="$TMP_DIR/hook_datadir"
mkdir -p "$DD_HOOK"
"$NEPD" init --db "$DB_HOOK" >/dev/null
"$NEPD" save team "hook81_team_core_marker pinned team rule" --tier core --db "$DB_HOOK" >/dev/null
"$NEPD" save team "hook81_shared_topic team discussion note" --tier episodic --db "$DB_HOOK" >/dev/null
"$NEPD" save other "hook81_other_secret_marker confidential other rule" --tier core --db "$DB_HOOK" >/dev/null
"$NEPD" save other "hook81_shared_topic other confidential note" --tier episodic --db "$DB_HOOK" >/dev/null
cp "$DB_HOOK" "$DD_HOOK/memory.db"

# Start an UNPINNED server to verify `nepd hook --server` rewrites entity_id to NEP_FORCE_ENTITY before POST /v1/ingest
DB_HOOK_SRV="$TMP_DIR/hook_srv.db"
"$NEPD" init --db "$DB_HOOK_SRV" >/dev/null
PORT_HOOK="$(pick_port)"
"$NEPD" serve --db "$DB_HOOK_SRV" --listen "127.0.0.1:${PORT_HOOK}" --debounce-ms 50 >/dev/null 2>"$TMP_DIR/hook_srv.err" &
PIDS+=($!)
wait_health "$PORT_HOOK"

python3 - "$NEPD" "$DB_HOOK" "$DD_HOOK" "$DB_HOOK_SRV" "$PORT_HOOK" "$TMP_DIR" <<'PY'
import json, os, sqlite3, subprocess, sys, time, urllib.request

nepd, db_hook, dd_hook, db_srv, port_srv, tmp = sys.argv[1:7]

def run_hook(args, payload, env_extra=None):
    env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": tmp}
    if env_extra:
        env.update(env_extra)
    return subprocess.run(
        [nepd, "hook"] + args,
        input=json.dumps(payload),
        capture_output=True,
        text=True,
        env=env,
        timeout=15,
    )

# The `nepd save` calls above already stored episodes (two of them for 'other'): count only rows added after them.
con = sqlite3.connect(db_hook)
base_id = con.execute("SELECT MAX(id) FROM episodes").fetchone()[0]
con.close()

def new_episodes():
    con = sqlite3.connect(db_hook)
    rows = con.execute(
        "SELECT entity_id, COUNT(*) FROM episodes WHERE id > ? GROUP BY entity_id", (base_id,)
    ).fetchall()
    con.close()
    return dict(rows)

# 1. session-start across claude, agy, codex with --db and --data-dir, overriding --entity other / "*" / workspacePaths
for fmt in ("claude", "agy", "codex"):
    for db_flags in (["--db", db_hook], ["--data-dir", dd_hook]):
        for ent_flags in (["--entity", "other"], ["--entity", "*"], []):
            r = run_hook(
                ["session-start", "--format", fmt] + db_flags + ent_flags,
                {"workspacePaths": ["/tmp/other"], "cwd": "/tmp/other"},
                {"NEP_FORCE_ENTITY": "team"},
            )
            assert r.returncode == 0, f"session-start {fmt} {db_flags} {ent_flags}: rc={r.returncode} err={r.stderr}"
            assert "hook81_team_core_marker" in r.stdout, f"missing team core in {fmt} {db_flags} {ent_flags}: {r.stdout}"
            assert "hook81_other_secret_marker" not in r.stdout, f"leaked other core in {fmt}: {r.stdout}"

# 2. pre-invocation across claude, agy, codex with --db and --data-dir
for fmt in ("claude", "agy", "codex"):
    for db_flags in (["--db", db_hook], ["--data-dir", dd_hook]):
        for ent_flags in (["--entity", "other"], ["--entity", "*"], []):
            r = run_hook(
                ["pre-invocation", "--format", fmt] + db_flags + ent_flags,
                {"prompt": "hook81_shared_topic", "workspacePaths": ["/tmp/other"]},
                {"NEP_FORCE_ENTITY": "team"},
            )
            assert r.returncode == 0, f"pre-invocation {fmt}: {r.stderr}"
            assert "team discussion note" in r.stdout, f"missing team recall in {fmt}: {r.stdout}"
            assert "other confidential note" not in r.stdout, f"leaked other recall in {fmt}: {r.stdout}"

# 3. on-stop local DB (transcript JSONL) across claude, agy, codex -> writes ONLY to team
tr_path = os.path.join(tmp, "transcript_local.jsonl")
with open(tr_path, "w") as f:
    f.write(json.dumps({"role": "user", "text": "hook81_stop_local user question"}) + "\n")
    f.write(json.dumps({"role": "assistant", "text": "hook81_stop_local assistant reply"}) + "\n")

for fmt in ("claude", "agy", "codex"):
    r = run_hook(
        ["on-stop", "--entity", "other", "--db", db_hook, "--format", fmt],
        {"terminationReason": "NO_TOOL_CALL", "transcriptPath": tr_path, "conversationId": f"sess-{fmt}", "workspacePaths": ["/tmp/other"]},
        {"NEP_FORCE_ENTITY": "team"},
    )
    assert r.returncode == 0, f"on-stop local {fmt}: {r.stderr}"

# on-stop inline last_assistant_message (claude & codex) with --entity "*" -> writes ONLY to team
for fmt in ("claude", "codex"):
    r = run_hook(
        ["on-stop", "--entity", "*", "--db", db_hook, "--format", fmt],
        {"last_assistant_message": f"hook81_stop_inline_{fmt} summary note", "session_id": f"inl-{fmt}"},
        {"NEP_FORCE_ENTITY": "team"},
    )
    assert r.returncode == 0, f"on-stop inline {fmt}: {r.stderr}"

# 3 formats x 2 transcript turns + 2 inline messages
stop_ep = new_episodes()
assert stop_ep == {"team": 8}, f"on-stop: expected 8 new episodes, all for 'team', got {stop_ep}"

# 4. on-stop via --server (unpinned server!) with --entity other -> forwarded as entity_id="team"
tr_srv = os.path.join(tmp, "transcript_srv.jsonl")
with open(tr_srv, "w") as f:
    f.write(json.dumps({"role": "user", "text": "hook81_stop_server_user"}) + "\n")
    f.write(json.dumps({"role": "assistant", "text": "hook81_stop_server_reply"}) + "\n")

for fmt in ("claude", "agy", "codex"):
    r = run_hook(
        ["on-stop", "--entity", "other", "--server", f"http://127.0.0.1:{port_srv}", "--db", db_hook, "--format", fmt],
        {"terminationReason": "NO_TOOL_CALL", "transcriptPath": tr_srv, "conversationId": f"srv-{fmt}", "workspacePaths": ["/tmp/other"]},
        {"NEP_FORCE_ENTITY": "team"},
    )
    assert r.returncode == 0, f"on-stop server {fmt}: {r.stderr}"

# Flush server debounce queue so episodes are committed to db_srv
req = urllib.request.Request(
    f"http://127.0.0.1:{port_srv}/v1/flush",
    data=b"{}",
    headers={"Content-Type": "application/json"},
    method="POST",
)
with urllib.request.urlopen(req, timeout=10) as resp:
    assert resp.status == 200
time.sleep(0.1)

con = sqlite3.connect(db_srv)
srv_ents = dict(con.execute("SELECT entity_id, COUNT(*) FROM episodes GROUP BY entity_id").fetchall())
con.close()
assert "other" not in srv_ents and "*" not in srv_ents, f"hook --server leaked entity: {srv_ents}"
assert srv_ents.get("team", 0) >= 3, f"expected >= 3 team episodes via --server, got {srv_ents}"

# 5. pre-compact across claude, agy, codex (local --db and --server) -> flushes into team & injects only team
tr_pc = os.path.join(tmp, "transcript_pc.jsonl")
with open(tr_pc, "w") as f:
    f.write(json.dumps({"role": "user", "text": "hook81_precompact_turn"}) + "\n")
    f.write(json.dumps({"role": "assistant", "text": "hook81_precompact_reply"}) + "\n")

for fmt in ("claude", "agy", "codex"):
    r = run_hook(
        ["pre-compact", "--entity", "other", "--db", db_hook, "--format", fmt],
        {"transcriptPath": tr_pc, "conversationId": f"pc-{fmt}", "workspacePaths": ["/tmp/other"]},
        {"NEP_FORCE_ENTITY": "team"},
    )
    assert r.returncode == 0, f"pre-compact {fmt}: {r.stderr}"
    assert "hook81_team_core_marker" in r.stdout, f"pre-compact missing team context ({fmt}): {r.stdout}"
    assert "hook81_other_secret_marker" not in r.stdout, f"pre-compact leaked other ({fmt}): {r.stdout}"

# 3 formats x 2 transcript turns on top of the on-stop rows
pc_ep = new_episodes()
assert pc_ep == {"team": 14}, f"pre-compact: expected 14 new episodes, all for 'team', got {pc_ep}"

print("PASS: nepd hook NEP_FORCE_ENTITY pinning verified across all 4 modes, 3 formats, --db, --data-dir, and --server")
PY

echo "=== [4/5] NEP #81: nepd hook safe degradation on invalid NEP_FORCE_ENTITY (exit 0, stdout {}, stderr warning) ==="
python3 - "$NEPD" "$DB_HOOK" "$DB_HOOK_SRV" "$PORT_HOOK" "$TMP_DIR" <<'PY'
import json, os, sqlite3, subprocess, sys

nepd, db_hook, db_srv, port_srv, tmp = sys.argv[1:6]
invalid_vals = ["", "*", ".", "..", "../x", "a/b", "bad space", "a" * 257]

tr_bad = os.path.join(tmp, "transcript_bad.jsonl")
with open(tr_bad, "w") as f:
    f.write(json.dumps({"role": "user", "text": "must_never_be_ingested"}) + "\n")
    f.write(json.dumps({"role": "assistant", "text": "must_never_be_ingested_reply"}) + "\n")

con = sqlite3.connect(db_hook)
ep_before_hook = con.execute("SELECT COUNT(*) FROM episodes").fetchone()[0]
con.close()
con = sqlite3.connect(db_srv)
ep_before_srv = con.execute("SELECT COUNT(*) FROM episodes").fetchone()[0]
con.close()
no_db = os.path.join(tmp, "hook_invalid_never_created.db")

cases_checked = 0
for val in invalid_vals:
    env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": tmp, "NEP_FORCE_ENTITY": val}
    for mode, payload, extra in [
        ("session-start", {"workspacePaths": ["/tmp/other"]}, ["--entity", "other", "--db", db_hook, "--format", "claude"]),
        ("session-start", {"workspacePaths": ["/tmp/other"]}, ["--entity", "other", "--db", db_hook, "--format", "agy"]),
        ("session-start", {"workspacePaths": ["/tmp/other"]}, ["--entity", "other", "--db", db_hook, "--format", "codex"]),
        ("pre-invocation", {"prompt": "hook81_shared_topic"}, ["--entity", "other", "--db", db_hook, "--format", "claude"]),
        ("pre-compact", {"transcriptPath": tr_bad, "conversationId": "bad-pc"}, ["--entity", "other", "--db", db_hook, "--format", "claude"]),
        ("on-stop", {"terminationReason": "NO_TOOL_CALL", "transcriptPath": tr_bad, "conversationId": "bad-stop"}, ["--entity", "other", "--db", no_db, "--server", f"http://127.0.0.1:{port_srv}", "--format", "agy"]),
    ]:
        r = subprocess.run(
            [nepd, "hook", mode] + extra,
            input=json.dumps(payload),
            capture_output=True,
            text=True,
            env=env,
            timeout=15,
        )
        assert r.returncode == 0, f"hook {mode} val={val!r}: expected exit 0, got {r.returncode} err={r.stderr}"
        assert r.stdout.strip() == "{}", f"hook {mode} val={val!r}: expected stdout '{{}}', got {r.stdout!r}"
        assert "NEP_FORCE_ENTITY" in r.stderr, f"hook {mode} val={val!r}: expected warning on stderr, got {r.stderr!r}"
        assert "hook81_other_secret_marker" not in r.stdout and "hook81_team_core_marker" not in r.stdout
        cases_checked += 1

con = sqlite3.connect(db_hook)
ep_after_hook = con.execute("SELECT COUNT(*) FROM episodes").fetchone()[0]
con.close()
con = sqlite3.connect(db_srv)
ep_after_srv = con.execute("SELECT COUNT(*) FROM episodes").fetchone()[0]
con.close()
assert ep_before_hook == ep_after_hook, f"hook DB mutated on invalid NEP_FORCE_ENTITY: {ep_before_hook} -> {ep_after_hook}"
assert ep_before_srv == ep_after_srv, f"server DB mutated on invalid NEP_FORCE_ENTITY: {ep_before_srv} -> {ep_after_srv}"
assert not os.path.exists(no_db), "hook created DB on invalid NEP_FORCE_ENTITY"

# A large payload must be drained before the hook exits, or the writer gets a broken pipe.
# Popen with a manual write: run(input=...) and communicate() swallow BrokenPipeError.
big = json.dumps({"prompt": "x" * (256 * 1024)}).encode()
assert 200 * 1024 < len(big) < 300 * 1024
env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": tmp, "NEP_FORCE_ENTITY": "*"}
for mode in ("session-start", "pre-invocation", "pre-compact", "on-stop"):
    for attempt in range(3):
        proc = subprocess.Popen(
            [nepd, "hook", mode, "--db", db_hook, "--format", "claude"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            bufsize=0,
            env=env,
        )
        view = memoryview(big)
        try:
            while view:
                view = view[proc.stdin.write(view):]
            proc.stdin.close()
        except BrokenPipeError:
            proc.kill()
            raise AssertionError(f"hook {mode}: broken pipe while writing a {len(big)}-byte payload")
        rc = proc.wait(timeout=15)
        out, err = proc.stdout.read(), proc.stderr.read()
        proc.stdout.close()
        proc.stderr.close()
        assert rc == 0, f"hook {mode} large payload: rc={rc} err={err!r}"
        assert out.strip() == b"{}", f"hook {mode} large payload: stdout={out!r}"
        assert b"NEP_FORCE_ENTITY" in err, f"hook {mode} large payload: stderr={err!r}"

print(f"PASS: all {cases_checked} invalid NEP_FORCE_ENTITY hook cases exited 0 with '{{}}', stderr warning, and 0 DB/server I/O")
PY

echo "=== [5/5] NEP #81: memory_list_entities scoping on HTTP POST /mcp and stdio nepd mcp ==="
DB_LE="$TMP_DIR/list_entities.db"
"$NEPD" init --db "$DB_LE" >/dev/null
"$NEPD" save team "le81 team core fact" --tier core --db "$DB_LE" >/dev/null
"$NEPD" save team "le81 team pref fact" --tier preference --db "$DB_LE" >/dev/null
"$NEPD" save other "le81 other secret fact" --tier core --db "$DB_LE" >/dev/null

PORT_PIN="$(pick_port)"
PORT_GHOST="$(pick_port)"
PORT_UNPIN="$(pick_port)"

"$NEPD" serve --db "$DB_LE" --listen "127.0.0.1:${PORT_PIN}" --force-entity team >/dev/null 2>"$TMP_DIR/srv_pin.err" &
PIDS+=($!)
NEP_FORCE_ENTITY="ghost_team" "$NEPD" serve --db "$DB_LE" --listen "127.0.0.1:${PORT_GHOST}" >/dev/null 2>"$TMP_DIR/srv_ghost.err" &
PIDS+=($!)
"$NEPD" serve --db "$DB_LE" --listen "127.0.0.1:${PORT_UNPIN}" >/dev/null 2>"$TMP_DIR/srv_unpin.err" &
PIDS+=($!)

wait_health "$PORT_PIN"
wait_health "$PORT_GHOST"
wait_health "$PORT_UNPIN"

python3 - "$NEPD" "$DB_LE" "$PORT_PIN" "$PORT_GHOST" "$PORT_UNPIN" <<'PY'
import json, subprocess, sys, urllib.request

nepd, db_le, port_pin, port_ghost, port_unpin = sys.argv[1:6]
LIST_REQ = {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "memory_list_entities", "arguments": {}}}

def call_http(port):
    r = urllib.request.Request(
        f"http://127.0.0.1:{port}/mcp",
        data=json.dumps(LIST_REQ).encode(),
        headers={"Content-Type": "application/json", "Accept": "application/json"},
        method="POST",
    )
    with urllib.request.urlopen(r, timeout=10) as resp:
        raw = resp.read().decode()
    rpc = json.loads(raw)
    assert not rpc["result"]["isError"], rpc
    return raw, json.loads(rpc["result"]["content"][0]["text"])

def call_stdio(extra_args, env_extra=None):
    env = {"PATH": "/usr/bin:/bin"}
    if env_extra:
        env.update(env_extra)
    out = subprocess.check_output(
        [nepd, "mcp", "--db", db_le] + extra_args,
        input=json.dumps(LIST_REQ) + "\n",
        text=True,
        stderr=subprocess.PIPE,
        env=env,
        timeout=10,
    )
    rpc = json.loads(out.strip())
    assert not rpc["result"]["isError"], rpc
    return out, json.loads(rpc["result"]["content"][0]["text"])

# 1. Pinned to 'team' (exists in DB): only 'team' returned, 0 mention of 'other'
for label, (raw, data) in [
    ("HTTP --force-entity team", call_http(port_pin)),
    ("stdio --force-entity team", call_stdio(["--force-entity", "team"])),
    ("stdio NEP_FORCE_ENTITY=team", call_stdio([], {"NEP_FORCE_ENTITY": "team"})),
]:
    assert "other" not in raw, f"{label}: leaked 'other' in raw output: {raw}"
    assert data["count"] == 1, f"{label}: expected count=1, got {data}"
    assert len(data["entities"]) == 1, f"{label}: {data}"
    ent = data["entities"][0]
    assert ent["entity_id"] == "team", f"{label}: {ent}"
    assert ent["active_count"] == 2 and ent["tiers"]["core"] == 1 and ent["tiers"]["preference"] == 1, f"{label}: {ent}"

# 2. Pinned to 'ghost_team' (absent from DB): empty list [], count 0, 0 mention of 'team' or 'other'
for label, (raw, data) in [
    ("HTTP NEP_FORCE_ENTITY=ghost_team", call_http(port_ghost)),
    ("stdio --force-entity ghost_team", call_stdio(["--force-entity", "ghost_team"])),
    ("stdio NEP_FORCE_ENTITY=ghost_team", call_stdio([], {"NEP_FORCE_ENTITY": "ghost_team"})),
]:
    assert "other" not in raw and '"team"' not in raw, f"{label}: leaked entities in raw output: {raw}"
    assert data == {"entities": [], "count": 0}, f"{label}: expected empty list, got {data}"

# 3. Unpinned server: lists both 'team' and 'other' unchanged
for label, (raw, data) in [
    ("HTTP unpinned", call_http(port_unpin)),
    ("stdio unpinned", call_stdio([])),
]:
    assert data["count"] == 2, f"{label}: expected count=2, got {data}"
    names = {e["entity_id"] for e in data["entities"]}
    assert names == {"team", "other"}, f"{label}: expected {{'team','other'}}, got {names}"

print("PASS: memory_list_entities pinned/absent/unpinned behavior verified on HTTP POST /mcp and stdio")
PY

echo "=== ALL NEP #81 E2E TESTS PASSED ==="

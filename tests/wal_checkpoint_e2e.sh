#!/usr/bin/env bash
# Background WAL checkpoints (#51): run without a large WAL, follow tenant eviction, stop cleanly.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export NEPD_BIN="${NEPD_BIN:-${SCRIPT_DIR}/../build/nepd}"
[[ -x "${NEPD_BIN}" ]] || { echo "ERROR: nepd binary not found: ${NEPD_BIN}" >&2; exit 1; }

python3 -I - <<'PY'
import glob, http.client, json, os, shutil, socket, sqlite3, subprocess, tempfile, time

BIN = os.environ["NEPD_BIN"]
root = os.path.realpath(tempfile.mkdtemp(prefix="nep-ckpt."))
env = {k: v for k, v in os.environ.items() if not k.startswith("NEP_")}
env["HOME"] = root

def req(port, method, path, body=None):
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=60)
    c.request(method, path, body and json.dumps(body), {"Content-Type": "application/json"})
    r = c.getresponse(); data = r.read(); c.close()
    return r.status, data

def in_db_file(db, text):
    """True once the text has been checkpointed: look at a copy of the database without its WAL."""
    d = tempfile.mkdtemp(dir=root)
    shutil.copyfile(db, d + "/x.db")
    con = sqlite3.connect(d + "/x.db")
    try:
        return con.execute("SELECT count(*) FROM memories WHERE fact_text=?", (text,)).fetchone()[0] == 1
    except sqlite3.DatabaseError:
        return False
    finally:
        con.close(); shutil.rmtree(d)

srv = None
try:
    s = socket.socket(); s.bind(("127.0.0.1", 0)); port = s.getsockname()[1]; s.close()
    data = root + "/data"; os.mkdir(data)
    srv = subprocess.Popen([BIN, "serve", "--data-dir", data, "--tenant-pool-size", "2",
                            "--listen", f"127.0.0.1:{port}"],
                           stdout=subprocess.DEVNULL, stderr=subprocess.STDOUT, env=env)
    for _ in range(100):
        try:
            if req(port, "GET", "/health")[0] == 200: break
        except OSError:
            time.sleep(0.05)
    def save(tenant, text):
        st, body = req(port, "POST", "/v1/ingest", {"tenant_id": tenant, "entity_id": "e",
                                                    "facts": [{"action": "ADD", "fact_text": text}]})
        assert st == 202, (st, body[:300])
    def dbs(tenant):
        found = glob.glob(f"{data}/**/{tenant}.db", recursive=True)
        assert len(found) == 1, found
        return found[0]
    tenants = [f"t{i}" for i in range(6)]
    # More tenants than pool slots, so connections are evicted and handed over again
    for n in range(10):
        for t in tenants:
            save(t, f"{t} note {n}")
        for t in tenants[-2:]:
            save(t, f"{t} extra {n}")
    # Far below the 1000 pages of SQLite's auto-checkpoint
    for t in tenants[-2:]:
        for _ in range(50):
            if in_db_file(dbs(t), f"{t} extra 9"): break
            time.sleep(0.05)
        else:
            raise AssertionError(f"{t}: not checkpointed in the background")
    fds = f"/proc/{srv.pid}/fd"
    if os.path.isdir(fds):
        opened = []
        for f in os.listdir(fds):
            try: opened.append(os.readlink(f"{fds}/{f}"))
            except OSError: pass
        mains = [p for p in opened if p.endswith(".db")]
        # Replaced connections are closed late while the thread is inside a slow sync, and SQLite keeps
        # their descriptors for reuse, so the count is not exact. Never closing them would leave one
        # per eviction, about 60 here.
        assert len(mains) <= 40, mains
    for t in tenants:
        con = sqlite3.connect(dbs(t))
        want = 20 if t in tenants[-2:] else 10
        assert con.execute("SELECT count(*) FROM memories").fetchone()[0] == want, t
        assert con.execute("PRAGMA integrity_check").fetchone()[0] == "ok"
        con.close()
    srv.kill(); srv.wait(); srv = None
    print("    PASS: background checkpoints follow tenant eviction")

    # stdio MCP returns on EOF: the process waits for the writer, and the last close removes the WAL
    db = root + "/one.db"
    lines = [{"jsonrpc": "2.0", "id": 1, "method": "initialize",
              "params": {"protocolVersion": "2025-06-18", "capabilities": {},
                         "clientInfo": {"name": "t", "version": "1"}}}]
    lines += [{"jsonrpc": "2.0", "id": i + 2, "method": "tools/call",
               "params": {"name": "memory_save", "arguments": {"entity_id": "e", "content": f"stdio note {i}"}}}
              for i in range(20)]
    for attempt in range(10):
        out = subprocess.run([BIN, "mcp", "--db", db], input="".join(json.dumps(x) + "\n" for x in lines),
                             capture_output=True, text=True, env=env, timeout=60)
        assert out.returncode == 0, (out.returncode, out.stderr[-500:])
        assert not os.path.exists(db + "-wal"), "WAL left behind after a clean exit"
    con = sqlite3.connect(db)
    assert con.execute("SELECT count(*) FROM memories").fetchone()[0] == 20
    con.close()
    print("    PASS: clean exit closes the checkpoint connections")
finally:
    if srv:
        srv.kill(); srv.wait()
    shutil.rmtree(root)
PY

#!/usr/bin/env bash
# Server WAL limit (#51): bounded under a long reader, other tenants unaffected, shrinks afterwards,
# and no leftover of the old WAL can roll the database back.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export NEPD_BIN="${NEPD_BIN:-${SCRIPT_DIR}/../build/nepd}"
[[ -x "${NEPD_BIN}" ]] || { echo "ERROR: nepd binary not found: ${NEPD_BIN}" >&2; exit 1; }

python3 -I - <<'PY'
import http.client, json, os, shutil, socket, sqlite3, subprocess, tempfile, threading, time

MB = 1 << 20
BIN = os.environ["NEPD_BIN"]
root = tempfile.mkdtemp(prefix="nep-wal.")
s = socket.socket(); s.bind(("127.0.0.1", 0)); port = s.getsockname()[1]; s.close()
env = {k: v for k, v in os.environ.items() if not k.startswith("NEP_")}
env["HOME"] = root
log = open(os.path.join(root, "log"), "w+")
srv = subprocess.Popen([BIN, "serve", "--data-dir", root, "--listen", f"127.0.0.1:{port}"],
                       stdout=log, stderr=subprocess.STDOUT, env=env)

def req(method, path, body=None):
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=60)
    c.request(method, path, body and json.dumps(body), {"Content-Type": "application/json"})
    r = c.getresponse(); data = r.read(); c.close()
    return r.status, data

serial = 0
def save(tenant, facts=40, size=7800):
    """One write of `facts` distinct facts; returns (status, ids)."""
    global serial
    items = []
    for _ in range(facts):
        serial += 1
        text = f"note {serial} " + "lorem ipsum dolor sit amet " * (size // 27)
        items.append({"action": "ADD", "fact_text": text})
    st, data = req("POST", "/v1/ingest", {"tenant_id": tenant, "entity_id": "e", "facts": items})
    assert st in (202, 503), (st, data[:300])
    return st, set(json.loads(data)["memory_ids"]) if st == 202 else set()

def db_of(tenant):
    for base, _, files in os.walk(root):
        if f"{tenant}.db" in files:
            return os.path.join(base, f"{tenant}.db")
    raise AssertionError(f"no database for {tenant}")

def size(path):
    return os.path.getsize(path) if os.path.exists(path) else 0

def check_copy(db, wal_bytes, expected):
    """Open a copy of db with the given WAL content; every expected id must be there."""
    d = tempfile.mkdtemp(dir=root)
    shutil.copyfile(db, d + "/x.db")
    with open(d + "/x.db-wal", "wb") as f:
        f.write(wal_bytes)
    con = sqlite3.connect(d + "/x.db")
    ids = {r[0] for r in con.execute("SELECT id FROM memories")}
    assert con.execute("PRAGMA integrity_check").fetchone()[0] == "ok"
    con.close(); shutil.rmtree(d)
    assert expected <= ids, f"{len(expected - ids)} acknowledged saves missing"

try:
    for _ in range(100):
        try:
            if req("GET", "/health")[0] == 200: break
        except OSError:
            time.sleep(0.05)
    acked = set()
    for t in ("blocked", "other"):
        st, _ = save(t, 1, 100); assert st == 202, st
    db = db_of("blocked"); wal = db + "-wal"
    reader = sqlite3.connect(db, isolation_level=None)
    reader.execute("BEGIN"); reader.execute("SELECT count(*) FROM memories").fetchone()

    peak, st = 0, 202
    while st == 202 and serial < 20000:
        st, ids = save("blocked")
        acked |= ids
        peak = max(peak, size(wal))
    assert st == 503, f"writes not refused: status {st}, WAL {size(wal)}"
    assert 512 * MB <= peak < 516 * MB, f"WAL peak {peak}"
    assert req("GET", "/health")[0] == 200

    # One writer thread serves every tenant: refused writes must not hold it
    stop, refused = threading.Event(), []
    body = {"tenant_id": "blocked", "entity_id": "e", "facts": [{"action": "ADD", "fact_text": "retry"}]}
    def retry():
        while not stop.is_set():
            refused.append(req("POST", "/v1/ingest", body)[0])
    threads = [threading.Thread(target=retry) for _ in range(4)]
    for th in threads: th.start()
    times = []
    for n in range(60):
        t0 = time.monotonic(); st = save("other", 1, 100)[0]; times.append(time.monotonic() - t0)
        assert st == 202, st
        time.sleep(0.01)
    stop.set()
    for th in threads: th.join()
    assert set(refused) == {503}, set(refused)
    times.sort()
    p50 = times[len(times) // 2] * 1000
    assert p50 < 50, f"other tenant p50 {p50:.1f} ms"

    with open(wal, "rb") as f:
        old_wal = f.read()
    reader.execute("COMMIT"); reader.close()
    # 503 lasts until the pending checkpoint is through
    deadline = time.monotonic() + 30
    st, ids = save("blocked", 1, 100)
    while st == 503 and time.monotonic() < deadline:
        time.sleep(0.1)
        st, ids = save("blocked", 1, 100)
    assert st == 202, st
    acked |= ids
    assert size(wal) <= 64 * MB, f"WAL not shrunk: {size(wal)}"

    # A kill during the shrink can leave any part of the old WAL after the new frames
    with open(wal, "rb") as f:
        new_wal = f.read()
    assert new_wal[:32] != old_wal[:32], "WAL header was not replaced"
    for end in (len(new_wal), len(new_wal) + 4120, 128 * MB, 297 * MB, len(old_wal)):
        check_copy(db, new_wal + old_wal[len(new_wal):end], acked)
    con = sqlite3.connect(db)
    assert acked <= {r[0] for r in con.execute("SELECT id FROM memories")}
    con.close()
    log.seek(0)
    assert log.read().count("rejecting writes") == 1
    print(f"    PASS: WAL capped at {peak // MB} MiB, other tenant p50 {p50:.1f} ms, "
          f"{len(acked)} saves survive leftover old WAL")
finally:
    srv.kill(); srv.wait()
    shutil.rmtree(root)
PY

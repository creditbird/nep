#!/usr/bin/env bash
# Regression suite for NEP #37: memories saved through MCP (HTTP POST /mcp and stdio
# `nepd mcp`) must be embedded the same way as POST /v1/ingest.
# NEP #50: a burst larger than the embed pipeline, and a stdio session that ends right
# after a save, must not lose embeddings; a failed embedding must be reported.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
NEPD_BIN="${NEPD_BIN:-${REPO_ROOT}/build/nepd}"

if [[ ! -x "${NEPD_BIN}" ]]; then
  echo "ERROR: nepd binary not found or not executable at: ${NEPD_BIN}" >&2
  exit 1
fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/nep-mcp-embed.XXXXXX")"
trap 'rm -rf "${TMP_DIR}"' EXIT

NEPD_BIN="${NEPD_BIN}" TMP_DIR="${TMP_DIR}" python3 -I - <<'PY'
import contextlib, http.client, http.server, json, os, re, signal, socket, sqlite3, subprocess, threading, time

BIN = os.environ["NEPD_BIN"]
TMP = os.environ["TMP_DIR"]
VEC = [0.9, 0.4, 0.1, 0.05, 0.0, 0.0, 0.0, 0.0]
# Shares no word with any stored text, so a hit can only come from vector search.
VECTOR_ONLY_QUERY = "which marine creature glows underwater"

emb_mode = ["ok"]          # ok | slow | fail | hang
emb_texts = []
emb_lock = threading.Lock()


class Embedder(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_POST(self):
        req = json.loads(self.rfile.read(int(self.headers.get("Content-Length", "0"))))
        with emb_lock:
            emb_texts.append(req.get("input") or req.get("prompt") or "")
        mode = emb_mode[0]
        if mode == "hang":
            time.sleep(3)
        if mode == "slow":
            time.sleep(0.002)
        status = 500 if mode == "fail" else 200
        body = json.dumps({"embeddings": [VEC]}).encode()
        try:
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        except OSError:
            pass


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


emb_port = free_port()
emb_srv = http.server.ThreadingHTTPServer(("127.0.0.1", emb_port), Embedder)
emb_srv.daemon_threads = True
threading.Thread(target=emb_srv.serve_forever, daemon=True).start()

ENV = {k: v for k, v in os.environ.items() if not k.startswith("NEP_")}
EMBED_ARGS = ["--embed-provider", "ollama", "--embed-url", f"http://127.0.0.1:{emb_port}/api/embed",
              "--embed-model", "test-model", "--embed-codec", "f32", "--http-timeout-ms", "1000"]


def http_req(port, method, path, body=None, conn=None):
    own = conn is None
    conn = conn or http.client.HTTPConnection("127.0.0.1", port, timeout=10)
    conn.request(method, path, body=body, headers={"Content-Type": "application/json"})
    res = conn.getresponse()
    data = res.read()
    if own:
        conn.close()
    return res.status, data


@contextlib.contextmanager
def daemon(name, extra):
    port = free_port()
    db = os.path.join(TMP, name + ".db")
    log = os.path.join(TMP, name + ".log")
    with open(log, "wb") as out:
        proc = subprocess.Popen([BIN, "serve", "--db", db, "--listen", f"127.0.0.1:{port}"] + extra,
                                stdout=out, stderr=subprocess.STDOUT, env=ENV)
    try:
        deadline = time.time() + 5
        while True:
            try:
                if http_req(port, "GET", "/health")[0] == 200:
                    break
            except OSError:
                pass
            assert proc.poll() is None and time.time() < deadline, open(log).read()
            time.sleep(0.02)
        yield port, db
        assert proc.poll() is None, ("nepd died", proc.returncode, open(log).read())
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()


def rpc(args, name="memory_save"):
    return json.dumps({"jsonrpc": "2.0", "id": 7, "method": "tools/call",
                       "params": {"name": name, "arguments": args}})


def tool_result(raw):
    res = json.loads(raw)["result"]
    assert not res.get("isError", False), res
    return json.loads(res["content"][0]["text"])


def mcp_save(port, args, conn=None):
    st, raw = http_req(port, "POST", "/mcp", rpc(args), conn=conn)
    assert st == 200, (st, raw)
    out = tool_result(raw)
    assert out["memory_ids"], out
    return out["memory_ids"]


def rest_save(port, args):
    st, raw = http_req(port, "POST", "/v1/ingest", json.dumps(args))
    assert st == 202, (st, raw)
    return json.loads(raw)["memory_ids"]


def rows(db, ids):
    with contextlib.closing(sqlite3.connect(db, timeout=5)) as con:
        marks = ",".join("?" * len(ids))
        got = con.execute(f"SELECT id, fact_text, embedding, embedding_model FROM memories WHERE id IN ({marks}) ORDER BY id", ids).fetchall()
    assert len(got) == len(ids), ("memory lost", ids, got)
    return got


def assert_embedded(db, ids, label):
    deadline = time.time() + 5
    while True:
        got = rows(db, ids)
        if all(r[2] is not None for r in got):
            break
        assert time.time() < deadline, f"{label}: no embedding for {[r[0] for r in got if r[2] is None]}"
        time.sleep(0.02)
    for _, text, blob, model in got:
        assert blob[0] == 1 and model == "test-model", (label, blob[:1], model)
        with emb_lock:
            assert text in emb_texts, f"{label}: embedder never saw the stored text"


def assert_vector_hit(port, ent, ids, label):
    st, raw = http_req(port, "POST", "/v1/recall", json.dumps({"entity_id": ent, "query": VECTOR_ONLY_QUERY}))
    assert st == 200, (st, raw)
    hits = {h["id"]: h for h in json.loads(raw)["hits"]}
    for mid in ids:
        assert mid in hits and hits[mid]["vec_rank"] > 0 and hits[mid]["fts_rank"] == 0, (label, mid, hits)


with daemon("on", EMBED_ARGS) as (port, db):
    ids = mcp_save(port, {"entity_id": "c_only", "content": "Customer wants parcels delivered after lunch"})
    assert_embedded(db, ids, "http content-only")
    assert_vector_hit(port, "c_only", ids, "http content-only")

    ids = mcp_save(port, {"entity_id": "facts", "facts": [
        {"action": "ADD", "tier": "episodic", "fact_text": "Customer pays by bank transfer"},
        {"action": "ADD", "tier": "preference", "fact_text": "Customer likes a phone call first"}]})
    assert len(ids) == 2, ids
    assert_embedded(db, ids, "http facts[]")
    assert_vector_hit(port, "facts", ids, "http facts[]")

    # No entity_id: the server injects the default entity while rewriting the request.
    ids = mcp_save(port, {"content": "Warehouse closes early on Saturday"})
    assert_embedded(db, ids, "http default entity")

    # Content above one chunk becomes several facts, each with its own vector.
    ids = mcp_save(port, {"entity_id": "chunks", "content": "green tea order for the office\n" * 500})
    assert len(ids) >= 2, ids
    with contextlib.closing(sqlite3.connect(db, timeout=5)) as con:
        deadline = time.time() + 5
        while con.execute("SELECT COUNT(*) FROM memories WHERE entity_id='chunks' AND embedding IS NULL").fetchone()[0]:
            assert time.time() < deadline, "chunked content: missing embeddings"
            time.sleep(0.02)

    # Two saves on one keep-alive connection.
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
    first = mcp_save(port, {"entity_id": "ka", "content": "First note on a shared connection"}, conn=conn)
    second = mcp_save(port, {"entity_id": "ka", "content": "Second note on a shared connection"}, conn=conn)
    conn.close()
    assert_embedded(db, first + second, "http keep-alive")

    # A caller-supplied vector is kept, not replaced.
    own = [0.0, 1.0]
    before = len(emb_texts)
    ids = mcp_save(port, {"entity_id": "own", "facts": [
        {"action": "ADD", "tier": "episodic", "fact_text": "Vector supplied by the caller", "embedding": own}]})
    ctl = mcp_save(port, {"entity_id": "own", "content": "Sentinel saved after the supplied vector"})
    assert_embedded(db, ctl, "sentinel")
    with emb_lock:
        assert "Vector supplied by the caller" not in emb_texts[before:], emb_texts[before:]
    assert rows(db, ids)[0][2] is not None
print("    PASS: POST /mcp memory_save embeds content-only and facts[] and both are found by vector search")

# stdio transport (`nepd mcp`)
db = os.path.join(TMP, "stdio.db")
with open(os.path.join(TMP, "stdio.log"), "wb") as err:
    proc = subprocess.Popen([BIN, "mcp", "--db", db] + EMBED_ARGS, stdin=subprocess.PIPE,
                            stdout=subprocess.PIPE, stderr=err, env=ENV)
try:
    saved = []
    for args in ({"entity_id": "stdio", "content": "Invoice goes to the accounting desk"},
                 {"entity_id": "stdio", "facts": [{"action": "ADD", "tier": "episodic",
                                                   "fact_text": "Gate code changes every month"}]}):
        proc.stdin.write((rpc(args) + "\n").encode())
        proc.stdin.flush()
        saved += tool_result(proc.stdout.readline())["memory_ids"]
    assert_embedded(db, saved, "stdio")
finally:
    proc.stdin.close()
    proc.wait(timeout=5)
print("    PASS: stdio nepd mcp memory_save embeds content-only and facts[]")

# Failing or hanging embedder: MCP behaves like /v1/ingest (saved, no vector, full-text recall).
for mode in ("fail", "hang"):
    emb_mode[0] = mode
    with daemon(mode, EMBED_ARGS) as (port, db):
        results = []
        for save, ent in ((rest_save, "rest"), (mcp_save, "mcp")):
            t0 = time.time()
            ids = save(port, {"entity_id": ent, "facts": [
                {"action": "ADD", "tier": "episodic", "fact_text": "Umbrella stays at the front desk"}]})
            assert time.time() - t0 < 1.0, f"{mode}: {ent} save waited for the embedder"
            results.append((ent, ids))
        wanted = [f"memory_id={ids[0]} code=-" for _, ids in results]
        log = os.path.join(TMP, mode + ".log")
        deadline = time.time() + 10
        while not all(w in open(log).read() for w in wanted):
            assert time.time() < deadline, (mode, "embedding failure not reported", wanted, open(log).read())
            time.sleep(0.05)
        assert "nepd: embed failed, tenant=" in open(log).read()
        for ent, ids in results:
            assert rows(db, ids)[0][2] is None, (mode, ent)
            st, raw = http_req(port, "POST", "/v1/recall", json.dumps({"entity_id": ent, "query": "umbrella"}))
            assert st == 200 and ids[0] in [h["id"] for h in json.loads(raw)["hits"]], (mode, ent, raw)
print("    PASS: failing or hanging embedder never loses or delays a save")

# More tenants than pool slots, saved concurrently while the embedder lags: more jobs than
# the debounce channels hold, so none may be dropped.
emb_mode[0] = "slow"
data_dir = os.path.join(TMP, "tenants")
os.mkdir(data_dir)
TENANTS, CLIENTS, SAVES = 8, 16, 2400
port = free_port()
with open(os.path.join(TMP, "tenants.log"), "wb") as out:
    proc = subprocess.Popen([BIN, "serve", "--data-dir", data_dir, "--tenant-pool-size", "1",
                             "--listen", f"127.0.0.1:{port}"] + EMBED_ARGS,
                            stdout=out, stderr=subprocess.STDOUT, env=ENV)


def tenant_counts():
    total = embedded = 0
    for t in range(TENANTS):
        path = os.path.join(data_dir, f"t{t}.db")
        with contextlib.closing(sqlite3.connect(path, timeout=5)) as con:
            a, b = con.execute("SELECT COUNT(*), COUNT(embedding) FROM memories").fetchone()
        total += a
        embedded += b
    return total, embedded


try:
    deadline = time.time() + 5
    while True:
        try:
            if http_req(port, "GET", "/health")[0] == 200:
                break
        except OSError:
            pass
        assert proc.poll() is None and time.time() < deadline
        time.sleep(0.02)
    statuses = []

    def client(c):
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=30)
        for i in range(c, SAVES, CLIENTS):
            conn.request("POST", "/v1/ingest", json.dumps({"entity_id": "e", "facts": [
                {"action": "ADD", "tier": "episodic", "fact_text": f"Burst note number {i}"}]}),
                {"Content-Type": "application/json", "X-Tenant-Id": f"t{i % TENANTS}"})
            res = conn.getresponse()
            res.read()
            statuses.append(res.status)
        conn.close()

    threads = [threading.Thread(target=client, args=(c,)) for c in range(CLIENTS)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    assert statuses == [202] * SAVES, sorted(set(statuses))
    last, stalled = -1, time.time()
    while True:
        total, embedded = tenant_counts()
        if embedded == SAVES:
            break
        if embedded != last:
            last, stalled = embedded, time.time()
        assert time.time() - stalled < 3, f"burst: {embedded} of {total} records embedded"
        time.sleep(0.1)
finally:
    proc.terminate()
    proc.wait(timeout=5)
print(f"    PASS: {SAVES} concurrent saves across {TENANTS} tenants with a pool of 1 are all embedded")

# A stdio client that closes stdin right after saving still gets its embeddings.
emb_mode[0] = "ok"
db = os.path.join(TMP, "stdio-eof.db")
lines = "".join(rpc({"entity_id": "eof", "content": f"Parting note number {i}"}) + "\n" for i in range(20))
done = subprocess.run([BIN, "mcp", "--db", db] + EMBED_ARGS, input=lines.encode(), capture_output=True,
                      env=ENV, timeout=60)
assert done.returncode == 0, done.stderr
ids = [i for line in done.stdout.splitlines() for i in tool_result(line)["memory_ids"]]
assert len(ids) == 20, ids
missing = [r[0] for r in rows(db, ids) if r[2] is None]
assert not missing, f"stdio EOF: no embedding for {missing}"
print("    PASS: stdio nepd mcp finishes queued embeddings before exit")

# NEP #64: stopping has one overall time limit and says how many embeddings were dropped.
EXIT_LIMIT = 8  # the documented budget is 5 s, plus room for a loaded host
STOP_SAVES = 40


def unfinished(log):
    found = re.findall(r"exiting with unfinished embeds=(\d+)", log)
    assert len(found) == 1, ("expected one unfinished-embeds line", log[-2000:])
    return int(found[0])


def check_stopped(label, proc, t0, db, log_path):
    try:
        proc.wait(timeout=60)
    finally:
        proc.kill()
    took = time.time() - t0
    assert proc.returncode == 0, (label, "exit status", proc.returncode)
    assert took < EXIT_LIMIT, (label, f"took {took:.1f}s to stop")
    log = open(log_path).read()
    with contextlib.closing(sqlite3.connect(db, timeout=5)) as con:
        total, embedded = con.execute("SELECT COUNT(*), COUNT(embedding) FROM memories").fetchone()
    assert total == STOP_SAVES, (label, total)
    left = unfinished(log)
    assert left > 0 and left + log.count("embed failed") + embedded == STOP_SAVES, (label, left, embedded, log[-2000:])


def stop_args(i):
    return {"entity_id": "stop", "content": f"Queued note number {i}"}


emb_mode[0] = "hang"
for sig in (signal.SIGTERM, signal.SIGINT):
    label = f"serve {sig.name}"
    port = free_port()
    db = os.path.join(TMP, label + ".db")
    log = os.path.join(TMP, label + ".log")
    with open(log, "wb") as out:
        proc = subprocess.Popen([BIN, "serve", "--db", db, "--listen", f"127.0.0.1:{port}"] + EMBED_ARGS,
                                stdout=out, stderr=subprocess.STDOUT, env=ENV)
    deadline = time.time() + 5
    while True:
        try:
            if http_req(port, "GET", "/health")[0] == 200:
                break
        except OSError:
            pass
        assert proc.poll() is None and time.time() < deadline
        time.sleep(0.02)
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
    for i in range(STOP_SAVES):
        mcp_save(port, stop_args(i), conn=conn)
    t0 = time.time()
    proc.send_signal(sig)  # the keep-alive connection stays open
    check_stopped(label, proc, t0, db, log)
    conn.close()
print("    PASS: stopping nepd serve with a hanging embedder is bounded and reports the dropped count")

for how in ("eof", "SIGTERM"):
    label = f"mcp {how}"
    db = os.path.join(TMP, label + ".db")
    log = os.path.join(TMP, label + ".log")
    with open(log, "wb") as err:
        proc = subprocess.Popen([BIN, "mcp", "--db", db] + EMBED_ARGS, stdin=subprocess.PIPE,
                                stdout=subprocess.PIPE, stderr=err, env=ENV)
    for i in range(STOP_SAVES):
        proc.stdin.write((rpc(stop_args(i)) + "\n").encode())
        proc.stdin.flush()
        tool_result(proc.stdout.readline())
    t0 = time.time()
    if how == "eof":
        proc.stdin.close()
    else:
        proc.send_signal(signal.SIGTERM)  # stdin stays open, the server is idle
    check_stopped(label, proc, t0, db, log)
print("    PASS: stopping nepd mcp with a hanging embedder is bounded and reports the dropped count")

# No embedder configured: unchanged.
with daemon("off", []) as (port, db):
    before = len(emb_texts)
    ids = mcp_save(port, {"entity_id": "off", "content": "Plain note without any embedder"})
    ids += mcp_save(port, {"entity_id": "off", "facts": [
        {"action": "ADD", "tier": "episodic", "fact_text": "Second plain note"}]})
    time.sleep(0.3)
    assert all(r[2] is None for r in rows(db, ids)) and len(emb_texts) == before
print("    PASS: without an embedder nothing changes")
PY

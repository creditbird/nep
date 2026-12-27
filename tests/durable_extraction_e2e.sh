#!/usr/bin/env bash
# An acknowledged turn is extracted sooner or later, and only once (#73).
# Uses a mock LLM on loopback and temporary databases.
#   NEPD_BIN=path/to/nepd ./tests/durable_extraction_e2e.sh [case ...]
# NEPD_OLD_BIN (optional): a 0.2.4 binary, used to create the database of the upgrade case.
set -euo pipefail
cd "$(dirname "$0")/.."
NEPD_BIN="${NEPD_BIN:-build/nepd}"
command -v python3 >/dev/null || { echo "error: python3 is required" >&2; exit 1; }
exec python3 - "$NEPD_BIN" "$@" <<'PY'
import concurrent.futures, http.client, http.server, json, os, shutil, signal, socket, sqlite3
import subprocess, sys, tempfile, threading, time

BIN = os.path.abspath(sys.argv[1])
ONLY = sys.argv[2:]
LONG = ["--debounce-ms", "2000"]      # the turn is still buffered when the process stops
SHORT = ["--debounce-ms", "300"]

def free_port():
    s = socket.socket(); s.bind(("127.0.0.1", 0)); p = s.getsockname()[1]; s.close(); return p

def reply(facts):
    content = json.dumps({"extracted_facts": facts, "updated_entity_summary": ""})
    return json.dumps({"id": "m", "choices": [{"index": 0, "message": {"role": "assistant", "content": content}}]}).encode()

class Env:
    """One temporary database, one mock LLM, any number of nepd processes."""
    def __init__(self, mode="ok", listen=True):
        self.root = tempfile.mkdtemp(prefix="dur.")
        self.db = self.root + "/m.db"
        self.mode = mode
        self.calls = []
        self.mock_port = free_port()
        self.server = None
        self.procs = []
        if listen:
            self.listen()

    def listen(self):
        env = self
        class Mock(http.server.BaseHTTPRequestHandler):
            def log_message(self, *a): pass
            def do_POST(self):
                body = self.rfile.read(int(self.headers["Content-Length"])).decode()
                mode = env.mode
                env.calls.append(body)
                code, out = 200, reply([{"action": "ADD", "tier": "episodic", "fact_text": "customer wants blue paint", "edges": []}])
                if mode == "500": code, out = 500, b'{"error":"x"}'
                if mode == "429": code, out = 429, b'{"error":"slow down"}'
                if mode == "badjson": out = b'{"choices":[{"message":{"content":"not json"}}]}'
                if mode == "empty": out = reply([])
                if mode == "slow": time.sleep(33)
                try:
                    self.send_response(code)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(out)))
                    self.end_headers()
                    self.wfile.write(out)
                except OSError:
                    pass
        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", self.mock_port), Mock)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def environ(self):
        e = {k: v for k, v in os.environ.items() if not k.startswith("NEP_")}
        e.update(HOME=self.root, NEP_LLM_API_KEY="local-test-key")
        return e

    def llm_args(self):
        return ["--llm-provider", "openai", "--llm-url", f"http://127.0.0.1:{self.mock_port}/v1/chat/completions", "--llm-model", "m"]

    def serve(self, window=SHORT, binary=BIN, llm=True, data_dir=None):
        port = free_port()
        store = ["--data-dir", data_dir] if data_dir else ["--db", self.db]
        args = [binary, "serve"] + store + ["--listen", f"127.0.0.1:{port}"] + window + (self.llm_args() if llm else [])
        p = subprocess.Popen(args, stdout=subprocess.DEVNULL, stderr=open(self.root + "/err", "a"), env=self.environ())
        p.port = port
        self.procs.append(p)
        for _ in range(300):
            try:
                if req(p, "GET", "/health")[0] == 200:
                    return p
            except OSError:
                time.sleep(0.02)
        raise AssertionError("nepd did not start")

    def close(self):
        for p in self.procs:
            if p.poll() is None:
                p.kill(); p.wait()
        if self.server:
            self.server.shutdown(); self.server.server_close()
        shutil.rmtree(self.root, ignore_errors=True)

def req(p, method, path, body=None, headers=None):
    c = http.client.HTTPConnection("127.0.0.1", p.port, timeout=30)
    hdrs = {"Content-Type": "application/json"}
    if headers:
        hdrs.update(headers)
    c.request(method, path, None if body is None else json.dumps(body), hdrs)
    r = c.getresponse(); d = r.read(); c.close()
    return r.status, d

def ingest(p, session="s", text="the customer wants blue paint", tenant=None):
    hdrs = {"X-Tenant-Id": tenant} if tenant else None
    status = req(p, "POST", "/v1/ingest", {"entity_id": "e", "session_id": session, "raw_content": text}, hdrs)[0]
    assert status == 202, f"ingest returned {status}"

def hits(p, tenant=None):
    hdrs = {"X-Tenant-Id": tenant} if tenant else None
    d = req(p, "POST", "/v1/recall", {"entity_id": "e", "query": "blue paint", "limit": 5}, hdrs)[1]
    return len(json.loads(d)["hits"])

def wait_hits(p, seconds, tenant=None):
    end = time.time() + seconds
    while time.time() < end:
        if hits(p, tenant):
            return
        time.sleep(0.5)
    raise AssertionError(f"not recallable after {seconds} s")

def stop_case(sig):
    def run():
        env = Env()
        try:
            p = env.serve(LONG)
            ingest(p)
            p.send_signal(sig); p.wait(20)
            assert len(env.calls) == 0, "the turn was not buffered at the stop"
            wait_hits(env.serve(LONG), 45)
            assert len(env.calls) == 1, f"{len(env.calls)} LLM calls"
        finally:
            env.close()
    return run

def mcp_case():
    env = Env()
    try:
        p = subprocess.Popen([BIN, "mcp", "--db", env.db] + LONG + env.llm_args(), stdin=subprocess.PIPE,
                             stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=env.environ(), text=True)
        env.procs.append(p)
        for m in ({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-03-26", "capabilities": {}, "clientInfo": {"name": "t", "version": "1"}}},
                  {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "memory_save", "arguments": {"entity_id": "e", "session_id": "s", "content": "the customer wants blue paint"}}}):
            p.stdin.write(json.dumps(m) + "\n"); p.stdin.flush()
            out = p.stdout.readline()
        assert "accepted" in out, out[:200]
        p.stdin.close(); p.wait(20)
        wait_hits(env.serve(LONG), 45)
        assert len(env.calls) == 1, f"{len(env.calls)} LLM calls"
    finally:
        env.close()

def failure_case(mode):
    def run():
        env = Env(mode="ok" if mode == "refused" else mode, listen=mode != "refused")
        try:
            p = env.serve()
            ingest(p)
            time.sleep(36 if mode == "slow" else 3)
            assert hits(p) == 0
            env.mode = "ok"
            if mode == "refused":
                env.listen()
            wait_hits(p, 60)
        finally:
            env.close()
    return run

def empty_case():
    env = Env(mode="empty")
    try:
        p = env.serve()
        ingest(p)
        time.sleep(20)
        assert len(env.calls) == 1, f"{len(env.calls)} LLM calls for an empty answer"
    finally:
        env.close()

def writer_rejects_case():
    env = Env()
    try:
        p = env.serve()
        db = sqlite3.connect(env.db, timeout=10)
        db.execute("CREATE TRIGGER reject_facts BEFORE INSERT ON memories BEGIN SELECT RAISE(ABORT,'no'); END")
        db.commit()
        ingest(p)
        time.sleep(3)
        assert len(env.calls) == 1 and hits(p) == 0
        db.execute("DROP TRIGGER reject_facts"); db.commit(); db.close()
        wait_hits(p, 60)
    finally:
        env.close()

def upgrade_case():
    env = Env()
    try:
        old = os.environ.get("NEPD_OLD_BIN")
        p = env.serve(SHORT, os.path.abspath(old) if old else BIN, llm=False)
        ingest_status = req(p, "POST", "/v1/ingest", {"entity_id": "e", "session_id": "old", "raw_content": "an old episode"})[0]
        assert ingest_status in (200, 201, 202), ingest_status
        p.send_signal(signal.SIGTERM); p.wait(20)
        n = sqlite3.connect(env.db).execute("SELECT count(*) FROM episodes").fetchone()[0]
        assert n == 1, f"{n} old episodes"
        env.serve()
        time.sleep(20)
        assert len(env.calls) == 0, f"{len(env.calls)} LLM calls for old episodes"
    finally:
        env.close()

def two_processes_case():
    env = Env()
    try:
        a, b = env.serve(), env.serve()
        for i in range(4):
            ingest(a, f"a{i}", f"turn marker alpha{'x' * i}end")
            ingest(b, f"b{i}", f"turn marker bravo{'x' * i}end")
        time.sleep(20)
        for name in ("alpha", "bravo"):
            for i in range(4):
                mark = f"{name}{'x' * i}end"
                n = sum(mark in c for c in env.calls)
                assert n == 1, f"{mark}: {n} LLM calls"
    finally:
        env.close()

def data_dir_case():
    env = Env()
    try:
        ddir = env.root + "/tenants"
        os.makedirs(ddir, exist_ok=True)
        # First tenant written before a restart
        p1 = env.serve(LONG, data_dir=ddir)
        ingest(p1, tenant="tenant-alpha")
        p1.send_signal(signal.SIGTERM); p1.wait(20)
        assert len(env.calls) == 0, "tenant-alpha turn was not buffered at the stop"

        # Restarted server opens tenants on demand (not at startup)
        p2 = env.serve(LONG, data_dir=ddir)
        wait_hits(p2, 45, tenant="tenant-alpha")
        assert len(env.calls) == 1, f"{len(env.calls)} LLM calls for tenant-alpha"

        # Second tenant written by another process after p2 is already running, then opened via recall on p2
        p3 = env.serve(LONG, data_dir=ddir)
        ingest(p3, tenant="tenant-beta")
        p3.send_signal(signal.SIGKILL); p3.wait(20)
        assert len(env.calls) == 1, "tenant-beta turn was not buffered at the kill"
        wait_hits(p2, 45, tenant="tenant-beta")
        assert len(env.calls) == 2, f"{len(env.calls)} LLM calls after tenant-beta"
    finally:
        env.close()

def abandon_log_case():
    env = Env(mode="500")
    try:
        p = env.serve()
        marker = "PRIVATE_CONVERSATION_SENTENCE_NEVER_LOG"
        ingest(p, text=f"the customer wants blue paint ({marker})")
        # Wait for first attempt to fail
        deadline = time.time() + 10
        while time.time() < deadline and len(env.calls) < 1:
            time.sleep(0.1)
        assert len(env.calls) >= 1, "first LLM attempt did not fire"
        time.sleep(0.5)
        # Fast-forward attempts to 30 and make it due now so attempt 31 triggers abandonment
        db = sqlite3.connect(env.db, timeout=10)
        db.execute("UPDATE extract_pending SET attempts = 30, next_at = 0")
        db.commit()
        db.close()
        deadline = time.time() + 15
        while time.time() < deadline:
            c = sqlite3.connect(env.db, timeout=10).execute("SELECT count(*) FROM extract_pending").fetchone()[0]
            if c == 0:
                break
            time.sleep(0.2)
        c = sqlite3.connect(env.db, timeout=10).execute("SELECT count(*) FROM extract_pending").fetchone()[0]
        assert c == 0, f"expected row abandoned, still {c} pending"
        time.sleep(0.3)
        err = open(env.root + "/err").read()
        assert "abandoned" in err and "episode_id=" in err, f"missing abandon log: {err!r}"
        assert marker not in err, f"conversation content leaked to stderr: {err!r}"
    finally:
        env.close()

def proc_cpu_seconds(pid):
    stat_path = f"/proc/{pid}/stat"
    if os.path.exists(stat_path):
        fields = open(stat_path).read().rpartition(")")[2].split()
        ticks = int(fields[11]) + int(fields[12])
        return ticks / os.sysconf("SC_CLK_TCK")
    try:
        out = subprocess.check_output(["ps", "-o", "time=", "-p", str(pid)], text=True).strip()
        if not out:
            return None
        parts = out.split(":")
        secs = 0.0
        for p in parts:
            secs = secs * 60.0 + float(p)
        return secs
    except Exception:
        return None

def claim_fail_no_spin_case():
    env = Env()
    try:
        p = env.serve(SHORT)
        db = sqlite3.connect(env.db, timeout=10)
        db.execute("CREATE TRIGGER block_claim BEFORE UPDATE ON extract_pending BEGIN SELECT RAISE(ABORT,'busy'); END")
        db.commit()
        ingest(p)
        # Wait past both live debounce (0.3s) and initial extract_pending next_at
        # (ceil(300 * 6 / 1000) + 1 = 3s) so Worker 3 has already hit the failing
        # claim (including retry claim_kind=2) before the 2s CPU window starts.
        time.sleep(3.3)
        c0 = proc_cpu_seconds(p.pid)
        t0 = time.monotonic()
        time.sleep(1.0)
        ht0 = time.monotonic()
        st = req(p, "GET", "/health")[0]
        hdt = time.monotonic() - ht0
        assert st == 200 and hdt < 1.0, f"/health status={st} latency={hdt:.3f}s"
        rem = max(0.0, 2.0 - (time.monotonic() - t0))
        if rem > 0:
            time.sleep(rem)
        c1 = proc_cpu_seconds(p.pid)
        if c0 is not None and c1 is not None:
            dcpu = c1 - c0
            assert dcpu < 0.6, f"hot spin detected on failed claim: cpu delta={dcpu:.3f}s in 2s"
        assert len(env.calls) == 0, f"expected 0 LLM calls while claim is blocked, got {len(env.calls)}"
        db.execute("DROP TRIGGER block_claim")
        db.commit()
        db.close()
        wait_hits(p, 45)
        assert len(env.calls) == 1, f"{len(env.calls)} LLM calls after dropping trigger"
    finally:
        env.close()

def data_dir_evict_retouch_case():
    env = Env()
    try:
        ddir = env.root + "/tenants"
        os.makedirs(ddir, exist_ok=True)
        p1 = env.serve(LONG, data_dir=ddir)
        for i in range(70):
            assert hits(p1, tenant=f"tenant-{i:02d}") == 0
        time.sleep(2.0)

        p2 = env.serve(LONG, data_dir=ddir)
        ingest(p2, tenant="tenant-00")
        p2.send_signal(signal.SIGKILL); p2.wait(20)
        assert len(env.calls) == 0, "tenant-00 turn was not buffered at the kill"

        wait_hits(p1, 45, tenant="tenant-00")
        assert len(env.calls) == 1, f"{len(env.calls)} LLM calls for evicted tenant-00"
    finally:
        env.close()

CASES = {
    "serve-sigterm": stop_case(signal.SIGTERM),
    "serve-sigkill": stop_case(signal.SIGKILL),
    "mcp-close": mcp_case,
    "llm-500": failure_case("500"),
    "llm-429": failure_case("429"),
    "llm-badjson": failure_case("badjson"),
    "llm-refused": failure_case("refused"),
    "llm-timeout": failure_case("slow"),
    "writer-rejects": writer_rejects_case,
    "empty-answer": empty_case,
    "upgrade": upgrade_case,
    "two-processes": two_processes_case,
    "data-dir": data_dir_case,
    "abandon-log": abandon_log_case,
    "claim-fail-no-spin": claim_fail_no_spin_case,
    "data-dir-evict-retouch": data_dir_evict_retouch_case,
}

failed = 0
with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
    futures = {pool.submit(f): n for n, f in CASES.items() if not ONLY or n in ONLY}
    for fut in concurrent.futures.as_completed(futures):
        try:
            fut.result()
            print(f"PASS {futures[fut]}", flush=True)
        except Exception as e:
            failed += 1
            print(f"FAIL {futures[fut]}: {e}", flush=True)
print(f"durable_extraction_e2e: {failed} failed")
sys.exit(1 if failed else 0)
PY

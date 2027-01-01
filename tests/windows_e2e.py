"""Checks for the parts of nepd that the Windows build rewrites or that only Windows can break.

Covers hook, connect, doctor, MCP over stdio, the HTTP client, LLM extraction and
embedding over TLS, a hard stop with a buffered turn, and (on Windows) junctions.
The same file runs on Linux and macOS, which keeps the expectations honest.

Usage: python tests/windows_e2e.py <path-to-nepd>
Needs the `openssl` command for the throwaway certificate authority.
"""

import contextlib
import http.client
import http.server
import json
import os
import queue
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time

BIN = os.path.abspath(sys.argv[1])
ROOT = tempfile.mkdtemp(prefix="nep-win.")
HOME = os.path.join(ROOT, "home")
os.makedirs(HOME)
ENV = {k: v for k, v in os.environ.items() if not k.startswith("NEP_")}
ENV.update(HOME=HOME, USERPROFILE=HOME, NEP_LLM_API_KEY="local-test-key")
WINDOWS = os.name == "nt"
PROCS = []
failed = []


def run(*args, stdin=None, env=None):
    return subprocess.run([BIN, *args], input=stdin, capture_output=True, timeout=60,
                          env=env or ENV, cwd=ROOT)


def text(res):
    return (res.stdout + res.stderr).decode("utf-8", "replace")


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def request(port, method, path, body=None):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=30)
    conn.request(method, path, None if body is None else json.dumps(body),
                 {"Content-Type": "application/json"})
    res = conn.getresponse()
    data = res.read()
    conn.close()
    return res.status, data.decode("utf-8", "replace")


def serve(name, *extra):
    port = free_port()
    log = os.path.join(ROOT, name + ".log")
    with open(log, "ab") as out:
        proc = subprocess.Popen([BIN, "serve", "--listen", f"127.0.0.1:{port}", *extra],
                                stdout=out, stderr=subprocess.STDOUT, env=ENV, cwd=ROOT)
    PROCS.append(proc)
    deadline = time.time() + 15
    while True:
        try:
            if request(port, "GET", "/health")[0] == 200:
                return proc, port, log
        except OSError:
            pass
        assert proc.poll() is None and time.time() < deadline, read(log)
        time.sleep(0.05)


def read(path):
    with open(path, "rb") as f:
        return f.read().decode("utf-8", "replace")


def wait_for(what, check, seconds=30):
    deadline = time.time() + seconds
    while True:
        if check():
            return
        assert time.time() < deadline, f"timed out: {what}"
        time.sleep(0.1)


def check(name, fn):
    try:
        fn()
        print(f"PASS {name}", flush=True)
    except Exception as exc:  # report every case, then fail once
        failed.append(name)
        print(f"FAIL {name}: {type(exc).__name__}: {exc}", flush=True)
    finally:
        while PROCS:
            proc = PROCS.pop()
            if proc.poll() is None:
                proc.kill()
                proc.wait()


DB = os.path.join(ROOT, "main.db")


def hook_local():
    assert run("init", "--db", DB).returncode == 0
    res = run("save", "cust_1", "prefers green tea in the afternoon", "--tier", "core",
              "--db", DB)
    assert res.returncode == 0, text(res)
    payload = json.dumps({"workspacePaths": ["/work/app"], "conversationId": "c1"}).encode()
    res = run("hook", "session-start", "--db", DB, "--entity", "cust_1", stdin=payload)
    assert res.returncode == 0, text(res)
    assert "green tea" in json.dumps(json.loads(res.stdout)), text(res)


def hook_on_stop_server():
    """on-stop with --server posts the transcript turn to the daemon over HTTP."""
    server, base = upstream(False)
    try:
        CALLS.update(llm=0, embed=0)
        _, port, log = serve("hook-server", "--db", os.path.join(ROOT, "hook-server.db"),
                             "--debounce-ms", "200", *model_args(base))
        transcript = os.path.join(ROOT, "transcript.jsonl")
        with open(transcript, "w") as f:
            for role, content in (("user", "We want blue paint."), ("assistant", "Noted.")):
                f.write(json.dumps({"role": role, "content": content}) + "\n")
        payload = json.dumps({"workspacePaths": ["/work/paint"], "conversationId": "c2",
                              "transcriptPath": transcript,
                              "terminationReason": "NO_TOOL_CALL"}).encode()
        res = run("hook", "on-stop", "--server", f"http://127.0.0.1:{port}", "--entity", "paint",
                  "--db", os.path.join(ROOT, "hook-local.db"), stdin=payload)
        assert res.returncode == 0, text(res)
        wait_for("turn posted by the hook", lambda: recalled(port, "paint"))
        print(read(log)[-600:])
    finally:
        server.shutdown()
        server.server_close()


def connect_and_doctor():
    res = run("connect", "claude-code", "--db", DB)
    assert res.returncode == 0, text(res)
    written = []
    for base, _, files in os.walk(HOME):
        written += [os.path.join(base, f) for f in files]
    assert any("nepd" in read(p) for p in written), (written, text(res))
    res = run("connect", "--all", "--dry-run", "--db", DB)
    assert res.returncode == 0, text(res)
    res = run("doctor", "--db", DB)
    print(text(res))
    res = run("status", "--db", DB)
    assert res.returncode == 0, text(res)


def mcp_stdio():
    proc = subprocess.Popen([BIN, "mcp", "--db", DB], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, env=ENV, cwd=ROOT)
    PROCS.append(proc)
    lines = queue.Queue()
    threading.Thread(target=lambda: [lines.put(l) for l in proc.stdout], daemon=True).start()

    def call(num, method, params):
        msg = {"jsonrpc": "2.0", "id": num, "method": method, "params": params}
        proc.stdin.write((json.dumps(msg) + "\n").encode())
        proc.stdin.flush()
        reply = json.loads(lines.get(timeout=20))
        assert reply["id"] == num and "result" in reply, reply
        return reply["result"]

    call(1, "initialize", {"protocolVersion": "2024-11-05", "capabilities": {},
                           "clientInfo": {"name": "t", "version": "1"}})
    time.sleep(2.5)  # the server must keep waiting on a quiet pipe
    assert proc.poll() is None, proc.returncode
    call(2, "tools/call", {"name": "memory_save",
                           "arguments": {"entity_id": "mcp_1", "content": "the ferry leaves at nine"}})
    time.sleep(1.5)
    found = call(3, "tools/call", {"name": "memory_recall",
                                   "arguments": {"entity_id": "mcp_1", "query": "ferry"}})
    assert "leaves at nine" in json.dumps(found), found
    proc.stdin.close()
    assert proc.wait(timeout=20) == 0, proc.returncode


def make_ca():
    def openssl(*args):
        subprocess.run(["openssl", *args], check=True, capture_output=True, cwd=ROOT)

    with open(os.path.join(ROOT, "ext.cnf"), "w") as f:
        f.write("subjectAltName=DNS:localhost,IP:127.0.0.1\nbasicConstraints=CA:FALSE\n")
    openssl("req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-keyout", "ca.key",
            "-out", "ca.pem", "-subj", "/CN=nep-test-ca", "-addext", "basicConstraints=critical,CA:TRUE",
            "-addext", "keyUsage=critical,keyCertSign,cRLSign")
    openssl("req", "-newkey", "rsa:2048", "-nodes", "-keyout", "srv.key", "-out", "srv.csr",
            "-subj", "/CN=localhost")
    openssl("x509", "-req", "-days", "2", "-in", "srv.csr", "-CA", "ca.pem", "-CAkey", "ca.key",
            "-CAcreateserial", "-out", "srv.pem", "-extfile", "ext.cnf")


CALLS = {"llm": 0, "embed": 0}


class Upstream(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_POST(self):
        self.rfile.read(int(self.headers.get("Content-Length", "0")))
        if self.path.startswith("/api/embed"):
            CALLS["embed"] += 1
            body = {"embeddings": [[0.9, 0.4, 0.1, 0.05, 0.0, 0.0, 0.0, 0.0]]}
        else:
            CALLS["llm"] += 1
            facts = [{"action": "ADD", "tier": "episodic", "fact_text": "customer wants blue paint",
                      "edges": []}]
            content = json.dumps({"extracted_facts": facts, "updated_entity_summary": ""})
            body = {"id": "m", "choices": [{"index": 0, "finish_reason": "stop",
                                            "message": {"role": "assistant", "content": content}}]}
        data = json.dumps(body).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def upstream(tls):
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Upstream)
    server.daemon_threads = True
    server.handle_error = lambda *a: None
    if tls:
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(os.path.join(ROOT, "srv.pem"), os.path.join(ROOT, "srv.key"))
        server.socket = ctx.wrap_socket(server.socket, server_side=True)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    scheme = "https" if tls else "http"
    return server, f"{scheme}://127.0.0.1:{server.server_address[1]}"


def model_args(base, *extra):
    return ["--llm-provider", "openai", "--llm-url", base + "/v1/chat/completions", "--llm-model", "m",
            "--embed-provider", "ollama", "--embed-url", base + "/api/embed", "--embed-model", "e",
            *extra]


def ingest(port, entity):
    status, body = request(port, "POST", "/v1/ingest",
                           {"entity_id": entity, "session_id": "s", "raw_content": "we want blue paint"})
    assert status == 202, (status, body)


def recalled(port, entity):
    return "customer wants blue paint" in request(
        port, "POST", "/v1/recall", {"entity_id": entity, "query": "blue paint"})[1]


def extraction(tls, trusted):
    server, base = upstream(tls)
    try:
        CALLS.update(llm=0, embed=0)
        name = f"x-{int(tls)}{int(trusted)}"
        extra = ["--db", os.path.join(ROOT, name + ".db"), "--debounce-ms", "200"]
        if trusted and tls:
            extra += ["--ca-file", os.path.join(ROOT, "ca.pem")]
        _, port, log = serve(name, *extra, *model_args(base))
        ingest(port, "paint")
        if trusted:
            wait_for("extracted fact", lambda: recalled(port, "paint"))
            wait_for("embedding call", lambda: CALLS["embed"] > 0)
        else:
            time.sleep(8)
            assert CALLS == {"llm": 0, "embed": 0}, ("untrusted certificate accepted", CALLS)
        print(read(log)[-600:])
    finally:
        server.shutdown()
        server.server_close()


def hard_stop_keeps_turn():
    server, base = upstream(False)
    try:
        CALLS.update(llm=0, embed=0)
        args = ["--db", os.path.join(ROOT, "stop.db"), *model_args(base)]
        proc, port, _ = serve("stop-1", *args, "--debounce-ms", "2000")
        ingest(port, "stop")
        assert CALLS["llm"] == 0, "the turn was not buffered"
        proc.kill()
        proc.wait()
        _, port, log = serve("stop-2", *args, "--debounce-ms", "200")
        wait_for("buffered turn after restart", lambda: recalled(port, "stop"), 60)
        print(read(log)[-600:])
    finally:
        server.shutdown()
        server.server_close()


def junction_rejected():
    docs = os.path.join(ROOT, "docs")
    sibling = os.path.join(docs, "sub_ok")
    outside = os.path.join(ROOT, "outside")
    os.makedirs(sibling)
    os.makedirs(outside)
    for path in (os.path.join(docs, "in.md"), os.path.join(sibling, "nested.md"),
                 os.path.join(outside, "secret.md")):
        with open(path, "w") as f:
            f.write("# Note\nbody\n")
    link = os.path.join(docs, "jump")
    if WINDOWS:
        subprocess.run(["cmd", "/c", "mklink", "/J", link, outside], check=True, capture_output=True)
    else:
        os.symlink(outside, link)
    try:
        res = run("sync-canonical", "--dir", docs, "--db", os.path.join(ROOT, "junction.db"))
        print(text(res))
        assert res.returncode != 0, "a directory link leaving the tree was followed"
        # Call sync-canonical through a live daemon and delete the directory while the
        # daemon is still running: on Windows a leaked _findfirst64 handle locks docs.
        proc, port, _ = serve("canon-junc", "--db", os.path.join(ROOT, "junction-srv.db"),
                              "--canonical-dir", docs)
        status, body = request(port, "POST", "/mcp", {
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": {"name": "memory_sync_canonical", "arguments": {}},
        })
        assert status == 200 and json.loads(body).get("result", {}).get("isError") is True, (status, body)
        os.rmdir(link) if WINDOWS else os.unlink(link)
        shutil.rmtree(docs)  # fails with WinError 32 if Find handle leaked
        assert not os.path.exists(docs)
        assert proc.poll() is None, "daemon crashed during canonical sync rejection"
    finally:
        if os.path.lexists(link):
            os.rmdir(link) if WINDOWS else os.unlink(link)
    os.makedirs(sibling, exist_ok=True)
    with open(os.path.join(docs, "in.md"), "w") as f:
        f.write("# Note\nbody\n")
    with open(os.path.join(sibling, "nested.md"), "w") as f:
        f.write("# Nested\nbody\n")
    res = run("sync-canonical", "--dir", docs, "--db", os.path.join(ROOT, "junction.db"))
    assert res.returncode == 0, text(res)


def hook_on_stop_windows_paths():
    """hook on-stop with native separators (\\ on Windows): valid works, \\..\\ and junction parent are rejected."""
    hp_db = os.path.join(ROOT, "hook-paths.db")
    assert run("init", "--db", hp_db).returncode == 0
    work_dir = os.path.join(ROOT, "hp_work")
    sub_dir = os.path.join(work_dir, "sub")
    outside_dir = os.path.join(ROOT, "hp_outside")
    os.makedirs(sub_dir)
    os.makedirs(outside_dir)

    valid_tp = os.path.join(sub_dir, "valid.jsonl")
    secret_tp = os.path.join(work_dir, "secret.jsonl")
    outside_tp = os.path.join(outside_dir, "junc_secret.jsonl")
    for p, phrase in (
        (valid_tp, "valid backslash transcript amber lantern"),
        (secret_tp, "dotdot escape secret cobalt vault"),
        (outside_tp, "junction parent secret crimson key"),
    ):
        with open(p, "w", encoding="utf-8") as f:
            f.write(json.dumps({"role": "user", "content": phrase}) + "\n")
            f.write(json.dumps({"role": "assistant", "content": "Noted."}) + "\n")

    # (a) Valid path using native separator (\ on Windows)
    payload_ok = json.dumps({"workspacePaths": [work_dir], "conversationId": "hp-ok",
                             "transcriptPath": valid_tp, "terminationReason": "NO_TOOL_CALL"}).encode()
    res = run("hook", "on-stop", "--db", hp_db, "--entity", "hp_ent", stdin=payload_ok)
    assert res.returncode == 0, text(res)
    rec = run("recall", "hp_ent", "amber lantern", "--db", hp_db, "--json")
    assert "amber lantern" in rec.stdout.decode("utf-8", "replace"), text(rec)

    # (b) Path containing \..\ (or /../ on Unix) must be rejected
    sep = "\\" if WINDOWS else "/"
    dotdot_tp = sub_dir + sep + ".." + sep + "secret.jsonl"
    payload_dd = json.dumps({"workspacePaths": [work_dir], "conversationId": "hp-dd",
                             "transcriptPath": dotdot_tp, "terminationReason": "NO_TOOL_CALL"}).encode()
    res = run("hook", "on-stop", "--db", hp_db, "--entity", "hp_ent", stdin=payload_dd)
    assert res.returncode == 0, text(res)
    rec = run("recall", "hp_ent", "cobalt vault", "--db", hp_db, "--json")
    assert "cobalt vault" not in rec.stdout.decode("utf-8", "replace"), text(rec)

    # (c) Parent directory is a junction (on Windows) or symlink (on Unix) using native separator
    junc_parent = os.path.join(work_dir, "junc_dir")
    if WINDOWS:
        subprocess.run(["cmd", "/c", "mklink", "/J", junc_parent, outside_dir], check=True, capture_output=True)
    else:
        os.symlink(outside_dir, junc_parent)
    try:
        junc_tp = junc_parent + sep + "junc_secret.jsonl"
        payload_jc = json.dumps({"workspacePaths": [work_dir], "conversationId": "hp-jc",
                                 "transcriptPath": junc_tp, "terminationReason": "NO_TOOL_CALL"}).encode()
        res = run("hook", "on-stop", "--db", hp_db, "--entity", "hp_ent", stdin=payload_jc)
        assert res.returncode == 0, text(res)
        rec = run("recall", "hp_ent", "crimson key", "--db", hp_db, "--json")
        assert "crimson key" not in rec.stdout.decode("utf-8", "replace"), text(rec)
    finally:
        if os.path.lexists(junc_parent):
            os.rmdir(junc_parent) if WINDOWS else os.unlink(junc_parent)


def init_nested_backslash_db():
    """init --db creates nested parent directories with native separators (\\ on Windows)."""
    sep = "\\" if WINDOWS else "/"
    nested_db = ROOT + sep + "nest_a" + sep + "nest_b" + sep + "nested.db"
    assert not os.path.exists(os.path.join(ROOT, "nest_a"))
    res = run("init", "--db", nested_db)
    assert res.returncode == 0, text(res)
    assert os.path.isfile(nested_db), f"missing {nested_db}"
    res = run("save", "nest_ent", "nested path quartz compass", "--db", nested_db)
    assert res.returncode == 0, text(res)
    res = run("recall", "nest_ent", "quartz compass", "--db", nested_db, "--json")
    assert res.returncode == 0 and "quartz compass" in res.stdout.decode("utf-8", "replace"), text(res)


def non_ascii_names():
    docs = os.path.join(ROOT, "tài liệu")
    os.makedirs(os.path.join(docs, "thư mục"))
    with open(os.path.join(docs, "thư mục", "ghi chú.md"), "w", encoding="utf-8") as f:
        f.write("# Ghi chú\nnội dung\n")
    res = run("sync-canonical", "--dir", "tài liệu", "--db", os.path.join(ROOT, "vn.db"))
    assert res.returncode == 0 and b'"inserted": 1' in res.stdout.replace(b'":1', b'": 1'), text(res)


def force_entity_enforced():
    fdb = os.path.join(ROOT, "force.db")
    assert run("init", "--db", fdb).returncode == 0
    pinned = dict(ENV, NEP_FORCE_ENTITY="team")
    res = run("save", "other", "pinned team decision alpha", "--tier", "core", "--db", fdb, env=pinned)
    assert res.returncode == 0, text(res)
    res = run("recall", "other", "decision alpha", "--db", fdb, "--json", env=pinned)
    assert res.returncode == 0 and '"entity_id":"team"' in res.stdout.decode("utf-8", "replace").replace(" ", ""), text(res)
    payload = json.dumps({"workspacePaths": ["/work/app"], "conversationId": "c-fe"}).encode()
    res = run("hook", "session-start", "--db", fdb, "--entity", "other", stdin=payload, env=pinned)
    assert res.returncode == 0 and "decision alpha" in json.dumps(json.loads(res.stdout)), text(res)
    bad = dict(ENV, NEP_FORCE_ENTITY="")
    assert run("recall", "team", "alpha", "--db", fdb, env=bad).returncode == 2
    res = run("hook", "session-start", "--db", fdb, "--entity", "team", stdin=payload, env=bad)
    assert res.returncode == 0 and json.loads(res.stdout) == {}, text(res)


try:
    check("hook session-start (local database)", hook_local)
    check("connect, doctor, status", connect_and_doctor)
    check("mcp over stdio", mcp_stdio)
    make_ca()
    check("LLM and embedding over TLS", lambda: extraction(True, True))
    check("TLS rejects an untrusted certificate", lambda: extraction(True, False))
    check("LLM and embedding over plain HTTP", lambda: extraction(False, True))
    check("hook on-stop --server (HTTP client)", hook_on_stop_server)
    check("hard stop keeps the buffered turn", hard_stop_keeps_turn)
    check("directory junction or link leaving the tree", junction_rejected)
    check("hook on-stop path safety (valid, traversal, junction parent)", hook_on_stop_windows_paths)
    check("init --db creates nested parent directories", init_nested_backslash_db)
    check("non-ASCII directory and file names", non_ascii_names)
    check("NEP_FORCE_ENTITY in CLI and hook", force_entity_enforced)
finally:
    shutil.rmtree(ROOT, ignore_errors=True)

if failed:
    sys.exit(f"{len(failed)} failed: {', '.join(failed)}")
print("PASS: windows_e2e")

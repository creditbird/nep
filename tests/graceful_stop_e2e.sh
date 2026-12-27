#!/usr/bin/env bash
# SIGTERM (#64, #71): nepd serve finishes the answers and requests that are under way, then exits 0.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export NEPD_BIN="${NEPD_BIN:-${SCRIPT_DIR}/../build/nepd}"
[[ -x "${NEPD_BIN}" ]] || { echo "ERROR: nepd binary not found: ${NEPD_BIN}" >&2; exit 1; }

python3 -I - <<'PY'
import json, os, re, shutil, signal, socket, sqlite3, subprocess, tempfile, time

BIN = os.environ["NEPD_BIN"]
root = os.path.realpath(tempfile.mkdtemp(prefix="nep-stop."))
db = os.path.join(root, "x.db")
env = {k: v for k, v in os.environ.items() if not k.startswith("NEP_")}
env["HOME"] = root
srv = None

def request(method, path, body=None, headers=""):
    data = json.dumps(body).encode() if body else b""
    if data:
        headers += f"Content-Type: application/json\r\nContent-Length: {len(data)}\r\n"
    return f"{method} {path} HTTP/1.1\r\nHost: localhost\r\n{headers}\r\n".encode(), data

def head_of(raw):
    """(status, length of the whole answer, body) once the headers are there."""
    head, _, body = raw.partition(b"\r\n\r\n")
    size = int(re.search(rb"(?i)\r\ncontent-length: *(\d+)", head).group(1))
    return int(head.split()[1]), len(head) + 4 + size, body

def read_all(c, pause=0.0):
    """Everything until the server closes, and how it closed."""
    raw = b""
    while True:
        try:
            part = c.recv(4096)
        except ConnectionResetError:
            return raw, "reset"
        if not part:
            return raw, "closed"
        raw += part
        time.sleep(pause)

def ask(method, path, body=None):
    with socket.create_connection(("127.0.0.1", port), timeout=10) as c:
        c.sendall(b"".join(request(method, path, body, "Connection: close\r\n")))
        return head_of(read_all(c)[0])

def start():
    global srv, port
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0)); port = s.getsockname()[1]
    srv = subprocess.Popen([BIN, "serve", "--db", db, "--listen", f"127.0.0.1:{port}"],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=env)
    for _ in range(200):
        try:
            if ask("GET", "/health")[0] == 200: return
        except OSError:
            assert srv.poll() is None, f"nepd exited early with {srv.returncode}"
            time.sleep(0.02)
    raise AssertionError("nepd did not become healthy")

def begin_stop():
    """Send SIGTERM and return once new connections are refused."""
    global t0
    t0 = time.monotonic()
    srv.send_signal(signal.SIGTERM)
    while time.monotonic() - t0 < 3:
        try:
            socket.create_connection(("127.0.0.1", port), timeout=2).close()
        except ConnectionRefusedError:
            return
        except OSError:
            pass
        time.sleep(0.005)
    raise AssertionError("new connections are still accepted 3 s after SIGTERM")

def stopped(label):
    """Exit status 0, and well before the 5 s limit that cuts unfinished work off."""
    rc = srv.wait(timeout=15)
    took = time.monotonic() - t0
    assert rc == 0, f"{label}: exit status {rc}"
    assert took < 4.5, f"{label}: took {took:.1f} s to stop"
    return took

try:
    start()
    for i in range(30):
        st = ask("POST", "/v1/ingest", {"entity_id": "big", "facts": [
            {"action": "ADD", "fact_text": f"tea note {i} " + "x" * 8000}]})[0]
        assert st == 202, st

    # A slow client is owed most of a large answer when SIGTERM arrives. The next request it has
    # already sent is not served, but must not cost it the rest of the answer either.
    for more in (False, True):
        label = "large answer" + (", next request already sent" if more else "")
        c = socket.socket()
        c.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 8192)
        c.setsockopt(socket.IPPROTO_TCP, socket.TCP_MAXSEG, 1460)
        c.settimeout(10)
        c.connect(("127.0.0.1", port))
        c.sendall(b"".join(request("POST", "/v1/recall", {"entity_id": "big", "query": "tea", "top_k": 30})))
        st, size, _ = head_of(c.recv(1460, socket.MSG_PEEK))
        assert st == 200 and size > 200_000, (st, size)
        begin_stop()
        if os.path.exists("/proc/net/tcp"):
            ends = f":{port:04X}", f":{c.getsockname()[1]:04X}"
            queued = [int(f[4].split(":")[0], 16) for f in map(str.split, open("/proc/net/tcp"))
                      if f[1].endswith(ends[0]) and f[2].endswith(ends[1])]
            assert queued and queued[0] + 65536 < size, (label, "not waiting inside nepd", queued, size)
        if more:
            c.sendall(request("GET", "/health")[0])
        raw, how = read_all(c, pause=0.0005)
        assert len(raw) == size, f"{label}: cut at {len(raw)} of {size} B, connection {how}"
        json.loads(head_of(raw)[2])
        c.close()
        print(f"    PASS: SIGTERM, {label}: {size} B arrived whole, exit 0 in {stopped(label):.2f}s")
        start()

    # Half of a save is in when SIGTERM arrives; the rest follows.
    head, body = request("POST", "/v1/ingest", {"entity_id": "e", "facts": [
        {"action": "ADD", "fact_text": "half sent"}]}, "Expect: 100-continue\r\n")
    with socket.create_connection(("127.0.0.1", port), timeout=10) as c:
        c.sendall(head)
        assert c.recv(100).startswith(b"HTTP/1.1 100 "), "no 100 Continue"
        c.sendall(body[:20])
        begin_stop()
        c.sendall(body[20:])
        raw, how = read_all(c)
    assert raw and head_of(raw)[0] == 202, (raw[:200], how)
    took = stopped("half-sent save")
    con = sqlite3.connect(db)
    assert con.execute("SELECT count(*) FROM memories WHERE fact_text = 'half sent'").fetchone()[0] == 1
    con.close()
    print(f"    PASS: SIGTERM, half-sent save: 202 and stored, exit 0 in {took:.2f}s")
finally:
    if srv and srv.poll() is None:
        srv.kill(); srv.wait()
    shutil.rmtree(root)
PY

#!/usr/bin/env bash
# Background WAL checkpoints (#51): run without a large WAL, follow tenant eviction, stop cleanly.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export NEPD_BIN="${NEPD_BIN:-${SCRIPT_DIR}/../build/nepd}"
[[ -x "${NEPD_BIN}" ]] || { echo "ERROR: nepd binary not found: ${NEPD_BIN}" >&2; exit 1; }

python3 -I - <<'PY'
import glob, http.client, json, os, shutil, signal, socket, sqlite3, subprocess, sys, tempfile, threading, time

BIN = os.environ["NEPD_BIN"]
root = os.path.realpath(tempfile.mkdtemp(prefix="nep-ckpt."))
env = {k: v for k, v in os.environ.items() if not k.startswith("NEP_")}
env["HOME"] = root

def free_port():
    s = socket.socket(); s.bind(("127.0.0.1", 0)); p = s.getsockname()[1]; s.close()
    return p

def req(port, method, path, body=None, timeout=60):
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
    c.request(method, path, body and json.dumps(body), {"Content-Type": "application/json"})
    r = c.getresponse(); data = r.read(); c.close()
    return r.status, data

def wait_health(port, proc):
    for _ in range(100):
        try:
            if req(port, "GET", "/health", timeout=2)[0] == 200: return
        except OSError:
            assert proc.poll() is None, f"nepd exited early with {proc.returncode}"
            time.sleep(0.05)
    raise AssertionError("nepd did not become healthy")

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
    port = free_port()
    data = root + "/data"; os.mkdir(data)
    srv = subprocess.Popen([BIN, "serve", "--data-dir", data, "--tenant-pool-size", "2",
                            "--listen", f"127.0.0.1:{port}"],
                           stdout=subprocess.DEVNULL, stderr=subprocess.STDOUT, env=env)
    wait_health(port, srv)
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
        # writer + checkpoint connection for each of 2 slots; readers are not used here
        assert len(mains) <= 4, mains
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

    # NEP #70: stopping on slow storage must exit 0 within the 5 s budget (never SIGALRM at 7 s)
    # and must lose no acknowledged save.
    if sys.platform == "linux":
        c_src = os.path.join(root, "slow_fsync.c")
        so_path = os.path.join(root, "slow_fsync.so")
        with open(c_src, "w") as f:
            f.write("""#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdlib.h>
#include <unistd.h>
static void slow_delay(void) {
  const char *f = getenv("SLOW_FILE"), *ms = getenv("SLOW_MS");
  if (f && ms && access(f, F_OK) == 0) usleep(1000 * atoi(ms));
}
int fdatasync(int fd) {
  static int (*real)(int);
  if (!real) real = dlsym(RTLD_NEXT, "fdatasync");
  slow_delay();
  return real(fd);
}
int fsync(int fd) {
  static int (*real)(int);
  if (!real) real = dlsym(RTLD_NEXT, "fsync");
  slow_delay();
  return real(fd);
}
""")
        subprocess.check_call(["cc", "-shared", "-fPIC", "-O2", "-o", so_path, c_src, "-ldl"])

        # 1) nepd serve --data-dir with 4 tenants and active concurrent writers during SIGTERM
        slow_data = os.path.join(root, "slow-data"); os.mkdir(slow_data)
        flag1 = os.path.join(root, "slow1.flag")
        port1 = free_port()
        env1 = dict(env, LD_PRELOAD=so_path, SLOW_MS="2500", SLOW_FILE=flag1)
        srv = subprocess.Popen([BIN, "serve", "--data-dir", slow_data, "--listen", f"127.0.0.1:{port1}"],
                               stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, env=env1)
        wait_health(port1, srv)
        acked = {f"t{i}": set() for i in range(4)}
        acked_lock = threading.Lock()
        def post_batch(p, tenant, tag, timeout=15):
            items = [{"action": "ADD", "fact_text": f"tenant {tenant} {tag} item {i} " + "alpha bravo charlie " * 20}
                     for i in range(10)]
            body = {"entity_id": "e", "facts": items}
            if tenant is not None:
                body["tenant_id"] = tenant
            return req(p, "POST", "/v1/ingest", body, timeout=timeout)

        for t in acked:
            st, body = post_batch(port1, t, "init"); assert st == 202, (st, body[:300])
            acked[t].update(json.loads(body)["memory_ids"])
        readers = []
        for t in acked:
            rcon = sqlite3.connect(os.path.join(slow_data, f"{t}.db"), isolation_level=None)
            rcon.execute("BEGIN"); rcon.execute("SELECT count(*) FROM memories").fetchone()
            readers.append(rcon)
        for b in range(1, 20):
            for t in acked:
                st, body = post_batch(port1, t, f"b{b}"); assert st == 202, (st, body[:300])
                acked[t].update(json.loads(body)["memory_ids"])

        stop_writers = threading.Event()
        def writer_loop(t):
            n = 0
            while not stop_writers.is_set():
                n += 1
                try:
                    st, body = post_batch(port1, t, f"live{n}", timeout=10)
                    if st == 202:
                        with acked_lock:
                            acked[t].update(json.loads(body)["memory_ids"])
                except OSError:
                    break
        wthreads = [threading.Thread(target=writer_loop, args=(t,), daemon=True) for t in acked]
        for wt in wthreads: wt.start()
        time.sleep(0.05)
        for rcon in readers:
            rcon.execute("COMMIT"); rcon.close()
        open(flag1, "w").close()
        time.sleep(0.15)
        t0 = time.monotonic()
        srv.send_signal(signal.SIGTERM)
        rc1 = srv.wait(timeout=15)
        dt1 = time.monotonic() - t0
        err1 = srv.stderr.read().decode(errors="replace")
        srv = None
        stop_writers.set()
        for wt in wthreads: wt.join(timeout=2)
        assert rc1 == 0, f"slow serve SIGTERM ended with rc={rc1} after {dt1:.2f}s: {err1[-500:]}"
        assert dt1 < 6.5, f"slow serve SIGTERM took {dt1:.2f}s (expected ~5 s, before 7 s SIGALRM)"
        total_ack = 0
        for t, ids in acked.items():
            con = sqlite3.connect(os.path.join(slow_data, f"{t}.db"))
            assert con.execute("PRAGMA integrity_check").fetchone()[0] == "ok", t
            got = {r[0] for r in con.execute("SELECT id FROM memories")}
            con.close()
            assert ids <= got, f"{t}: {len(ids - got)} acknowledged saves lost"
            total_ack += len(ids)
        print(f"    PASS: slow-storage serve --data-dir exits 0 in {dt1:.2f}s ({total_ack} acked, 0 lost)")

        # 2) nepd serve --db (idle at SIGTERM, slow fsync on final checkpoint)
        db2 = os.path.join(root, "slow-single.db")
        flag2 = os.path.join(root, "slow2.flag")
        port2 = free_port()
        env2 = dict(env, LD_PRELOAD=so_path, SLOW_MS="3500", SLOW_FILE=flag2)
        srv = subprocess.Popen([BIN, "serve", "--db", db2, "--listen", f"127.0.0.1:{port2}"],
                               stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, env=env2)
        wait_health(port2, srv)
        st, body = post_batch(port2, None, "seed"); assert st == 202, (st, body[:300])
        ack2 = set(json.loads(body)["memory_ids"])
        rcon = sqlite3.connect(db2, isolation_level=None)
        rcon.execute("BEGIN"); rcon.execute("SELECT count(*) FROM memories").fetchone()
        for b in range(1, 20):
            st, body = post_batch(port2, None, f"s{b}"); assert st == 202, (st, body[:300])
            ack2.update(json.loads(body)["memory_ids"])
        rcon.execute("COMMIT"); rcon.close()
        open(flag2, "w").close()
        time.sleep(0.15)
        t0 = time.monotonic()
        srv.send_signal(signal.SIGTERM)
        rc2 = srv.wait(timeout=15)
        dt2 = time.monotonic() - t0
        err2 = srv.stderr.read().decode(errors="replace")
        srv = None
        assert rc2 == 0, f"slow serve --db ended with rc={rc2} after {dt2:.2f}s: {err2[-500:]}"
        assert dt2 < 6.5, f"slow serve --db took {dt2:.2f}s (expected ~5 s, before 7 s SIGALRM)"
        con = sqlite3.connect(db2)
        assert con.execute("PRAGMA integrity_check").fetchone()[0] == "ok"
        got2 = {r[0] for r in con.execute("SELECT id FROM memories")}
        con.close()
        assert ack2 <= got2, f"slow serve --db lost {len(ack2 - got2)} acknowledged saves"
        print(f"    PASS: slow-storage serve --db exits 0 in {dt2:.2f}s ({len(ack2)} acked, 0 lost)")

        # 3) nepd mcp --db (EOF on slow storage)
        db3 = os.path.join(root, "slow-mcp.db")
        flag3 = os.path.join(root, "slow3.flag")
        env3 = dict(env, LD_PRELOAD=so_path, SLOW_MS="4000", SLOW_FILE=flag3)
        srv = subprocess.Popen([BIN, "mcp", "--db", db3], stdin=subprocess.PIPE,
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env3)
        ack3 = set()
        def mcp_save(i):
            msg = json.dumps({"jsonrpc": "2.0", "id": i, "method": "tools/call",
                              "params": {"name": "memory_save", "arguments": {
                                  "entity_id": "e",
                                  "content": f"slow mcp note {i} " + "delta echo foxtrot " * 40}}})
            srv.stdin.write((msg + "\n").encode()); srv.stdin.flush()
            resp = json.loads(srv.stdout.readline())
            assert not resp["result"].get("isError", False), resp
            ack3.update(json.loads(resp["result"]["content"][0]["text"])["memory_ids"])
        mcp_save(1)
        rcon = sqlite3.connect(db3, isolation_level=None)
        rcon.execute("BEGIN"); rcon.execute("SELECT count(*) FROM memories").fetchone()
        for i in range(2, 40):
            mcp_save(i)
        rcon.execute("COMMIT"); rcon.close()
        open(flag3, "w").close()
        time.sleep(0.15)
        t0 = time.monotonic()
        srv.stdin.close()
        rc3 = srv.wait(timeout=15)
        dt3 = time.monotonic() - t0
        err3 = srv.stderr.read().decode(errors="replace")
        srv = None
        assert rc3 == 0, f"slow mcp EOF ended with rc={rc3} after {dt3:.2f}s: {err3[-500:]}"
        assert dt3 < 6.5, f"slow mcp EOF took {dt3:.2f}s (expected ~5 s, before 7 s SIGALRM)"
        con = sqlite3.connect(db3)
        assert con.execute("PRAGMA integrity_check").fetchone()[0] == "ok"
        got3 = {r[0] for r in con.execute("SELECT id FROM memories")}
        con.close()
        assert ack3 <= got3, f"slow mcp EOF lost {len(ack3 - got3)} acknowledged saves"
        print(f"    PASS: slow-storage mcp --db exits 0 in {dt3:.2f}s ({len(ack3)} acked, 0 lost)")

        # 4) more tenants than pool slots: a and b are evicted from the writer pool but still open in the
        # reader pool, so closing their readers runs their final checkpoint on the main thread
        ev_data = os.path.join(root, "slow-evict"); os.mkdir(ev_data)
        flag4 = os.path.join(root, "slow4.flag")
        port4 = free_port()
        env4 = dict(env, LD_PRELOAD=so_path, SLOW_MS="2500", SLOW_FILE=flag4)
        srv = subprocess.Popen([BIN, "serve", "--data-dir", ev_data, "--tenant-pool-size", "2",
                                "--listen", f"127.0.0.1:{port4}"],
                               stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, env=env4)
        wait_health(port4, srv)
        ack4 = {t: set() for t in "abcd"}
        def save4(t, tag):
            st, body = post_batch(port4, t, tag); assert st == 202, (st, body[:300])
            ack4[t].update(json.loads(body)["memory_ids"])
        for t in "ab":
            save4(t, "init")
            st, body = req(port4, "POST", "/v1/recall",
                           {"tenant_id": t, "entity_id": "e", "query": "alpha bravo", "limit": 3})
            assert st == 200, (st, body[:300])
        time.sleep(0.4)
        for n in range(5):
            for t in "ab":
                save4(t, f"w{n}")
        for t in "cd":
            save4(t, "evict")
        # idle while storage is still fast; it turns slow only at the stop
        time.sleep(1.0)
        open(flag4, "w").close()
        t0 = time.monotonic()
        srv.send_signal(signal.SIGTERM)
        rc4 = srv.wait(timeout=30)
        dt4 = time.monotonic() - t0
        err4 = srv.stderr.read().decode(errors="replace")
        srv = None
        assert rc4 == 0, f"slow serve with evicted tenants ended with rc={rc4} after {dt4:.2f}s: {err4[-500:]}"
        assert dt4 < 6.5, f"slow serve with evicted tenants took {dt4:.2f}s (expected ~5 s, before 7 s SIGALRM)"
        total4 = 0
        for t, ids in ack4.items():
            con = sqlite3.connect(os.path.join(ev_data, f"{t}.db"))
            assert con.execute("PRAGMA integrity_check").fetchone()[0] == "ok", t
            got = {r[0] for r in con.execute("SELECT id FROM memories")}
            con.close()
            assert ids <= got, f"{t}: {len(ids - got)} acknowledged saves lost"
            total4 += len(ids)
        print(f"    PASS: slow-storage serve with evicted tenants exits 0 in {dt4:.2f}s ({total4} acked, 0 lost)")
finally:
    if srv:
        srv.kill(); srv.wait()
    shutil.rmtree(root)
PY

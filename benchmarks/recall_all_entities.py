#!/usr/bin/env python3
"""Latency of recall with entity_id "*" versus one entity, on a synthetic store.

Usage: recall_all_entities.py <nepd binary> [--baseline <older nepd binary>]
Standard library only. Uses a temporary database and a local port.
"""
import argparse, http.client, json, math, os, random, socket, subprocess, tempfile, time

ap = argparse.ArgumentParser()
ap.add_argument("nepd")
ap.add_argument("--baseline", help="binary without \"*\" support, measured on single entities only")
ap.add_argument("--records", type=int, default=3400)
ap.add_argument("--entities", type=int, default=300)
ap.add_argument("--dim", type=int, default=768)
ap.add_argument("--requests", type=int, default=500)
ap.add_argument("--codec", default="f32", choices=["f32", "sq8"], help="vector BLOB codec")
ap.add_argument("--fast-scan", type=int, default=0, help="--sq8-fast-scan-threshold")
args = ap.parse_args()

rng = random.Random(28)
words = ["word%03d" % i for i in range(900)]
weights = [1.0 / (i + 1) for i in range(len(words))]   # Zipf-like: a few very common terms

def text():
    return " ".join(rng.choices(words, weights, k=rng.randint(8, 30)))

def vec():
    v = [rng.gauss(0, 1) for _ in range(args.dim)]
    n = math.sqrt(sum(x * x for x in v))
    return [round(x / n, 5) for x in v]

# one big entity (a project log), the rest spread over the others
big = args.records // 6
owners = ["ent000"] * big + ["ent%03d" % (1 + i % (args.entities - 1)) for i in range(args.records - big)]
rng.shuffle(owners)
facts = [(e, text(), vec()) for e in owners]
queries = [(" ".join(rng.choices(words, weights, k=4)), vec()) for _ in range(args.requests)]

def free_port():
    s = socket.socket(); s.bind(("127.0.0.1", 0)); p = s.getsockname()[1]; s.close(); return p

class Server:
    def __init__(self, binary, db):
        self.port = free_port()
        env = {k: v for k, v in os.environ.items() if not k.startswith("NEP_")}
        self.p = subprocess.Popen([binary, "serve", "--db", db, "--listen", "127.0.0.1:%d" % self.port,
                                   "--embed-codec", args.codec, "--sq8-fast-scan-threshold", str(args.fast_scan)],
                                  env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        end = time.time() + 5
        while True:
            try:
                self.c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=30)
                self.c.request("GET", "/health"); self.c.getresponse().read()
                return
            except OSError:
                if time.time() > end:
                    raise
                time.sleep(0.05)

    def post(self, path, body):
        self.c.request("POST", path, json.dumps(body).encode(), {"Content-Type": "application/json"})
        r = self.c.getresponse(); raw = r.read()
        assert r.status in (200, 202), (r.status, raw)
        return json.loads(raw)

    def stop(self):
        self.c.close(); self.p.terminate(); self.p.wait(timeout=10)

def measure(srv, entity_of, hybrid):
    for i, (q, v) in enumerate(queries[:50]):          # warm-up
        srv.post("/v1/recall", {"entity_id": entity_of(i), "query": q, **({"query_embedding": v} if hybrid else {})})
    ms, hits = [], 0
    for i, (q, v) in enumerate(queries):
        body = {"entity_id": entity_of(i), "query": q, "top_k": 8}
        if hybrid:
            body["query_embedding"] = v
        t = time.perf_counter()
        res = srv.post("/v1/recall", body)
        ms.append((time.perf_counter() - t) * 1000)
        hits += len(res["hits"])
    ms.sort()
    return ms[len(ms) // 2], ms[int(len(ms) * 0.95) - 1], hits / len(ms)

with tempfile.TemporaryDirectory() as tmp:
    db = os.path.join(tmp, "bench.db")
    srv = Server(args.nepd, db)
    for e, t, v in facts:
        srv.post("/v1/ingest", {"entity_id": e, "session_id": "bench",
                                "facts": [{"action": "ADD", "fact_text": t, "tier": "episodic", "embedding": v}]})
    srv.stop()

    small = lambda i: "ent%03d" % (1 + i % (args.entities - 1))
    cases = [('all entities ("*")', args.nepd, lambda i: "*"),
             ("one entity (%d records)" % (args.records - big and round((args.records - big) / (args.entities - 1))), args.nepd, small),
             ("one entity (%d records)" % big, args.nepd, lambda i: "ent000")]
    if args.baseline:
        cases += [(n + ", baseline", args.baseline, f) for n, _, f in cases[1:]]
    print("records=%d entities=%d dim=%d requests=%d codec=%s fast_scan=%d" % (args.records, args.entities, args.dim,
                                                                          args.requests, args.codec, args.fast_scan))
    print("| Retrieval | Scope | p50 ms | p95 ms | hits/request |")
    print("|---|---|---|---|---|")
    for hybrid in (False, True):
        for name, binary, ent in cases:
            srv = Server(binary, db)
            p50, p95, h = measure(srv, ent, hybrid)
            srv.stop()
            print("| %s | %s | %.2f | %.2f | %.1f |" % ("FTS5 + vector" if hybrid else "FTS5 only", name, p50, p95, h), flush=True)

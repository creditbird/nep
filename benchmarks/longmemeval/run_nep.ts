// Drives a real nepd process over HTTP. One tenant database per question, so BM25 statistics never mix.
import { Database } from "bun:sqlite";
import { mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { DIM, EMBED_CHARS, HERE, OUT, decode, loadQuestion, questionIds, score, sha, summarize, type Row } from "./lib";

const CONFIGS = {
  "nep-fts5": { codec: "f32", vectors: "none" },
  "nep-hybrid-f32": { codec: "f32", vectors: "all" },
  "nep-hybrid-sq8": { codec: "sq8", vectors: "all" },
  // Same data, Sq8 fast-scan forced on (threshold 1); every other config runs with it off (threshold 0).
  "nep-hybrid-sq8-fast-scan": { codec: "sq8", vectors: "all", fastScan: 1 },
  "nep-hybrid-f32-first-chunk": { codec: "f32", vectors: "first" },
} as const;

const name = process.argv[2] as keyof typeof CONFIGS;
const cfg = CONFIGS[name];
if (!cfg) throw new Error(`unknown config ${name}; one of ${Object.keys(CONFIGS)}`);

const bin = resolve(process.env.NEPD_BIN || join(HERE, "../../build/nepd"));
const port = Number(process.env.NEP_BENCH_PORT || 18787);
const base = `http://127.0.0.1:${port}`;

// Local OpenAI-compatible embedder that replays the cached vectors, so nepd embeds and encodes (--embed-codec)
// exactly as in production and every engine sees identical vectors.
const vectors = new Map<string, number[]>();
const zero = Array(DIM).fill(0);
let unknownInputs = 0;
const embedder = Bun.serve({
  port: port + 1,
  hostname: "127.0.0.1",
  async fetch(req) {
    const { input } = (await req.json()) as { input: string | string[] };
    const data = [input].flat().map((text, index) => {
      const v = vectors.get(sha(text.slice(0, EMBED_CHARS)));
      if (!v) unknownInputs++;
      return { object: "embedding", index, embedding: v ?? zero };
    });
    return Response.json({ object: "list", data });
  },
});
const dir = mkdtempSync(join(tmpdir(), "nep-lme-"));
const server = Bun.spawn([bin, "serve", "--data-dir", dir, "--listen", `127.0.0.1:${port}`, "--embed-codec", cfg.codec, "--sq8-fast-scan-threshold", String("fastScan" in cfg ? cfg.fastScan : 0), ...(cfg.vectors === "none" ? [] : ["--embed-provider", "openai", "--embed-url", `http://127.0.0.1:${port + 1}/v1/embeddings`, "--embed-model", "all-MiniLM-L6-v2"])], { stdout: "ignore", stderr: "ignore" });

async function post(path: string, tenant: string, body: unknown): Promise<{ status: number; json: any }> {
  const res = await fetch(base + path, { method: "POST", headers: { "Content-Type": "application/json", "X-Tenant-Id": tenant }, body: JSON.stringify(body) });
  const text = await res.text();
  return { status: res.status, json: res.ok ? JSON.parse(text) : text };
}
const peakRssKb = () => Number(readFileSync(`/proc/${server.pid}/status`, "utf8").match(/VmHWM:\s+(\d+)/)?.[1] ?? 0);

/** Embeddings are written asynchronously; returns how many rows never got one. */
async function waitForEmbeddings(tenant: string): Promise<number> {
  const db = new Database(join(dir, `${tenant}.db`), { readonly: true });
  const missing = db.query("SELECT count(*) AS n FROM memories WHERE embedding IS NULL");
  try {
    let last = Infinity;
    for (let idle = 0; ; ) {
      const n = (missing.get() as { n: number }).n;
      if (n === 0 || idle > 500) return n;
      idle = n < last ? 0 : idle + 1;
      last = n;
      await Bun.sleep(10);
    }
  } finally {
    db.close();
  }
}

try {
  for (let i = 0; ; i++) {
    if (await fetch(`${base}/health`).then((r) => r.ok, () => false)) break;
    if (i > 100) throw new Error("nepd did not start");
    await Bun.sleep(50);
  }
  const rows: Row[] = [];
  const rejected: Record<string, number> = {};
  let ingestMs = 0;
  let stored = 0;
  let rejectedTotal = 0;
  let rejectedGoldChunks = 0;
  let rejectedGoldSessionsPartial = 0;
  let rejectedGoldSessionsAll = 0;
  const rejectedGoldQuestions = new Set<string>();
  const rejectedGoldDetails: { question_id: string; session_id: string; rejected_chunks: number; total_chunks: number }[] = [];
  let hitsMin = Infinity;
  let unembedded = 0;
  let vectorHits = 0;
  for (const qid of questionIds()) {
    const q = loadQuestion(qid);
    const goldSet = new Set(q.gold);
    const owner = new Map<number, string>();
    vectors.clear();
    for (const s of q.sessions) {
      for (let i = 0; i < s.chunks.length; i++) {
        const key = sha(s.chunks[i].slice(0, EMBED_CHARS));
        if (cfg.vectors === "all" || i === 0) vectors.set(key, Array.from(decode(s.vecs[i])));
        else if (!vectors.has(key)) vectors.set(key, zero);
      }
    }
    vectors.set(sha(q.question.slice(0, EMBED_CHARS)), Array.from(decode(q.qvec)));
    const t0 = performance.now();
    for (const s of q.sessions) {
      const isGold = goldSet.has(s.id);
      let sessRejected = 0;
      for (let i = 0; i < s.chunks.length; i++) {
        const fact: Record<string, unknown> = { action: "ADD", fact_text: s.chunks[i], tier: "episodic" };
        const r = await post("/v1/ingest", q.id, { entity_id: "bench", session_id: s.id, facts: [fact] });
        if (r.status >= 300) {
          const why = `${r.status} ${String(r.json).slice(0, 120)}`;
          rejected[why] = (rejected[why] || 0) + 1;
          rejectedTotal++;
          sessRejected++;
          if (isGold) {
            rejectedGoldChunks++;
            rejectedGoldQuestions.add(q.id);
          }
          continue;
        }
        for (const id of r.json.memory_ids) owner.set(id, s.id);
        stored++;
      }
      if (isGold && sessRejected > 0) {
        if (sessRejected === s.chunks.length) rejectedGoldSessionsAll++;
        else rejectedGoldSessionsPartial++;
        rejectedGoldDetails.push({ question_id: q.id, session_id: s.id, rejected_chunks: sessRejected, total_chunks: s.chunks.length });
      }
    }
    if (cfg.vectors !== "none") unembedded += await waitForEmbeddings(q.id);
    ingestMs += performance.now() - t0;
    const body: Record<string, unknown> = { entity_id: "bench", query: q.question, top_k: 100 };
    const t1 = performance.now();
    const r = await post("/v1/recall", q.id, body);
    const ms = performance.now() - t1;
    if (r.status !== 200) throw new Error(`recall ${q.id}: ${r.status} ${r.json}`);
    hitsMin = Math.min(hitsMin, r.json.hits.length);
    if (r.json.hits.some((h: any) => h.vec_rank > 0)) vectorHits++;
    const ranked = [...new Set<string>(r.json.hits.map((h: any) => owner.get(h.id)!))];
    rows.push(score(q, ranked, ms));
  }
  const peak = peakRssKb();
  server.kill("SIGTERM");
  await server.exited;
  const tags = new Set<string>();
  for (const f of readdirSync(dir).filter((f) => f.endsWith(".db"))) {
    const db = new Database(join(dir, f));
    for (const row of db.query("SELECT DISTINCT hex(substr(embedding,1,1)) AS t FROM memories").all() as { t: string }[]) tags.add(row.t);
    db.run("PRAGMA wal_checkpoint(TRUNCATE)");
    db.close();
  }
  const dbBytes = readdirSync(dir).filter((f) => /\.db(-wal)?$/.test(f)).reduce((a, f) => a + statSync(join(dir, f)).size, 0);
  const result = {
    config: name,
    ...summarize(rows),
    peak_rss_mb: peak / 1024,
    db_mb: dbBytes / 1048576,
    ingest_s: ingestMs / 1000,
    total_chunks: stored + rejectedTotal,
    stored_chunks: stored,
    rejected,
    rejected_total: rejectedTotal,
    rejected_gold_chunks: rejectedGoldChunks,
    rejected_gold_questions: rejectedGoldQuestions.size,
    rejected_gold_sessions_partial: rejectedGoldSessionsPartial,
    rejected_gold_sessions_all: rejectedGoldSessionsAll,
    min_hits: hitsMin,
    unembedded,
    unknown_inputs: unknownInputs,
    queries_with_vector_hits: vectorHits,
    blob_tags: [...tags],
  };
  mkdirSync(OUT, { recursive: true });
  writeFileSync(join(OUT, `${name}.json`), JSON.stringify({ ...result, rejected_gold_details: rejectedGoldDetails, rows }, null, 1));
  const { byType, ...head } = result;
  console.log(JSON.stringify(head));
} finally {
  server.kill("SIGKILL");
  embedder.stop(true);
  rmSync(dir, { recursive: true, force: true });
}

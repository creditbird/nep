// Baseline: agentmemory's own SearchIndex / VectorIndex / HybridSearch fed the same sessions and vectors.
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { EMBED_CHARS, OUT, decode, loadQuestion, questionIds, score, sha, summarize, type Row } from "./lib";

const mode = process.argv[2] === "bm25" ? "bm25" : "hybrid";
const src = process.env.AGENTMEMORY_DIR;
if (!src) throw new Error("set AGENTMEMORY_DIR to an agentmemory source checkout");
const load = (m: string) => import(join(resolve(src), "src/state", m));
const { SearchIndex } = await load("search-index.ts");
const { VectorIndex } = await load("vector-index.ts");
const { HybridSearch } = await load("hybrid-search.ts");
const version = JSON.parse(readFileSync(join(src, "package.json"), "utf8")).version;

// Builds the same per-question indexes for both passes, so the size pass serializes what the timed pass searched.
function build(qid: string) {
  const q = loadQuestion(qid);
  const vectors = new Map<string, Float32Array>([[sha(q.question), decode(q.qvec)]]);
  const embed = async (t: string) => vectors.get(sha(t))!;
  const provider = { name: "cached-minilm", dimensions: 384, embed, embedBatch: (ts: string[]) => Promise.all(ts.map(embed)) };
  const bm25 = new SearchIndex();
  const vector = mode === "hybrid" ? new VectorIndex() : null;
  const store = new Map<string, unknown>();
  const kv = { get: async (s: string, k: string) => store.get(`${s}\0${k}`) ?? null, set: async () => {}, list: async () => [] };
  const t0 = performance.now();
  for (const s of q.sessions) {
    const obs = { id: `obs_${s.id}`, sessionId: s.id, timestamp: new Date().toISOString(), type: "conversation", title: s.text.slice(0, 80), facts: [], narrative: s.text, concepts: [], files: [], importance: 5 };
    bm25.add(obs);
    vector?.add(obs.id, s.id, decode(s.vecs[0]));
    store.set(`mem:obs:${s.id}\0${obs.id}`, obs);
  }
  return { q, bm25, vector, store, kv, provider, ingestMs: performance.now() - t0 };
}

const rows: Row[] = [];
let ingestMs = 0;
for (const qid of questionIds()) {
  const built = build(qid);
  const { q, bm25, vector, kv, provider } = built;
  ingestMs += built.ingestMs;
  const hybrid = vector ? new HybridSearch(bm25, vector, provider, kv, 0.4, 0.6, 0.0, false) : null;
  const t1 = performance.now();
  const found: any[] = hybrid ? await hybrid.search(q.question, 20) : bm25.search(q.question, 20);
  const ms = performance.now() - t1;
  const ranked = found.map((r) => String(r.observation?.id ?? r.obsId).replace(/^obs_/, ""));
  rows.push(score(q, ranked, ms));
}

// Peak RSS is read here, before anything is serialized: nepd's RSS does not include a size measurement either.
const peak = Number(readFileSync("/proc/self/status", "utf8").match(/VmHWM:\s+(\d+)/)?.[1] ?? 0);

// In-memory engine: "DB size" is what it would persist (both indexes serialized + observations).
// Measured in a second pass because serializing raises the process's peak RSS.
let indexBytes = 0;
for (const qid of questionIds()) {
  const { bm25, vector, store } = build(qid);
  indexBytes += Buffer.byteLength(JSON.stringify([...store.values()]));
  for (const index of [bm25, vector]) {
    if (!index) continue;
    const data = index.serialize();
    indexBytes += Buffer.byteLength(typeof data === "string" ? data : JSON.stringify(data));
  }
}

const name = `agentmemory-${mode}`;
const result = { config: name, version, ...summarize(rows), peak_rss_mb: peak / 1024, db_mb: indexBytes / 1048576, ingest_s: ingestMs / 1000, embed_chars: EMBED_CHARS };
mkdirSync(OUT, { recursive: true });
writeFileSync(join(OUT, `${name}.json`), JSON.stringify({ ...result, rows }, null, 1));
const { byType, ...head } = result;
console.log(JSON.stringify(head));

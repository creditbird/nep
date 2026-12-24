// Downloads LongMemEval-S, chunks sessions and embeds them once (cache keyed by SHA-256 of the input text).
import { appendFileSync, createReadStream, createWriteStream, existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { finished } from "node:stream/promises";
import { env, pipeline } from "@xenova/transformers";
import { DATA, EMBED_CHARS, PREPARED, chunk, sha, type Question } from "./lib";

const URL_ = "https://huggingface.co/datasets/xiaowu0162/longmemeval-cleaned/resolve/main/longmemeval_s_cleaned.json";
const SHA256 = "d6f21ea9d60a0d56f34a05b609c79c88a451d2ae03597821ea3d5a9678c3a442";
const FILE = join(DATA, "longmemeval_s_cleaned.json");
const CACHE = join(DATA, "embeddings.tsv");

// Fails the run (non-zero exit) when the server sends nothing for a minute, instead of hanging forever.
async function download(url: string, dest: string) {
  const abort = new AbortController();
  let idle = setTimeout(() => abort.abort(new Error("download stalled for 60 s")), 60_000);
  const res = await fetch(url, { signal: abort.signal });
  if (!res.ok || !res.body) throw new Error(`download failed: ${res.status}`);
  const file = createWriteStream(`${dest}.part`);
  let bytes = 0;
  let logged = 0;
  for await (const part of res.body) {
    idle.refresh();
    bytes += part.length;
    if (!file.write(part)) await new Promise((ok) => file.once("drain", ok));
    if (bytes - logged >= 25e6) { logged = bytes; console.log(`downloaded ${(bytes / 1e6).toFixed(0)} MB`); }
  }
  clearTimeout(idle);
  file.end();
  await finished(file);
  renameSync(`${dest}.part`, dest);
}

mkdirSync(PREPARED, { recursive: true });
if (!existsSync(FILE)) await download(URL_, FILE);
const raw: any[] = JSON.parse(readFileSync(FILE, "utf8"));
const digest = sha(readFileSync(FILE, "utf8"));
console.log(`dataset sha256 ${digest}`);
if (digest !== SHA256) throw new Error(`dataset sha256 mismatch, expected ${SHA256}; delete ${FILE} and rerun`);

const cache = new Map<string, string>();
if (existsSync(CACHE)) {
  for await (const line of createInterface({ input: createReadStream(CACHE) })) {
    const [k, v] = line.split("\t");
    if (v?.length === 2048) cache.set(k, v);
  }
}

env.cacheDir = join(DATA, "models");
const extractor = await pipeline("feature-extraction", "Xenova/all-MiniLM-L6-v2");
// `bun prepare.ts --fetch-only` does all the network work (dataset + model), so it can run outside a job queue.
if (process.argv.includes("--fetch-only")) process.exit(0);
let computed = 0;
async function embed(text: string): Promise<string> {
  const key = sha(text);
  const hit = cache.get(key);
  if (hit) return hit;
  const out = await extractor(text, { pooling: "mean", normalize: true });
  const f = out.data as Float32Array;
  const b64 = Buffer.from(f.buffer, f.byteOffset, f.byteLength).toString("base64");
  cache.set(key, b64);
  appendFileSync(CACHE, `${key}\t${b64}\n`);
  if (++computed % 2000 === 0) console.log(`embedded ${computed}`);
  return b64;
}

const ids: string[] = [];
let sessions = 0;
let chunks = 0;
const limit = Number(process.env.LIMIT || 0);
for (const e of raw) {
  if (limit && ids.length >= limit) break;
  if (e.question_id.endsWith("_abs")) continue;
  const q: Question = { id: e.question_id, type: e.question_type, question: e.question, gold: e.answer_session_ids, qvec: await embed(e.question), sessions: [] };
  for (let i = 0; i < e.haystack_sessions.length; i++) {
    const text = e.haystack_sessions[i].map((t: any) => `${t.role}: ${t.content}`).join("\n");
    const parts = chunk(text);
    const vecs: string[] = [];
    for (const p of parts) vecs.push(await embed(p.slice(0, EMBED_CHARS)));
    q.sessions.push({ id: e.haystack_session_ids[i], text, chunks: parts, vecs });
    sessions++;
    chunks += parts.length;
  }
  writeFileSync(join(PREPARED, `${q.id}.json`), JSON.stringify(q));
  ids.push(q.id);
}
writeFileSync(join(PREPARED, "index.json"), JSON.stringify(ids));
console.log(`questions ${ids.length}, sessions ${sessions}, chunks ${chunks}, newly embedded ${computed}`);

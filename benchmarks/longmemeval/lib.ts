import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { join } from "node:path";

export const HERE = import.meta.dir;
export const DATA = join(HERE, "data");
export const PREPARED = join(DATA, "prepared");
export const OUT = join(HERE, "out");

/** NEP returns at most 7,900 bytes of fact_text per hit; chunks stay below that. */
export const CHUNK_BYTES = 7800;
/** Characters of each document handed to the embedder (the model truncates at 256 tokens). */
export const EMBED_CHARS = 512;
export const DIM = 384;

export interface Session { id: string; text: string; chunks: string[]; vecs: string[] }
export interface Question { id: string; type: string; question: string; gold: string[]; qvec: string; sessions: Session[] }

export const sha = (s: string) => createHash("sha256").update(s).digest("hex");

export function chunk(text: string): string[] {
  const out: string[] = [];
  let cur = "";
  let bytes = 0;
  for (const line of text.split(/(?<=\n)/)) {
    for (const piece of Buffer.byteLength(line) > CHUNK_BYTES ? splitLong(line) : [line]) {
      const n = Buffer.byteLength(piece);
      if (bytes + n > CHUNK_BYTES && cur) { out.push(cur); cur = ""; bytes = 0; }
      cur += piece;
      bytes += n;
    }
  }
  if (cur) out.push(cur);
  return out;
}

function splitLong(line: string): string[] {
  const out: string[] = [];
  let cur = "";
  let bytes = 0;
  for (const word of line.split(/(?<= )/)) {
    for (const part of Buffer.byteLength(word) > CHUNK_BYTES ? word.match(/[\s\S]{1,1900}/gu)! : [word]) {
      const n = Buffer.byteLength(part);
      if (bytes + n > CHUNK_BYTES && cur) { out.push(cur); cur = ""; bytes = 0; }
      cur += part;
      bytes += n;
    }
  }
  if (cur) out.push(cur);
  return out;
}

export const decode = (b64: string) => {
  const b = Buffer.from(b64, "base64");
  return new Float32Array(b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength));
};

export const questionIds = (): string[] => {
  const ids: string[] = JSON.parse(readFileSync(join(PREPARED, "index.json"), "utf8"));
  const limit = Number(process.env.LIMIT || 0);
  return limit > 0 ? ids.slice(0, limit) : ids;
};
export const loadQuestion = (id: string): Question => JSON.parse(readFileSync(join(PREPARED, `${id}.json`), "utf8"));

export interface Row { id: string; type: string; r5: number; r10: number; r20: number; ndcg10: number; mrr: number; ms: number }

export function score(q: Question, ranked: string[], ms: number): Row {
  const gold = new Set(q.gold);
  const top = ranked.slice(0, 20);
  const any = (k: number) => (top.slice(0, k).some((s) => gold.has(s)) ? 1 : 0);
  let dcg = 0;
  top.slice(0, 10).forEach((s, i) => { if (gold.has(s)) dcg += 1 / Math.log2(i + 2); });
  let ideal = 0;
  for (let i = 0; i < Math.min(10, gold.size); i++) ideal += 1 / Math.log2(i + 2);
  const first = top.findIndex((s) => gold.has(s));
  return { id: q.id, type: q.type, r5: any(5), r10: any(10), r20: any(20), ndcg10: ideal ? dcg / ideal : 0, mrr: first < 0 ? 0 : 1 / (first + 1), ms };
}

export function summarize(rows: Row[]) {
  const mean = (f: (r: Row) => number, rs = rows) => rs.reduce((a, r) => a + f(r), 0) / rs.length;
  const lat = rows.map((r) => r.ms).sort((a, b) => a - b);
  const pct = (p: number) => lat[Math.min(lat.length - 1, Math.ceil((p / 100) * lat.length) - 1)];
  const metrics = (rs: Row[]) => ({
    n: rs.length, r5: mean((r) => r.r5, rs), r10: mean((r) => r.r10, rs), r20: mean((r) => r.r20, rs),
    ndcg10: mean((r) => r.ndcg10, rs), mrr: mean((r) => r.mrr, rs),
  });
  const types = [...new Set(rows.map((r) => r.type))].sort();
  return { ...metrics(rows), p50_ms: pct(50), p95_ms: pct(95), byType: Object.fromEntries(types.map((t) => [t, metrics(rows.filter((r) => r.type === t))])) };
}

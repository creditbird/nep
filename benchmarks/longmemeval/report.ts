// Renders out/*.json into the Markdown tables used by ../LONGMEMEVAL.md.
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { OUT, questionIds } from "./lib";

const names = ["nep-fts5", "nep-hybrid-f32", "nep-hybrid-sq8", "nep-hybrid-sq8-fast-scan", "nep-hybrid-f32-first-chunk", "agentmemory-bm25", "agentmemory-hybrid"];
// Skip results left over from a run with a different question count (e.g. a full run before LIMIT=5).
const n = questionIds().length;
const found = names.filter((n) => existsSync(join(OUT, `${n}.json`))).map((n) => JSON.parse(readFileSync(join(OUT, `${n}.json`), "utf8")));
const all = found.filter((a) => a.n === n);
for (const a of found) if (a.n !== n) console.error(`skipping ${a.config}: n=${a.n}, this run has n=${n}`);
if (!all.length) throw new Error(`no results with n=${n} in ${OUT}`);
const pc = (x: number) => (x * 100).toFixed(1);
const table = (head: string[], body: string[][]) => [head, head.map(() => "---"), ...body].map((r) => `| ${r.join(" | ")} |`).join("\n");
const md = [
  table(["Config", "n", "R@5", "R@10", "R@20", "NDCG@10", "MRR"], all.map((a) => [a.config, String(a.n), pc(a.r5), pc(a.r10), pc(a.r20), pc(a.ndcg10), pc(a.mrr)])),
  table(["Config", "p50 ms", "p95 ms", "Peak RSS MB", "DB / index MB", "Ingest s"], all.map((a) => [a.config, a.p50_ms.toFixed(2), a.p95_ms.toFixed(2), a.peak_rss_mb.toFixed(1), a.db_mb.toFixed(1), a.ingest_s.toFixed(1)])),
  ...["r5", "r10", "r20", "ndcg10", "mrr"].map((m) => `### ${{ r5: "recall_any@5", r10: "recall_any@10", r20: "recall_any@20", ndcg10: "NDCG@10", mrr: "MRR" }[m]} by question type\n\n` +
    table(["Question type", "n", ...all.map((a) => a.config)], Object.keys(all[0].byType).map((t) => [t, String(all[0].byType[t].n), ...all.map((a) => pc(a.byType[t][m]))]))),
].join("\n\n");
writeFileSync(join(OUT, "tables.md"), md + "\n");
console.log(md);

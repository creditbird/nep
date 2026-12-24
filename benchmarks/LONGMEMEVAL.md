# LongMemEval-S Retrieval Benchmark

Reproducible, zero-API-cost local retrieval benchmark of `nepd` on **LongMemEval-S** (ICLR 2025, [`xiaowu0162/longmemeval-cleaned`](https://huggingface.co/datasets/xiaowu0162/longmemeval-cleaned)), alongside an in-process baseline from `@agentmemory/agentmemory` (`v0.9.16`) fed the exact same sessions and embedding vectors.

> **Important disclaimer — Retrieval Recall vs. End-to-End LLM QA Accuracy:**
> This benchmark measures **session-level retrieval quality** (`recall_any@K`, `NDCG@10`, `MRR`) — whether the retrieval engine surfaces the gold answer session(s) in its top-`K` results without any LLM calls. It does **not** run a downstream LLM reader/generator or LLM-as-a-judge QA scorer, and it does **not** evaluate abstention on the 30 `_abs` questions. Retrieval recall is an upper-bound prerequisite for end-to-end LongMemEval QA accuracy, not a direct equivalent.

---

## Summary Results (`n = 470`)

### Retrieval Quality

| Config | n | R@5 (%) | R@10 (%) | R@20 (%) | NDCG@10 (%) | MRR (%) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| `nep-fts5` (0 embedder, 0 LLM) | 470 | 94.9 | 98.5 | 99.4 | 88.7 | 89.9 |
| `nep-hybrid-f32` (all chunks) | 470 | **97.2** | **98.7** | **99.6** | **90.2** | **90.7** |
| `nep-hybrid-sq8` (all chunks, scalar, default) | 470 | **97.2** | **98.7** | **99.6** | **90.2** | 90.6 |
| `nep-hybrid-sq8-fast-scan` (all chunks, fast-scan forced) | 470 | **97.2** | **98.7** | **99.6** | **90.2** | **90.7** |
| `nep-hybrid-f32-first-chunk` (chunk 0 only, fair vs. agentmemory) | 470 | 96.6 | 97.9 | **99.6** | 88.5 | 89.7 |
| `agentmemory-bm25` (`v0.9.16`) | 470 | 88.3 | 95.1 | 98.5 | 74.1 | 72.5 |
| `agentmemory-hybrid` (`v0.9.16`) | 470 | 95.3 | 98.5 | 99.4 | 88.1 | 88.2 |

NEP rows are the median of 5 runs. R@5/R@10/R@20 were identical in all runs; NDCG@10 and MRR of the all-chunk hybrid configs moved by at most `0.22 pp` between runs (`nep-hybrid-sq8` MRR `90.57`–`90.79`).

### System Telemetry

All rows: median of 5 runs. NEP rows use one binary, with the p50 / p95 range across runs in brackets. The machine was shared with other builds (1-minute load average about `2.5`–`11`), so compare latencies only with their ranges in mind. The `agentmemory` rows were measured in a later session on the same machine: recall latency and ingest time are not comparable across the two sessions.

| Config | Recall p50 (ms) | Recall p95 (ms) | Peak RSS (MB) | Total DB / Index (MB) | Avg / Question (MB) | Ingest (s) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| `nep-fts5` | 27.38 (18.11–36.33) | 41.64 (25.98–194.23) | **97.7** | 1000.4 | 2.13 | 119.3 |
| `nep-hybrid-f32` | 19.93 (14.82–40.35) | 54.33 (40.28–135.38) | 123.1 | 1097.0 | 2.33 | 175.2 |
| `nep-hybrid-sq8` (scalar, default) | 18.75 (13.43–25.98) | 54.45 (39.05–115.19) | 113.3 | 1019.3 | 2.17 | 172.9 |
| `nep-hybrid-sq8-fast-scan` | 17.05 (11.99–22.35) | 58.88 (40.98–79.03) | 112.7 | 1019.3 | 2.17 | 160.8 |
| `nep-hybrid-f32-first-chunk` | 16.75 (11.19–21.17) | 54.41 (50.32–71.55) | 117.9 | 1065.2 | 2.27 | 170.9 |
| `agentmemory-bm25` (in-process) | 2.25 (2.10–2.39) | 3.89 (3.49–4.25) | 244.6 (241.7–259.3) | 572.3 | 1.22 | 147.4 |
| `agentmemory-hybrid` (in-process) | 2.57 (2.55–2.92) | 4.53 (4.09–5.38) | 290.6 (268.5–301.3) | 617.5 | 1.31 | 151.7 |

**How Peak RSS is measured** (`VmHWM` from `/proc/<pid>/status` on both sides, but not the same scope):

- **NEP**: the `nepd` server process only. The Bun harness that feeds it, and the question data it holds, are not counted.
- **`agentmemory`**: the whole Bun process, because the library runs in-process. This includes the Bun runtime, the harness, the loaded question JSON and vectors, and the indexes. It is read after the last recall and before the indexes are serialized; DB / index size comes from a second pass that rebuilds and serializes them.
- **Peak RSS per run** (MB, in run order; the table reports the median of 5):

| Config | 1 | 2 | 3 | 4 | 5 | Serialized before reading (1 run) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| `agentmemory-bm25` | 244.6 | 248.6 | 241.7 | 243.4 | 259.3 | 254.9 |
| `agentmemory-hybrid` | 268.5 | 290.6 | 273.5 | 299.1 | 301.3 | 325.0 |

  The last column is the earlier method of this harness, which serialized each index inside the timed loop and then read the peak. It produced the previously published `277.4` / `347.9 MB` (a single run each).
- **The `agentmemory` figure varies between sessions.** The JavaScript engine decides when to collect garbage. An independent QA run on the same machine measured `161–164 MB` (BM25) and `211–213 MB` (hybrid) with serialization included, and about `144` / `173 MB` without it, which is well below the values above. We have not found the cause of the gap. Do not read these numbers as the memory cost of the `agentmemory` indexes alone.

### Sq8: scalar (default) vs. fast-scan

- **Fast-scan is off by default** (`NEP_SQ8_FAST_SCAN_THRESHOLD=0`). In QA testing of [#11](https://github.com/creditbird/nep/issues/11), fast-scan had a `~11–25%` higher p50 recall latency than the scalar path, so scalar is the default and fast-scan stays opt-in.
- **This benchmark did not reproduce that slowdown.** p50 fast-scan vs. scalar in the 5 paired runs: `-20%`, `+19%`, `-24%`, `-6%`, `-11%` (negative = fast-scan faster); medians `17.05` vs. `18.75 ms`. p95 medians are `58.88` vs. `54.45 ms`. The spread between runs is as large as the difference between modes, so this workload does not show a reliable winner.
- **Quality is the same**: identical R@5/R@10/R@20; NDCG@10 and MRR are within the run-to-run variation above.
- **Against `f32`** (scalar): total DB is `1019.3` vs. `1097.0 MB`, vector storage above FTS5 drops about `80%` (`+18.9 MB` vs. `+96.5 MB`), and peak RSS drops about `8%` (`113.3` vs. `123.1 MB`).

---

### Key Takeaways

1. **Zero-embedder FTS5 is already competitive with hybrid baselines**: `nep-fts5` achieves `94.9%` R@5, `98.5%` R@10, `88.7%` NDCG@10, and `89.9%` MRR with no embedding model and no LLM — beating `agentmemory-bm25` by `+6.6 pp` R@5, `+14.6 pp` NDCG@10, and `+17.4 pp` MRR, and outscoring `agentmemory-hybrid` on NDCG@10 (`+0.6 pp`) and MRR (`+1.7 pp`).
2. **Fair apples-to-apples embedding budget (`nep-hybrid-f32-first-chunk` vs. `agentmemory-hybrid`)**: When both engines embed only the first `512` characters of each session using identical `all-MiniLM-L6-v2` vectors, NEP leads on R@5 (`96.6%` vs. `95.3%`, `+1.3 pp`), R@20 (`99.6%` vs. `99.4%`), NDCG@10 (`88.5%` vs. `88.1%`), and MRR (`89.7%` vs. `88.2%`, `+1.5 pp`), while `agentmemory-hybrid` edges ahead on R@10 (`98.5%` vs. `97.9%`).
3. **Full-chunk hybrid (`nep-hybrid-f32` & `nep-hybrid-sq8`) lifts preference and multi-session recall**: Embedding every `<= 7.8 KB` chunk pushes overall R@5 to `97.2%`, R@10 to `98.7%`, R@20 to `99.6%` (`468 / 470`), NDCG@10 to `90.2%`, and MRR to `90.6–90.7%`. On `single-session-preference`, hybrid jumps `+16.6 pp` R@5 (`76.7% -> 93.3%`) and `+10.8 pp` MRR (`60.9% -> 71.7%`) over FTS5 alone.
4. **Memory and process boundary**: `nepd` handles `22,419` sessions (`41,315` chunks) at `98–123 MB` median peak RSS for the server process. `agentmemory` runs in-process, so its `245–291 MB` median covers the whole Bun process including the harness and data. The two numbers differ by `2.0x–3.0x`, but that is not an engine-to-engine memory ratio: the measured scopes differ, and an independent run put `agentmemory` as low as `144–213 MB` (`1.2x–2.2x`). Conversely, `agentmemory` achieves `2.2–2.6 ms` p50 recall because it runs in-process inside Bun over in-memory JS indexes (no HTTP boundary, no disk SQLite WAL, no multi-tenant pool, no PII guardrails), whereas `nepd` runs as a standalone HTTP server with durable SQLite WAL + FTS5, a 16-handle LRU pool across 470 tenant databases, loopback HTTP query embedding, and built-in PII guardrails.

---

## Methodology

### Dataset & Filtering (`n = 470`)

- **Dataset**: `longmemeval_s_cleaned.json` from `xiaowu0162/longmemeval-cleaned`.
- **SHA-256**: `d6f21ea9d60a0d56f34a05b609c79c88a451d2ae03597821ea3d5a9678c3a442`
- **Question count**: LongMemEval-S contains `500` questions in total. `30` questions have IDs ending in `_abs` (abstention questions that intentionally lack an answer in the haystack). Excluding `_abs` leaves **`n = 470`** answerable retrieval questions across **`22,419` haystack sessions** (`18,239` unique sessions) and **`41,315` chunks**:
  - `temporal-reasoning`: `127`
  - `multi-session`: `121`
  - `knowledge-update`: `72`
  - `single-session-user`: `64`
  - `single-session-assistant`: `56`
  - `single-session-preference`: `30`

### Chunking, Isolation & Vector Replay

- **Session formatting**: Each session is serialized as newline-separated `role: content` turns.
- **Chunking (`CHUNK_BYTES = 7800`)**: `nepd` caps returned `fact_text` at `7,900` bytes per hit. Sessions exceeding `7,800` UTF-8 bytes are split on newline boundaries (falling back to word / code-point boundaries for very long lines) into `<= 7,800`-byte chunks and ingested via `POST /v1/ingest` as `episodic` facts (`action: "ADD"`).
- **Per-question tenant isolation**: Every question uses its own isolated tenant (`X-Tenant-Id: <question_id>`) in `nepd serve --data-dir <tmp>` and a fresh `SearchIndex`/`VectorIndex` pair in `agentmemory`, ensuring BM25 IDF statistics and candidate sets never leak across questions.
- **Identical embeddings (`$0` API cost)**: [`prepare.ts`](longmemeval/prepare.ts) computes `384`-dim normalized embeddings once locally using `Xenova/all-MiniLM-L6-v2` (quantized ONNX, `@xenova/transformers@2.17.2`) on the first `512` characters (`EMBED_CHARS = 512`, matching the model's 256-token window) of every chunk and question, caching all `32,627` unique vectors by SHA-256 in `benchmarks/longmemeval/data/embeddings.tsv`.
- **Production embedder path**: Because client-supplied embeddings in `/v1/ingest` are always stored as `f64`, [`run_nep.ts`](longmemeval/run_nep.ts) runs a local OpenAI-compatible HTTP stub that replays the cached vectors to `nepd --embed-provider openai --embed-codec <f32|sq8>`. Every run verifies:
  - `unembedded = 0` (all async embeddings flushed to SQLite before recall)
  - `unknown_inputs = 0` (100% cache hits)
  - `queries_with_vector_hits = 470 / 470` for all hybrid configs (`0` for `nep-fts5`)
  - SQLite BLOB format tag verified via `hex(substr(embedding, 1, 1))`: `01` (`f32`), `02` (`sq8`, both modes), `01`/`00` (`first-chunk`, where chunks `1+` receive the zero sentinel `00`).
- **Session deduplication & scoring**: `POST /v1/recall` requests `top_k: 100` chunks and maps hits back to their owning `session_id`, deduplicating while preserving first-hit rank. Metrics are computed over the top-20 unique sessions using identical scoring code ([`lib.ts`](longmemeval/lib.ts)):
  - `recall_any@K` (`K in {5, 10, 20}`): `1` if at least one session in `answer_session_ids` appears in the top `K`, else `0`.
  - `NDCG@10`: binary relevance over `answer_session_ids`, normalized by `IDCG@min(10, |gold|)`.
  - `MRR`: reciprocal rank of the first gold session within top `20` (`0` if absent).

### Built-In PII Guardrail Transparency (`422 pii_rejected`)

`nepd` enforces its production write guardrail (`nep_guard::scan_pii`: API keys, Luhn-valid credit card numbers, password/OTP patterns) on every ingested chunk, with no bypass flag used during benchmarking:

| Metric | Count | Share |
| :--- | ---: | ---: |
| Total chunks attempted | `41,315` | `100.00%` |
| Chunks stored | `40,801` | `98.76%` |
| Chunks rejected (`422 pii_rejected`) | `514` | `1.24%` |
| Rejected chunks in `gold` (`answer_session_ids`) | `23` | `0.06%` of all chunks |
| Questions with `>= 1` gold chunk rejected | `19 / 470` | `4.04%` of questions |
| Gold sessions partially rejected (other chunks stored) | `16` | — |
| Gold sessions fully rejected (all chunks rejected) | `3` | — |

Inspection of the `3` fully-rejected gold sessions:
- `gpt4_78cf46a3` (`temporal-reasoning`, `answer_5a78688d_2`, 2/2 chunks rejected) and `50635ada` (`knowledge-update`, `answer_dcd74827_1`, 2/2 chunks rejected) each have `2` gold sessions; NEP still retrieved the second gold session in top `5` (`R@5 = 1`).
- `1d4da289` (`single-session-assistant`, `answer_ultrachat_348449`, 1/1 chunk rejected) has only `1` gold session, making it unretrievable for NEP. Out of all `470` questions, `nep-hybrid-f32` and `nep-hybrid-sq8` miss `R@20` on only **2 questions**: `1d4da289` (guardrail rejection) and `d6233ab6` (`single-session-preference`, genuine retrieval miss).
- `@agentmemory/agentmemory`'s in-process indexes do not enforce a PII write guardrail in this harness and therefore store `100%` of sessions.

---

## Per-Question-Type Breakdown

### `recall_any@5` (%) by Question Type

| Question type | n | nep-fts5 | nep-hybrid-f32 | nep-hybrid-sq8 | nep-hybrid-sq8-fast-scan | nep-hybrid-f32-first-chunk | agentmemory-bm25 | agentmemory-hybrid |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `knowledge-update` | 72 | 100.0 | 100.0 | 100.0 | 100.0 | 100.0 | 97.2 | 98.6 |
| `multi-session` | 121 | 95.9 | 97.5 | 97.5 | 97.5 | 97.5 | 89.3 | 98.3 |
| `single-session-assistant` | 56 | 98.2 | 98.2 | 98.2 | 98.2 | 98.2 | 80.4 | 96.4 |
| `single-session-preference` | 30 | 76.7 | 93.3 | 93.3 | 93.3 | 93.3 | 60.0 | 83.3 |
| `single-session-user` | 64 | 98.4 | 96.9 | 96.9 | 96.9 | 95.3 | 93.8 | 89.1 |
| `temporal-reasoning` | 127 | 92.1 | 96.1 | 96.1 | 96.1 | 94.5 | 89.8 | 96.1 |

### `recall_any@10` (%) by Question Type

| Question type | n | nep-fts5 | nep-hybrid-f32 | nep-hybrid-sq8 | nep-hybrid-sq8-fast-scan | nep-hybrid-f32-first-chunk | agentmemory-bm25 | agentmemory-hybrid |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `knowledge-update` | 72 | 100.0 | 100.0 | 100.0 | 100.0 | 100.0 | 100.0 | 100.0 |
| `multi-session` | 121 | 98.3 | 99.2 | 99.2 | 99.2 | 97.5 | 96.7 | 100.0 |
| `single-session-assistant` | 56 | 98.2 | 98.2 | 98.2 | 98.2 | 98.2 | 91.1 | 98.2 |
| `single-session-preference` | 30 | 96.7 | 96.7 | 96.7 | 96.7 | 96.7 | 80.0 | 96.7 |
| `single-session-user` | 64 | 100.0 | 98.4 | 98.4 | 98.4 | 96.9 | 96.9 | 96.9 |
| `temporal-reasoning` | 127 | 97.6 | 98.4 | 98.4 | 98.4 | 97.6 | 95.3 | 97.6 |

### `recall_any@20` (%) by Question Type

| Question type | n | nep-fts5 | nep-hybrid-f32 | nep-hybrid-sq8 | nep-hybrid-sq8-fast-scan | nep-hybrid-f32-first-chunk | agentmemory-bm25 | agentmemory-hybrid |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `knowledge-update` | 72 | 100.0 | 100.0 | 100.0 | 100.0 | 100.0 | 100.0 | 100.0 |
| `multi-session` | 121 | 99.2 | 100.0 | 100.0 | 100.0 | 100.0 | 100.0 | 100.0 |
| `single-session-assistant` | 56 | 98.2 | 98.2 | 98.2 | 98.2 | 98.2 | 96.4 | 98.2 |
| `single-session-preference` | 30 | 100.0 | 96.7 | 96.7 | 96.7 | 96.7 | 86.7 | 96.7 |
| `single-session-user` | 64 | 100.0 | 100.0 | 100.0 | 100.0 | 100.0 | 100.0 | 98.4 |
| `temporal-reasoning` | 127 | 99.2 | 100.0 | 100.0 | 100.0 | 100.0 | 99.2 | 100.0 |

### `NDCG@10` (%) by Question Type

| Question type | n | nep-fts5 | nep-hybrid-f32 | nep-hybrid-sq8 | nep-hybrid-sq8-fast-scan | nep-hybrid-f32-first-chunk | agentmemory-bm25 | agentmemory-hybrid |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `knowledge-update` | 72 | 95.4 | 95.1 | 95.1 | 95.1 | 93.7 | 83.8 | 92.8 |
| `multi-session` | 121 | 85.5 | 91.1 | 91.1 | 91.1 | 88.4 | 67.0 | 90.4 |
| `single-session-assistant` | 56 | 98.2 | 97.6 | 97.6 | 97.6 | 96.9 | 73.1 | 92.9 |
| `single-session-preference` | 30 | 69.2 | 78.0 | 78.0 | 78.0 | 77.1 | 56.0 | 74.9 |
| `single-session-user` | 64 | 96.4 | 88.1 | 87.5 | 88.1 | 87.6 | 85.8 | 84.7 |
| `temporal-reasoning` | 127 | 84.4 | 87.3 | 87.3 | 87.3 | 85.2 | 74.1 | 85.9 |

### `MRR` (%) by Question Type

| Question type | n | nep-fts5 | nep-hybrid-f32 | nep-hybrid-sq8 | nep-hybrid-sq8-fast-scan | nep-hybrid-f32-first-chunk | agentmemory-bm25 | agentmemory-hybrid |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `knowledge-update` | 72 | 96.6 | 96.5 | 96.5 | 96.5 | 94.9 | 83.4 | 94.9 |
| `multi-session` | 121 | 91.5 | 94.2 | 94.2 | 94.2 | 93.2 | 69.3 | 93.4 |
| `single-session-assistant` | 56 | 98.2 | 97.3 | 97.3 | 97.3 | 96.4 | 67.8 | 91.1 |
| `single-session-preference` | 30 | 60.9 | 71.7 | 71.7 | 71.7 | 70.6 | 49.1 | 68.0 |
| `single-session-user` | 64 | 95.2 | 84.8 | 84.0 | 84.8 | 84.7 | 82.4 | 80.9 |
| `temporal-reasoning` | 127 | 85.2 | 88.5 | 88.5 | 88.5 | 87.5 | 72.1 | 86.7 |

---

## Hardware & Environment

- **CPU**: 11th Gen Intel Core i7-1195G7 @ 2.90 GHz (8 threads, AVX2)
- **Memory**: 23 GiB RAM
- **Storage**: NVMe SSD (Linux `x86_64`)
- **NEP binary**: `nepd v0.1.0` compiled with `rul v1.3.2` (`./scripts/build.sh build`, `54 / 64` static regions), built from `main` at `b950c92` (includes [#11](https://github.com/creditbird/nep/issues/11)). Retrieval quality was checked again with one full run per NEP config on `ab52b93` (stricter guardrails from #18 and #20): R@5/10/20 and the rejection counts are identical, NDCG@10 and MRR are within the run-to-run variation; latency, RSS and DB size in the tables are still the `b950c92` medians
- **Harness runtime**: Bun `1.4.0`, `@xenova/transformers@2.17.2` (`Xenova/all-MiniLM-L6-v2` quantized ONNX)
- **Baseline**: `@agentmemory/agentmemory@0.9.16`

## Reproduce Locally

```bash
# 1. Build nepd and run all 5 NEP configurations (downloads LongMemEval-S & caches embeddings)
./benchmarks/longmemeval/run.sh

# Optional: include the agentmemory baseline by pointing to a local checkout
AGENTMEMORY_DIR=/path/to/agentmemory ./benchmarks/longmemeval/run.sh

# Optional: quick smoke test on the first 5 questions
LIMIT=5 ./benchmarks/longmemeval/run.sh
```

The downloaded dataset (`benchmarks/longmemeval/data/`), per-run JSON outputs (`benchmarks/longmemeval/out/`), and `node_modules/` are gitignored. Subsequent runs reuse `benchmarks/longmemeval/data/embeddings.tsv` and skip re-embedding (`~1–2 min` per NEP config).

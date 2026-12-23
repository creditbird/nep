# NEP

**NEP** is a single-binary, bi-temporal AI memory engine written in 100% pure [Rul](https://github.com/rul-lang/rul) (`.rul` / `.rl`, v1.3.1+). It compiles ahead-of-time to a standalone native daemon (`nepd`) with zero LLVM dependency, fast native start-up (measured numbers in [Lifecycle Hooks](#lifecycle-hooks-wave-4)), static `O(N)` verification, and SQLite (`WAL` + `FTS5`) persistence.

## Architecture

NEP separates memory into three tiers with strict capability isolation (`cap NONE` for all parsing, normalization, routing, scoring, SIMD math, and guardrails):

| Tier | Backing Table(s) | Purpose | Target Latency |
| :--- | :--- | :--- | :--- |
| **Tier 0 — Hot Summary Cache** | `entity_summaries` | Compact 150–250 word entity profile fetched by primary key (`O(1)`) at session start without vector/LLM overhead. | `< 0.1 ms` |
| **Tier 1 — Canonical Knowledge** | `canonical_docs`, `canonical_docs_fts` | Read-only organizational knowledge (SOPs, policies, pricing, skills) synced one-way from Markdown via SHA-256. | `< 2 ms` |
| **Tier 2 — Bi-Temporal Memory** | `memories`, `memories_fts`, `memory_edges`, `episodes` | Entity-isolated atomic facts with bi-temporal history (`valid_from`, `valid_until`, `superseded_by`), 1-hop graph edges, and provenance. | `< 10 ms` (0 LLM calls) |

### Core Read Path (Zero-LLM)

1. **Deterministic Byte-DFA Query Router (`src/core/router.rul`, `cap NONE`)**: Classifies queries in `O(N)` time into lexical-only (quoted strings, order IDs, phone numbers, emails), temporal-history (includes `[superseded]` facts), or hybrid search.
2. **UTF-8 Vietnamese & Diacritics Normalizer (`src/core/vietnamese.rul`, `cap NONE`)**: Maps Latin letter d with stroke (`U+0111`/`U+0110`) to `d` and strips combining/precomposed diacritics so SQLite FTS5 matches accented and unaccented queries identically.
3. **Hybrid Retrieval & Scoring (`src/core/vector_simd.rul`, `src/core/scorer.rul`, `cap NONE`)**:
   - Columnar `RegionColumn f64x8` SIMD dot-product scan over L2-normalized vector blobs (`f32`, `Sq8`, or `f64`).
   - Reciprocal Rank Fusion (`RRF`, `k = 60`) combining FTS5 lexical ranks and SIMD cosine ranks.
   - Biological & reinforcement ranking:
     `FinalScore = RRF * (1 + 0.15 * ln(1 + access_count)) * (0.5 + feedback_weight) * exp(-lambda_tier * delta_days)`
     with tiered decay rates (`core: 0.0`, `preference: 0.005`, `episodic: 0.02`, `working: 0.15`).
4. **Memory Safety Guardrails (`src/core/guardrails.rul`, `cap NONE`)**: Deterministic PII/secret filter (including Luhn card validation and API key prefixes) and XML data-only framing to mitigate indirect prompt injection.

## HTTP API & CLI (Waves 1–4)

| Method / Command | Description |
| :--- | :--- |
| `GET /health` | Liveness and storage readiness probe. |
| `GET /v1/context/{entity_id}` | Returns Tier 0 hot entity summary and top active `core` memories (`O(1)` lookup, `< 1 ms`). Supports `X-Tenant-Id`. |
| `POST /v1/recall` | Runs Byte-DFA routing + optional router-gated HTTP/TLS query embedding (0 embedder calls for `EXACT_CODE_OR_QUOTED`, graceful offline fallback to FTS5) + Hybrid RRF (FTS5 + SIMD cosine) + Hebbian/EMA/decay scoring + 1-hop `memory_edges` expansion + async `access_count` bump (`< 10 ms`). |
| `POST /v1/ingest` | Validates JSON & PII/Secret guardrails (`422` fail-closed), stages `raw_content`/`session_end` into the background Sliding-Window Debounce Queue (`413`/`503` fail-closed), persists raw `episodes` + atomic Bi-Temporal `ADD`/`SUPERSEDE` facts + 1-hop `memory_edges` + `entity_summaries`, and dispatches background auto-embedding (`202 Accepted`, `< 2 ms`). |
| `POST /v1/flush` | Deterministic barrier flushing matching active debounce sessions (optional `entity_id`, `session_id`, `tenant_id` / `X-Tenant-Id`) through the 1-call 3-in-1 LLM extractor and SQLite writer (`200 OK` with `flushed_sessions`, `extracted_facts`, `pii_blocked`). |
| `POST /v1/feedback` | Updates `feedback_weight` per `(memory_id, entity_id)` using EMA (`alpha = 0.30` explicit / `0.15` implicit, clamped to `[0.0, 1.0]`). |
| `POST /v1/invalidate` | Bi-temporally invalidates an active memory and its active `memory_edges` for `(memory_id, entity_id)` while preserving historical auditability (`404` on missing/cross-tenant/already-invalidated). |
| `nepd sync-canonical --dir <path> [--db <path>]` | Incrementally syncs Markdown files into read-only Tier 1 `canonical_docs` + `canonical_docs_fts` using SHA-256 (`stdlib/sha256.rul`), pruning deleted files and rejecting path traversal or symlink escapes outside `--dir` fail-closed. |

### Wave 3 Features: Debounce, 1-Call 3-in-1 Extractor & Multi-Tenant Pool

- **Sliding-Window Debounce Queue (`src/server/debounce.rul`)**: Two-stage background pipeline (`stdlib/slab.rul`, 64 active sessions × 16 KiB) flushing per `(tenant_id, entity_id, session_id)` on 30 s silence (`--debounce-ms` / `NEP_DEBOUNCE_MS`), 6 messages (`--debounce-max-msgs` / `NEP_DEBOUNCE_MAX_MSGS`), `"session_end": true`, or `POST /v1/flush`, keeping `POST /v1/ingest` under 2 ms.
- **1-Call 3-in-1 LLM Extractor & HTTP/TLS Embedder (`src/server/extractor.rul`, `src/core/extract_codec.rul`)**: Pure Rul over `stdlib/http_client.rul` + `stdlib/tls.rul` (OpenSSL 3 Memory BIOs) + `stdlib/json_tape.rul`. Supports OpenAI-compatible & Gemini structured JSON extraction (`ADD`/`SUPERSEDE` facts + `edges` + `updated_entity_summary`) and Ollama / OpenAI / Gemini embeddings (`--embed-codec f32|sq8|f64`). Every LLM-produced fact, edge, and summary passes `guardrails.rul` before atomic SQLite commit; API keys and TX buffers are zeroized immediately after send; SSRF + DNS rebinding guards block cloud metadata (`169.254.0.0/16`, `0.0.0.0/8`, `fe80::/10`, `::`) fail-closed with hard connect/read timeouts.
- **Multi-Tenant SQLite WAL Pool (`src/server/tenant_pool.rul`)**: Pass `--data-dir <dir>` (`NEP_DATA_DIR`) and route tenants via `X-Tenant-Id` header or JSON `tenant_id` (`^[A-Za-z0-9_-]{1,64}$`, path-traversal `400` and symlink `.db`/`-wal`/`-shm` `403` defense) with bounded LRU eviction (`--tenant-pool-size 1..16`, 0 FD leak). Single-file `--db <path>` remains 100% backward-compatible.

### Wave 4 Features: Embedder Circuit Breaker & Optional Qdrant Adapter

- **Per-request embed deadline (`--recall-embed-deadline-ms`, default `800`, range `50..60000`)**: The dedicated recall-embedder worker clamps its connect/read timeouts to this deadline. When the embedder does not answer in time, `POST /v1/recall` degrades to FTS5 (`vec_rank = 0`) instead of waiting for the global HTTP timeout.
- **Circuit breaker (`--breaker-cooldown-ms`, default `30000`, range `1000..3600000`)**: The first embed failure or timeout opens the breaker. While it is open, recall skips the embedder entirely and answers from FTS5 immediately, so a hung embedder can neither stall the single embed worker nor exhaust the 64 connection slots. After the cooldown one half-open probe is allowed; success closes the breaker, failure re-opens it with exponential backoff (`cooldown << min(failures - 1, 3)`, capped at 8x). `GET /health` is unaffected.
- **CR/LF key validation**: `NEP_LLM_API_KEY`, `NEP_EMBED_API_KEY` and `NEP_QDRANT_API_KEY` are checked at startup. A value containing `\r` or `\n` aborts with exit code `2` and a message that names only the variable, never its value.
- **Optional Qdrant REST adapter** (disabled unless both flags are set; implemented on the same `http_client` + `tls` + `json_tape` stack with SSRF guard and key zeroization):

| Flag / env | Meaning |
| :--- | :--- |
| `--qdrant-url` / `NEP_QDRANT_URL` | Qdrant REST base URL (`http://` or `https://`; SSRF guard applies). |
| `--qdrant-collection` / `NEP_QDRANT_COLLECTION` | Collection name (`[A-Za-z0-9_-]`); required together with the URL, otherwise exit code `2`. |
| `NEP_QDRANT_API_KEY` | Sent as the `api-key` header; never logged. |
| `--qdrant-timeout-ms` | Per-call timeout for Qdrant requests (default `2000`, range `50..30000`). |

  - **Recall**: after a successful query embedding, `POST /collections/{collection}/points/search` is issued with a filter on `entity_id`, `is_active = true` (and `tenant_id` in multi-tenant mode). The returned memory ids become the vector candidates and their Qdrant scores are used as the cosine signal, then merged with FTS5 by the usual RRF. SQLite remains the source of truth for text, validity windows and scoring.
  - **Fallback**: a Qdrant error, timeout or non-2xx response falls back to the local SQLite cosine scan for that request; Qdrant has its own circuit breaker (same cooldown) so a dead backend is not hammered.
  - **Write path** (best-effort, after the SQLite commit, never blocks or fails the writer): new embedded memories are upserted with `PUT /collections/{collection}/points?wait=true`, and `POST /v1/invalidate` sets `is_active = false` through `POST /collections/{collection}/points/payload?wait=true`.
  - **Point id**: `((fnv1a32(tenant_id) & 0x7FFFFFFF) << 32) | memory_id`, which keeps ids unique across tenants (an empty tenant hashes the empty string).
  - **Extractor facts**: facts created by the LLM extraction path are mirrored too. After the writer commits an extracted batch it acknowledges the new memory ids, and the extractor worker upserts each stored embedding to Qdrant (same point id scheme, `entity_id` / `is_active` / `tenant_id` payload). Failures are best-effort and never fail the ingest.
  - **MCP**: `tools/call memory_recall` over stdio and `POST /mcp` is rewritten into the same recall handler, so it uses the same embed deadline, circuit breaker, Qdrant search and tenant filter (`X-Tenant-Id` header or `tenant_id` argument) as `POST /v1/recall`.
  - **Limitations**: only memories written after the adapter is enabled are mirrored (no backfill); while Qdrant answers, only mirrored memories are vector candidates (other memories stay reachable via FTS5). Create the collection beforehand with a vector size equal to the embedding dimension and cosine distance.

## Prerequisites

- [Rul toolchain](https://github.com/rul-lang/rul/releases) `v1.3.1+` (`rul` on `PATH`, or set `RUL_BIN`)
- Rul `stdlib/` checkout matching `v1.3.1` (auto-detected at `../rul/stdlib`, or set `RUL_STDLIB`)
- [`rul-ext`](https://github.com/rul-lang/rul-ext) checkout providing `time_iso/time_iso.rul` (auto-detected at `../rul-ext`, or set `RUL_EXT`)
- SQLite 3 runtime (`libsqlite3.so.0` and `sqlite3` CLI for E2E tests) and OpenSSL 3 runtime (`libssl.so.3`, `libcrypto.so.3`)

## Build, Verify, Test & Run

All build and verification steps are driven by `./scripts/build.sh`:

```bash
# Optional overrides (defaults: RUL_BIN=rul, RUL_STDLIB=../rul/stdlib, RUL_EXT=../rul-ext)
export RUL_BIN=rul
export RUL_STDLIB=/path/to/rul/stdlib
export RUL_EXT=/path/to/rul-ext

# 1. Static O(N) module verification across core, server, binary, and tests
./scripts/build.sh check

# 2. Dual-execution differential test (Tier 0 interpreter == Native AOT, bit-exact)
./scripts/build.sh test-core

# 3. Link with SSA peephole optimization, enforce <= 64 static regions, and AOT-compile build/nepd
./scripts/build.sh build

# 4. Run full check -> test-core -> build pipeline (default)
./scripts/build.sh

# 5. End-to-end HTTP + SQLite integration test & latency smoke benchmark
./scripts/build.sh e2e
# or directly:
./tests/integration_e2e.sh
```

Run the compiled daemon (single-DB or multi-tenant with LLM extractor + embedder):

```bash
./build/nepd sync-canonical --dir ./policies --db ./data/nep.db
./build/nepd serve --db ./data/nep.db --listen 127.0.0.1:8080

# Multi-tenant WAL pool with 1-call LLM extraction + local Ollama embeddings:
NEP_LLM_API_KEY="$OPENAI_API_KEY" ./build/nepd serve \
  --data-dir ./data/tenants \
  --tenant-pool-size 16 \
  --listen 127.0.0.1:8080 \
  --debounce-ms 30000 --debounce-max-msgs 6 \
  --llm-provider openai --llm-url https://api.openai.com/v1/chat/completions --llm-model gpt-4o-mini \
  --embed-provider ollama --embed-url http://127.0.0.1:11434/api/embed --embed-model nomic-embed-text --embed-codec f32
```

> **Storage note (Linux Btrfs):** When hosting SQLite WAL databases on Copy-on-Write filesystems such as Btrfs, disable CoW on the data directory (`chattr +C ./data`) before creating the DB file to avoid CoW write-amplification latency spikes on `POST /v1/ingest`.

## Static Region Budget

Rul `v1.3.1` enforces a hard static limit of **64 regions** (`0..63`) per linked `.rl` executable.

- Instead of linking the 16-region generic `stdlib/http.rul`, NEP uses a dedicated 3-region wire parser (`src/server/http_wire.rul`), saving 13 static slots.
- `./scripts/build.sh build` reads `region_count` directly from `rul link --json` and enforces both the build budget (`REGION_BUDGET`, default `<= 60`) and the hard static limit (`<= 64`).
- Current linked `build/nepd.rl` uses **54 / 64 regions** (build budget: `<= 60`), leaving **10 slots** for future work.
- `build/libnep_core.rl` is a separate shared-library link (9 regions, `Cap=0x0`) and consumes no `nepd.rl` regions.

## MCP Server (Wave 4)

`nepd` speaks the Model Context Protocol (JSON-RPC 2.0, protocol methods `initialize`, `notifications/initialized`, `ping`, `tools/list`, `tools/call`) over two transports that share one codec (`src/server/mcp_proto.rul`):

- **stdio**: `nepd mcp --db ~/.local/share/nep/memory.db` reads newline-delimited JSON-RPC from stdin and writes responses to stdout only; logs go to stderr. Over-long lines return `-32700` and the loop continues; EOF exits `0`.
- **Streamable HTTP**: `POST /mcp` on the regular HTTP listener (keep-alive). Notifications return `202`, non-JSON content types return `415`, oversized bodies return `413`, `GET /mcp` is rejected.

| Tool | Maps to | Purpose |
| --- | --- | --- |
| `memory_get_context_bundle` | `GET /v1/context/{entity_id}` | Hot summary plus top active memories, rendered as escaped XML. |
| `memory_recall` | `POST /v1/recall` | Hybrid recall (FTS5 + vector + graph, RRF); honours the embed deadline, circuit breaker and Qdrant adapter. |
| `memory_save` | `POST /v1/ingest` | Save a conversation turn or pre-extracted facts; PII is rejected. |
| `memory_record_feedback` | `POST /v1/feedback` | Reward signal in `[-1, 1]` for recalled memories. |
| `memory_invalidate_fact` | `POST /v1/invalidate` | Close the validity window of one fact. |

Every tool validates `entity_id` the same way as its matching REST route (`memory_get_context_bundle` additionally rejects `..`, `/` and control characters because it maps to a path parameter) and accepts an optional `tenant_id`, which must match `X-Tenant-Id` when both are given. Standard errors: `-32700` parse, `-32600` invalid request, `-32601` unknown method, `-32602` invalid params.

## C-ABI Shared Library (Wave 4)

`./scripts/build.sh shared` links the `CAP_NONE` core into an `RLFX v1` shared library, `build/libnep_core.so`, plus a generated header, `build/nep_core.h`. Exports:

`nep_normalize_vi`, `nep_route_query`, `nep_check_pii`, `nep_check_luhn`, `nep_assign_vec_ranks`, `nep_score_final`, `nep_cosine_blob`, `nep_ema_update`, `nep_check_valid_window`.

Each call returns a `rul_abi_result_t`. Boundary violations fail closed with a status code instead of crashing the host: NULL descriptor (`-1`), NULL pointer with non-zero length (`-2`), length above the declared capacity (`-3`), overlapping buffers (`-4`), and invalid UTF-8 input to the text functions (`70`, strict RFC 3629). `tests/cabi/cabi_test.c` exercises the happy path and every fail-closed boundary (83 checks).

## Release Binaries (Wave 4)

`./scripts/build.sh cross` AOT-compiles the same verified `build/nepd.rl` for four targets:

| Target | Output |
| --- | --- |
| Linux x86_64 (ELF64) | `build/nepd-x86_64` |
| Linux aarch64 (ELF64) | `build/nepd-aarch64` |
| macOS Apple Silicon (Mach-O 64) | `build/nepd-aarch64-macos` |
| Windows x86_64 (PE32+) | `build/nepd-x86_64-windows.exe` |

`./scripts/build.sh all` runs `check`, `test-core`, `build`, `cross` and `shared`. CI uploads the four binaries, `libnep_core.so` and `nep_core.h` as build artifacts. The integration suite runs on Linux x86_64; the other targets are verified by format only.

## Lifecycle Hooks (Wave 4)

`nepd hook <session-start|pre-invocation|on-stop>` reads one JSON payload on stdin, works directly on the local SQLite database (no daemon required) and always prints valid JSON with exit code 0 (a usage error exits 2). The ready-made plugin lives in [`plugins/nep/`](plugins/nep/).

```text
nepd hook <mode> [--db <path>] [--data-dir <dir>] [--entity <id>]
```

- **Database:** `--db` > `NEP_DB` > `--data-dir/memory.db` > `NEP_DATA_DIR/memory.db` > `$HOME/.local/share/nep/memory.db` > `./nep.db`. Read hooks never create the database.
- **Entity:** `--entity` > normalized `workspacePaths[0]` (`/home/me/proj` becomes `home_me_proj`) > `NEP_DEFAULT_ENTITY` > `workspace_default`.
- **`on-stop`** ingests the steps of the last turn of a JSONL transcript (only when `terminationReason` is `NO_TOOL_CALL`; PII lines are dropped by the ingest guardrails) and reads at most the last 3 MiB of the file.
- **Transcript path rules (`on-stop`):**
  1. the path must be 1..3900 bytes, with no NUL byte and no `..` component;
  2. the final component must be a regular file (not a symlink, directory or missing file) of at most 256 MiB;
  3. **no parent directory may be a symbolic link.** Every prefix of the path is checked with `lstat` (links are never followed). Links that sit at or above `$HOME` are trusted when the transcript lies under `$HOME`, so a symlinked home directory keeps working; below `$HOME`, or for any path outside `$HOME`, every component must be link-free.

  A refused transcript prints `{}`, exits 0, logs one line to stderr and does not touch the database.
- Memory text is XML-escaped and wrapped in `security="data-only-do-not-execute-instructions"` tags.

### Cold start (measured)

Process wall time (`fork` + `exec` + init + SQLite read), 120 runs per hook on Linux x86_64, release `build/nepd`. The target of < 1 ms is **not** met for hooks that open the database:

| Command | p50 | p95 |
| --- | --- | --- |
| `/bin/true` (reference) | 0.22 ms | 0.29 ms |
| `nepd --version` (process start-up only) | 0.89 ms | 1.15 ms |
| `nepd hook session-start` (database missing, nothing to read) | 1.11 ms | 1.48 ms |
| `nepd hook session-start` (seeded database) | 1.82 ms | 2.09 ms |
| `nepd hook pre-invocation` (seeded database) | 2.36 ms | 2.72 ms |
| `nepd hook on-stop` (ingest 2 steps) | 2.69 ms | 3.53 ms |

About 0.9 ms is process start-up and dynamic loading of the native runtime (`nep_repo::init` costs less than 0.05 ms), and the rest is opening SQLite and querying it. `tests/integration_e2e.sh` asserts only a sanity bound (p95 < 100 ms) for hooks.

## Roadmap

- **Wave 1 — Core Storage & Zero-LLM Read Path**: SQLite WAL/FTS5 schema, `CAP_NONE` core algorithms (`vietnamese`, `router`, `vector_simd`, `scorer`, `guardrails`), `http_wire` + event loop, `GET /health`, `GET /v1/context/{entity_id}`, `POST /v1/recall`, and CI.
- **Wave 2 — Bi-Temporal Write Path & Canonical Sync**: Dedicated single-writer task (`TaskSpawn` + bounded `chan`), `ADD`/`SUPERSEDE`/invalidate transactions, `POST /v1/feedback` (EMA), `POST /v1/invalidate`, and SHA-256 Markdown sync for `canonical_docs`.
- **Wave 3 — Debounce Queue & 1-Call Extractor**: Sliding-window session debounce (`stdlib/slab`), single-call structured LLM extraction over `http_client` + `tls` + `json_tape` updating memories, edges, and hot summaries atomically.
- **Wave 4 — MCP Server, Lifecycle Hooks & Packaging**: Dual-head MCP (`stdio` + Streamable HTTP), CLI lifecycle hooks (`session-start`, `pre-invocation`, `on-stop`), optional Qdrant HTTP adapter, `RLFX v1` shared library (`libnep_core`), and multi-target release binaries (`x86_64`, `aarch64`, `aarch64-macos`, `x86_64-windows`).

## License

Dual-licensed under either of:

- Apache License, Version 2.0 ([LICENSE-APACHE](LICENSE-APACHE))
- MIT License ([LICENSE-MIT](LICENSE-MIT))

at your option.

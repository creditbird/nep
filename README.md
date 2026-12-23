# NEP

**NEP** is a single-binary, bi-temporal AI memory engine written in 100% pure [Rul](https://github.com/rul-lang/rul) (`.rul` / `.rl`, v1.3.1+). It compiles ahead-of-time to a standalone native daemon (`nepd`) with zero LLVM dependency, sub-millisecond cold start, static `O(N)` verification, and SQLite (`WAL` + `FTS5`) persistence.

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

## HTTP API & CLI (Waves 1–2)

| Method / Command | Description |
| :--- | :--- |
| `GET /health` | Liveness and storage readiness probe. |
| `GET /v1/context/{entity_id}` | Returns Tier 0 hot entity summary and top active `core` memories (`O(1)` lookup, `< 1 ms`). |
| `POST /v1/recall` | Runs Byte-DFA routing + Hybrid RRF (FTS5 + SIMD cosine) + Hebbian/EMA/decay scoring + 1-hop `memory_edges` expansion + async `access_count` bump, returning XML-framed context with Tier 1 `<canonical_policies>` precedence (`< 10 ms`). |
| `POST /v1/ingest` | Validates JSON & PII/Secret guardrails (`422` fail-closed), persists raw `episodes`, executes atomic Bi-Temporal `ADD`/`SUPERSEDE` facts + 1-hop `memory_edges` + optional `entity_summaries` via the dedicated single SQLite writer task (`202 Accepted`, `< 2 ms`). |
| `POST /v1/feedback` | Updates `feedback_weight` per `(memory_id, entity_id)` using EMA (`alpha = 0.30` explicit / `0.15` implicit, clamped to `[0.0, 1.0]`). |
| `POST /v1/invalidate` | Bi-temporally invalidates an active memory and its active `memory_edges` for `(memory_id, entity_id)` while preserving historical auditability (`404` on missing/cross-tenant/already-invalidated). |
| `nepd sync-canonical --dir <path> [--db <path>]` | Incrementally syncs Markdown files into read-only Tier 1 `canonical_docs` + `canonical_docs_fts` using SHA-256 (`stdlib/sha256.rul`), pruning deleted files and rejecting path traversal or symlink escapes outside `--dir` fail-closed. |

## Prerequisites

- [Rul toolchain](https://github.com/rul-lang/rul/releases) `v1.3.1+` (`rul` on `PATH`, or set `RUL_BIN`)
- Rul `stdlib/` checkout matching `v1.3.1` (auto-detected at `../rul/stdlib`, or set `RUL_STDLIB`)
- [`rul-ext`](https://github.com/rul-lang/rul-ext) checkout providing `time_iso/time_iso.rul` (auto-detected at `../rul-ext`, or set `RUL_EXT`)
- SQLite 3 runtime (`libsqlite3.so.0` and `sqlite3` CLI for E2E tests)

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

Run the compiled daemon or sync canonical Markdown policies:

```bash
./build/nepd sync-canonical --dir ./policies --db ./data/nep.db
./build/nepd serve --db ./data/nep.db --listen 127.0.0.1:8080
```

> **Storage note (Linux Btrfs):** When hosting SQLite WAL databases on Copy-on-Write filesystems such as Btrfs, disable CoW on the data directory (`chattr +C ./data`) before creating the DB file to avoid CoW write-amplification latency spikes on `POST /v1/ingest`.

## Static Region Budget

Rul `v1.3.1` enforces a hard static limit of **64 regions** (`0..63`) per linked `.rl` executable.

- Instead of linking the 16-region generic `stdlib/http.rul`, NEP uses a dedicated 3-region wire parser (`src/server/http_wire.rul`), saving 13 static slots.
- `./scripts/build.sh build` reads `region_count` directly from `rul link --json` and enforces both the Wave 2 ceiling (`<= 42`) and the hard static limit (`<= 64`).
- Current linked `build/nepd.rl` uses **38 / 64 regions**, leaving **26 slots** for Waves 3–4 (debounce, TLS/HTTP extractor, MCP, and optional adapters).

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

<h1 align="center">NEP</h1>

<p align="center">
  Human-like memory for AI agents and chat apps.<br>
  Single native binary in pure <a href="https://github.com/rul-lang/rul">Rul</a> — fast, local-first, and open source.
</p>

<p align="center">
  <a href="#quick-start">Quick Start</a> ·
  <a href="#use-with-ai-agents-mcp--hooks">MCP &amp; Hooks</a> ·
  <a href="#http-api--cli">HTTP API</a> ·
  <a href="#benchmarks">Benchmarks</a> ·
  <a href="https://github.com/creditbird/nep/releases/latest">Releases</a>
</p>

<p align="center">
  <a href="https://github.com/creditbird/nep/releases/latest"><img src="https://img.shields.io/github/v/release/creditbird/nep" alt="Release"></a>
  <a href="https://github.com/creditbird/nep/actions/workflows/ci.yml"><img src="https://github.com/creditbird/nep/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <img src="https://img.shields.io/badge/Rul-v1.3.3%2B_Pure_.rul-0f766e.svg" alt="Pure Rul">
  <a href="LICENSE-MIT"><img src="https://img.shields.io/badge/License-MIT_OR_Apache--2.0-blue.svg" alt="License: MIT OR Apache-2.0"></a>
</p>

<p align="center">
  <strong>English</strong> · <a href="README.vi.md">Tiếng Việt</a>
</p>

---

## About

NEP gives AI assistants and customer-facing bots long-term memory that stays fast, accurate, and private on your own machine.

It ships as one `~700 kB` native binary (`nepd`) backed by a single SQLite (`WAL` + `FTS5`) database — no Docker, no graph database, and zero LLM calls on the read path.

## Why NEP

AI memory setups today fall into three groups:

- **Hosted memory APIs**: easy to start, but send user data to external clouds and add network latency to every prompt.
- **Heavy graph + vector stacks**: Neo4j, Qdrant, Python workers, and LLM calls on every lookup — complex to operate and costly at scale.
- **Plain SQLite or Markdown notes**: simple, but lack hybrid vector search, fact history, memory decay, and prompt-injection guardrails.

**NEP is the missing fourth**: one tiny native binary over SQLite — sub-millisecond context reads, zero-LLM hybrid recall, full bi-temporal history, and both HTTP and MCP built in.

## Features

- **Three-tier memory**: `O(1)` hot entity summaries (Tier 0), read-only Markdown policies/SOPs synced via SHA-256 (Tier 1), and bi-temporal atomic facts with 1-hop graph edges (Tier 2).
- **Zero-LLM hybrid recall**: deterministic Byte-DFA query routing, SQLite FTS5 (full Vietnamese & diacritics folding including `đ`/`Đ -> d`), SIMD cosine search (`f32` / `Sq8` / `f64`), RRF (`k=60`), Hebbian boost (capped at `1.15` for `episodic`/`working`), EMA feedback, and tiered decay (`created_at`-anchored for `episodic`/`working`; `core`/`preference` remain durable).
- **Smart async writes**: sliding-window debounce queue (30 s / 6 messages), 1-call structured LLM extraction (OpenAI-compatible / Gemini), Ollama/OpenAI/Gemini embeddings with offline FTS5 fallback, and a dedicated single-writer SQLite WAL task (`0% SQLITE_BUSY`).
- **Built-in safety guardrails**: blocks PII, credit cards (Luhn), API keys, and JWTs before storage; escapes and wraps recalled facts in XML data-only tags to mitigate prompt injection.
- **Dual-head HTTP & MCP + CLI hooks**: REST API, MCP over `stdio` and Streamable HTTP (`POST /mcp`), drop-in agent hooks ([`plugins/nep/`](plugins/nep/)), multi-tenant WAL pool, optional Qdrant adapter, and a C-ABI shared library (`libnep_core`).

## Quick Start

### 1. Download a prebuilt binary

Grab the latest release from [GitHub Releases](https://github.com/creditbird/nep/releases/latest) (verified with `SHA256SUMS`):

| Platform | Binary | Verification |
| :--- | :--- | :--- |
| Linux `x86_64` (CPU with AVX) | `nepd-x86_64` | Full CI + E2E verified |
| Linux `aarch64` | `nepd-aarch64` | Full CI + E2E verified (native arm64 runner) |
| macOS Apple Silicon | — (build from source) | CI build + smoke test only; partial ([#25](https://github.com/creditbird/nep/issues/25)) |
| Windows `x86_64` (CPU with AVX) | `nepd-x86_64-windows.exe` | CI smoke and feature checks; needs three DLLs, see [Windows](#windows-x86_64) |
| C-ABI Library (Linux `x86_64`) | `libnep_core.so` + `nep_core.h` | 86/86 C-ABI checks |

Requires `libsqlite3` and `libssl`/`libcrypto` (OpenSSL 3) on the host.

Or install with the script, which picks the Linux binary for your CPU, verifies it against `SHA256SUMS`, installs `nepd` into `~/.local/bin` (`NEP_INSTALL_DIR`) and links `nep` to it:

```bash
curl -fsSL https://raw.githubusercontent.com/creditbird/nep/main/scripts/install.sh | bash
```

### 2. Start the server

```bash
chmod +x nepd-x86_64
./nepd-x86_64 serve --db ./nep.db --listen 127.0.0.1:8080
```

### 3. Save, recall, and fetch context

```bash
# Save a fact (returns 202 Accepted)
curl -sS -X POST http://127.0.0.1:8080/v1/ingest \
  -H 'Content-Type: application/json' \
  -d '{
    "entity_id": "cust_01",
    "session_id": "s1",
    "raw_content": "Deliver orders to District 7, HCMC.",
    "updated_entity_summary": "Customer lives in District 7, HCMC.",
    "facts": [{ "action": "ADD", "fact_text": "Delivery address is District 7, HCMC", "tier": "core" }]
  }'

# Fetch instant session context (Tier 0 summary + top core facts, < 1 ms)
curl -sS http://127.0.0.1:8080/v1/context/cust_01

# Hybrid recall (zero LLM calls, returns ranked hits + XML prompt block)
curl -sS -X POST http://127.0.0.1:8080/v1/recall \
  -H 'Content-Type: application/json' \
  -d '{ "entity_id": "cust_01", "query": "delivery address" }'
```

## Use with AI Agents (MCP & Hooks)

### MCP Server (`stdio` or Streamable HTTP)

Point any MCP client (Claude Code, Cursor, Antigravity CLI, etc.) to `nepd mcp`:

```json
{
  "mcpServers": {
    "nep": {
      "command": "nepd",
      "args": ["mcp", "--db", "~/.local/share/nep/memory.db"]
    }
  }
}
```

Or connect over Streamable HTTP at `http://127.0.0.1:8080/mcp` while `nepd serve` is running.

| MCP Tool | What it does |
| :--- | :--- |
| `memory_get_context_bundle` | Returns the entity's hot summary and top active core memories as escaped XML. |
| `memory_recall` | Runs hybrid recall (FTS5 + vector + 1-hop graph + decay); supports temporal history queries. |
| `memory_save` | Saves a conversation turn or pre-extracted facts; blocks PII/secrets before storage. Behavior of `content` depends on the LLM setting (below). |
| `memory_record_feedback` | Updates EMA `feedback_weight` from positive or negative outcomes. |
| `memory_invalidate_fact` | Bi-temporally closes an outdated fact without erasing history. |
| `memory_list_entities` | Lists entities with active memory counts, tier breakdown and last update. |
| `memory_sync_canonical` | Runs an incremental SHA-256 sync of the configured canonical Markdown directory. |
| `memory_flush` | Flushes pending debounce sessions and returns extraction and PII-guardrail statistics. |

**Saving `content` without `facts`** (`memory_save`, `POST /mcp`, `POST /v1/ingest`, `nepd hook on-stop --server`):

- **With an LLM configured** (`--llm-provider`), the turn is stored durably and queued for asynchronous fact extraction; pending turns survive restarts and are retried automatically on transient LLM errors.
- **Without an LLM**, the text is stored as `episodic` fact(s) linked to its episode and is recallable as soon as the call returns. Up to 8192 bytes is one fact; longer text is split at a line break or space where possible (nothing is cut off); over 131072 bytes is rejected with `413`. Sending identical content again creates no second active memory.

### Agent Lifecycle Hooks

A ready-made plugin manifest lives in [`plugins/nep/`](plugins/nep/). Hooks read JSON on `stdin`, query the local SQLite database directly (no daemon required), and print valid JSON on `stdout`:

- `nepd hook session-start` — injects `<entity_memory_context>` once at session start.
- `nepd hook pre-invocation` — injects relevant `<recalled_memories>` as an ephemeral turn message.
- `nepd hook on-stop` — ingests completed transcript turns through the PII guardrails.

Hooks print Antigravity (`agy`) JSON by default. Claude Code needs `--format claude` and Codex `--format codex` (or `NEP_HOOK_FORMAT`). `nepd connect claude-code` writes `--format claude` for you; run it again to upgrade hooks written without it.

## HTTP API & CLI

| Endpoint / Command | Purpose |
| :--- | :--- |
| `GET /health` | Liveness and storage readiness check. |
| `GET /v1/context/{entity_id}` | Tier 0 hot summary + top active `core` facts (`< 1 ms`). |
| `POST /v1/recall` | Byte-DFA routed hybrid recall + 1-hop edges + XML context (`< 10 ms`). |
| `POST /v1/ingest` | Saves episodes, direct `ADD`/`SUPERSEDE` facts, and stages async extraction (`202`, `< 2 ms`). |
| `POST /v1/flush` | Flushes pending debounce sessions immediately and returns extraction stats. |
| `POST /v1/feedback` | Updates `feedback_weight` via EMA (`alpha = 0.30` explicit / `0.15` implicit). |
| `POST /v1/invalidate` | Sets `valid_until` on a fact and its edges while preserving history. |
| `POST /mcp` | Streamable HTTP JSON-RPC 2.0 MCP endpoint (same 8 tools as `nepd mcp`). |
| `nepd sync-canonical --dir <path> --db <path>` | One-way SHA-256 sync of read-only Markdown SOPs/policies into Tier 1. |
| `nepd init [--db <path>]` | Creates the database and probes for a local Ollama. |
| `nepd connect <claude-code\|codex\|cursor\|agy\|openmausbot\|--all> [--dry-run]` | Adds NEP to an agent's MCP and hook configuration. |
| `nepd status` | Database size, entities, tier breakdown and daemon health. |
| `nepd doctor` | Checks the database, file permissions, system libraries, `PATH` and daemon. |
| `nepd recall <entity_id> <query> [--limit N] [--json]` | Searches one entity's memories from the terminal. |
| `nepd save <entity_id> <text> [--tier <tier>] [--session <id>]` | Stores one memory, after the PII check. |
| `nepd export [--out <file>]` | Writes summaries, memories and edges as JSON. |
| `nepd import <file> [--format nep\|agentmemory] [--entity <id>] [--pii-allow-ids <file>] [--dry-run]` | Imports a NEP or `agentmemory` JSON export. |

**Recall across entities**: pass `entity_id` `"*"` to `POST /v1/recall`, MCP `memory_recall` or `nepd recall` (also `--all-entities`) to search every entity of the current tenant. Each hit carries its real `entity_id` in JSON and in the XML label, edges come from that entity, and tenant boundaries are never crossed. `"*"` is recall-only; writes reject it with `entity_id_star_is_recall_only`. Latency: [`benchmarks/RECALL_ALL_ENTITIES.md`](benchmarks/RECALL_ALL_ENTITIES.md).

**Entity defaults & strict entity pinning (`--force-entity` / `NEP_FORCE_ENTITY`)**: set `NEP_DEFAULT_ENTITY` to choose the fallback entity when MCP clients omit `entity_id` (behaves identically on HTTP `POST /mcp` and stdio `nepd mcp`). For shared-memory deployments where all clients must stay inside one bucket, pass `--force-entity <id>` (takes precedence over `NEP_FORCE_ENTITY`) to `nepd serve` or `nepd mcp`, or set `NEP_FORCE_ENTITY=<id>` in the environment for CLI commands and hooks. Values are validated strictly (`[A-Za-z0-9._-]`, 1–256 bytes, rejecting empty strings, `.`, `..`, path separators, or `*`): `serve`, `mcp`, and one-shot CLI commands fail closed with exit code `2`, while `nepd hook` warns on stderr and degrades safely to `{}` with exit code `0` without reading or writing any entity. When enabled, every caller-supplied or omitted `entity_id` — including `"*"` / `--all-entities` — is rewritten fail-closed to the pinned entity across MCP/REST (`memory_save`, `memory_recall`, `memory_get_context_bundle`, `memory_record_feedback`, `memory_invalidate_fact`, `memory_flush`, and `memory_list_entities` which returns only the pinned entity or `[]`), one-shot CLI (`recall`, `save`, `export`, `import`, `status`), and `nepd hook` (`session-start`, `pre-invocation`, `pre-compact`, `on-stop`).

**Result count**: `top_k` (HTTP), `limit` (MCP) and `--limit` (CLI) accept 1–100 and default to 8. At most **30** hits come back without an embedder (the full-text candidates), and at most **60** with one (30 more vector-only candidates). `nepd recall` searches full text only, so it tops out at 30.

Run `nepd --help` for the complete list of CLI flags and environment variables.

`nepd import` reads files up to 512 KiB each; split larger exports into several files. Imported `agentmemory` sessions are stored as an episode plus an `episodic` memory, so `recall` finds them.

`--format agentmemory --pii-allow-ids <file>` lets reviewed records pass the PII rules: one source `id` per line (`[A-Za-z0-9._:-]`, file up to 64 KiB), exact match only, counted as `pii_allowed`. Records without a string `id` cannot be approved. **Warning:** approved text is stored and recallable as written. Read each record first, and replace any real secret with `[REDACTED]` in the source file before listing its id. One approved id covers a memory, a lesson and a session that share it. Text of 32,000 bytes or more is reported as `too_long`. A superseded record and its replacement with the same entity, text and creation second are told apart only within one file: split across two imports, the superseded one can close the current one. Keep them in one file (importing such a file also repairs the database).

<details>
<summary><strong>LLM extraction, local embeddings &amp; multi-tenant pool</strong></summary>

```bash
# Sync read-only policy/SOP markdown files (Tier 1)
nepd sync-canonical --dir ./policies --db ./data/nep.db

# Multi-tenant WAL pool + 1-call LLM extraction + local Ollama embeddings
NEP_LLM_API_KEY="$OPENAI_API_KEY" nepd serve \
  --data-dir ./data/tenants \
  --tenant-pool-size 16 \
  --listen 127.0.0.1:8080 \
  --debounce-ms 30000 --debounce-max-msgs 6 \
  --llm-provider openai --llm-url https://api.openai.com/v1/chat/completions --llm-model gpt-4o-mini \
  --embed-provider ollama --embed-url http://127.0.0.1:11434/api/embed --embed-model nomic-embed-text --embed-codec f32
```

- **Providers**: LLM supports `openai` (OpenAI-compatible) and `gemini`; embeddings support `ollama`, `openai`, and `gemini` with `--embed-codec f32|sq8|f64`.
- **Sq8 fast-scan is opt-in**: recall uses the scalar scan by default because fast-scan has not shown a reliable speedup; enable fast-scan with `--sq8-fast-scan-threshold <n>` or `NEP_SQ8_FAST_SCAN_THRESHOLD` (`0` = off).
- **Multi-tenancy**: Pass `--data-dir <dir>` (`NEP_DATA_DIR`) and route tenants via `X-Tenant-Id` or JSON `tenant_id` (`^[A-Za-z0-9_-]{1,64}$`). Single-file `--db` remains the default.
- **Linux Btrfs tip**: Run `chattr +C ./data` before creating SQLite WAL files to prevent Copy-on-Write write-amplification spikes.

</details>

<details>
<summary><strong>Resilience, optional Qdrant adapter &amp; security rules</strong></summary>

- **Embedder deadline & circuit breaker**: `--recall-embed-deadline-ms` (default `800`) caps query-embedding latency; the first timeout opens the breaker (`--breaker-cooldown-ms`, default `30000`, exponential backoff up to `8x`) so recalls immediately fall back to SQLite FTS5 without stalling connections.
- **Startup key validation & zeroization**: `NEP_LLM_API_KEY`, `NEP_EMBED_API_KEY`, and `NEP_QDRANT_API_KEY` reject `\r`/`\n` at startup (exit code `2`) and are zeroized from TX buffers immediately after sending. SSRF guards block cloud metadata ranges (`169.254.0.0/16`, `0.0.0.0/8`, `fe80::/10`, `::`).
- **Optional Qdrant REST adapter**: Set both `--qdrant-url` (`NEP_QDRANT_URL`) and `--qdrant-collection` (`NEP_QDRANT_COLLECTION`, plus optional `NEP_QDRANT_API_KEY` and `--qdrant-timeout-ms 2000`) to scale vector recall across millions of embeddings. SQLite remains the source of truth; Qdrant errors fall back automatically to local SQLite scan. *(Only memories written after enabling Qdrant are mirrored; create the collection beforehand with cosine distance.)*
- **Hook transcript path rules (`on-stop`)**: Rejects `..`, NUL bytes, non-regular files, files `> 256 MiB`, and symlinked parent directories below `$HOME` (reads at most the last 3 MiB on `NO_TOOL_CALL`).

</details>

<details>
<summary><strong>C-ABI shared library (<code>libnep_core.so</code> + <code>nep_core.h</code>)</strong></summary>

Build the `CAP_NONE` core as an embeddable `RLFX v1` shared library (`9` static regions, `53.9 kB`):

```bash
./scripts/build.sh shared
```

Exports 9 functions returning `rul_abi_result_t` (fail-closed boundary codes `-1..-4` and `70`, zero host crashes):
`nep_normalize_vi`, `nep_route_query`, `nep_check_pii`, `nep_check_luhn`, `nep_assign_vec_ranks`, `nep_score_final`, `nep_cosine_blob`, `nep_ema_update`, `nep_check_valid_window`.

</details>

## Benchmarks

Measured with the `nepd 0.2.1` `x86_64` binary built by CI (Rul `1.3.1`, `570.2 kB` = 570,224 bytes, `54 / 64` static Rul regions) on an Intel Core i7-1195G7 @ 2.90 GHz (8 threads, 23 GiB RAM, Linux 7.3.8). The machine was not idle (1-minute load average `7`–`11`). Each value is the median of 5 complete runs of the E2E suite (per run: 100 context, 50 recall and 50 ingest requests, 120 runs of each hook), except the `on-stop` row, which comes from a separate 120-run script. Median server `VmRSS` after the HTTP tests was `49,240 kB` (about `48 MiB`); a second set of 3 runs gave `54,028`–`55,348 kB`.

| Workload | p50 | p95 | Notes |
| :--- | ---: | ---: | :--- |
| `GET /v1/context/{entity_id}` | `0.24 ms` | `0.41 ms` | `O(1)` Tier 0 hot summary + top core facts |
| `POST /v1/recall` (500 memories, hybrid) | `2.87 ms` | `4.43 ms` | Zero LLM calls; `1.2 ms` when embed breaker is open (one probe per run) |
| `POST /v1/ingest` | `0.46 ms` | `0.80 ms` | `202 Accepted`; `0% SQLITE_BUSY` under 12-thread mixed R+W load |
| `nepd hook session-start` (cold start, seeded DB) | `6.04 ms` | `8.07 ms` | Full `fork` + `exec` + SQLite read (120 runs) |
| `nepd hook pre-invocation` (cold start, seeded DB) | `6.76 ms` | `7.95 ms` | Full `fork` + `exec` + hybrid recall (120 runs) |
| `nepd hook on-stop` (cold start, 2 steps) | `6.19 ms` | `8.88 ms` | Full `fork` + `exec` + PII check + SQLite write |

Verification suite: `24/24` static `O(N)` module checks, `111/111` bit-exact `Tier 0 == Native AOT` differential assertions, `86/86` C-ABI checks, and full HTTP/MCP/Hook E2E tests.

### LongMemEval-S Retrieval (`n = 470`, `$0` API cost)

Pure session-level retrieval evaluated locally on [LongMemEval-S](benchmarks/LONGMEMEVAL.md) (470 non-abstention questions, 22,419 sessions, `Xenova/all-MiniLM-L6-v2` local ONNX, identical vectors across engines):

| Config | R@5 | R@10 | R@20 | NDCG@10 | MRR | Peak RSS |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| `nep-fts5` (0 embedder, 0 LLM) | `94.9%` | `98.5%` | `99.4%` | `88.7%` | `89.9%` | `97.7 MB` |
| `nep-hybrid-f32` (all chunks) | **`97.2%`** | **`98.7%`** | **`99.6%`** | **`90.2%`** | **`90.7%`** | `123.1 MB` |
| `nep-hybrid-sq8` (scalar, default) | **`97.2%`** | **`98.7%`** | **`99.6%`** | **`90.2%`** | `90.6%` | `113.3 MB` |
| `nep-hybrid-sq8-fast-scan` (fast-scan forced) | **`97.2%`** | **`98.7%`** | **`99.6%`** | **`90.2%`** | **`90.7%`** | `112.7 MB` |
| `nep-hybrid-f32-first-chunk` (512-char fair baseline) | `96.6%` | `97.9%` | **`99.6%`** | `88.5%` | `89.7%` | `117.9 MB` |
| `agentmemory-bm25` (`v0.9.16`, in-process) | `88.3%` | `95.1%` | `98.5%` | `74.1%` | `72.5%` | `244.6 MB` |
| `agentmemory-hybrid` (`v0.9.16`, in-process) | `95.3%` | `98.5%` | `99.4%` | `88.1%` | `88.2%` | `290.6 MB` |

See [`benchmarks/LONGMEMEVAL.md`](benchmarks/LONGMEMEVAL.md) for full methodology, per-question-type breakdown, PII guardrail accounting (`1.24%` chunks rejected), latency/DB telemetry, and reproduction steps. *(Measured with `nepd v0.1.0` (`b950c92`), not re-run for this release. Measures retrieval recall only, not end-to-end LLM QA accuracy. All rows are the median of 5 runs. Peak RSS is not like-for-like: NEP rows count only the `nepd` server process, `agentmemory` rows count the whole Bun harness process, including the runtime and question data. Sq8 fast-scan is off by default (`NEP_SQ8_FAST_SCAN_THRESHOLD=0`): QA measured it `~11–25%` slower at p50; this benchmark shows no reliable latency difference. See the benchmark page.)*

## Build from Source

**Prerequisites**: [Rul](https://github.com/rul-lang/rul/releases) `v1.3.3+`, Rul `stdlib/` checkout (`RUL_STDLIB`), [`rul-ext`](https://github.com/rul-lang/rul-ext) checkout (`RUL_EXT`), [`enzy`](https://github.com/creditbird/enzy) `v0.1.1+` checkout (`RUL_ENZY`), SQLite 3 (`libsqlite3`), and OpenSSL 3 (`libssl`, `libcrypto`).

```bash
export RUL_STDLIB=/path/to/rul/stdlib
export RUL_EXT=/path/to/rul-ext
export RUL_ENZY=/path/to/enzy

./scripts/build.sh          # check -> test-core (Tier 0 == AOT) -> build/nepd
./scripts/build.sh e2e      # full HTTP, MCP, hook & latency integration tests
./scripts/build.sh all      # check, test-core, build, 4-target cross-compile & C-ABI shared lib
```

**macOS (Apple Silicon)**: `./scripts/build.sh build` on a Mac builds a macOS variant of `src/` (written by `scripts/darwin_overlay.sh`), with OpenSSL 3 from Homebrew (`openssl@3`). No macOS binary is published. On a `macos-latest` runner, CI checks only the build and `tests/smoke_portable.sh`: `--version`, save and recall, `sync-canonical` over 400 files and a symlink escape, and `serve --data-dir` writing and reading a tenant database. Outbound connections (LLM extraction, embeddings, Qdrant and the CLI's running-server probe) have not been ported ([#25](https://github.com/creditbird/nep/issues/25)).

The macOS target of `build.sh all` is a compile check only: CI does not run that cross-built executable.

### Windows x86_64

[GitHub Releases](https://github.com/creditbird/nep/releases/latest) include `nepd-x86_64-windows.exe` since 0.3.2. It is not code-signed, so compare its hash (`Get-FileHash` in PowerShell) with `SHA256SUMS`. To build it yourself, run `./scripts/build.sh cross` on Linux: it writes `build/nepd-x86_64-windows.exe` from a Windows variant of `src/` (see `scripts/windows_overlay.sh`).

**DLLs.** `nepd` needs three x64 DLLs that Windows does not include: `sqlite3.dll`, `libcrypto-3-x64.dll` and `libssl-3-x64.dll` (OpenSSL 3). Put them next to the executable or in a directory on `PATH`. Get `sqlite3.dll` from [sqlite.org](https://www.sqlite.org/download.html) ("Precompiled Binaries for Windows") and the OpenSSL pair from an [OpenSSL 3 build for Windows](https://github.com/openssl/openssl/wiki/Binaries). Git for Windows also ships the pair in `mingw64\bin`.

**TLS.** For `https` endpoints pass `--ca-file <pem>` (`NEP_CA_FILE`) with a CA bundle. Only that setup is tested; the OpenSSL DLL does not read the Windows certificate store.

**Tested on `windows-latest`** (`tests/smoke_portable.sh` and `tests/windows_e2e.py`):

| Feature | Runs in CI on Windows |
| :--- | :--- |
| `--version`, `init`, `save`, `recall`, `sync-canonical`, `serve --data-dir` | Yes |
| `hook session-start` (local database), `hook on-stop --server` | Yes |
| `hook pre-invocation`, `hook pre-compact` | No |
| `mcp` over stdio | Yes, with pipes; an interactive console is not tested |
| `connect claude-code`, `connect --all --dry-run` | Yes; the agent programs themselves are not started |
| `status`, `doctor` | Run; `doctor` output is not checked |
| LLM extraction and embeddings over TLS and plain HTTP | Yes, against a local test server with `--ca-file` |
| Public LLM or embedding providers, `gemini`, Qdrant | No |

**Differences from Linux:**

- Every symlink and junction below a `sync-canonical` directory is rejected, including ones that stay inside it. The directory is checked and then listed, so a process that can replace it between the two steps is not guarded against.
- Files are not set to mode `0600`: Windows has no such mode, and they inherit the access list of their folder. Keep the database under your user profile.
- There are no stop signals. Closing or killing the process ends it at once; a turn waiting in the debounce window is kept in SQLite and processed after a restart.
- Only `sync-canonical` sets a UTF-8 locale; non-ASCII paths passed to other commands (`--db`, `--data-dir`, `--out`, or `USERPROFILE`) depend on the Windows code page unless system-wide UTF-8 is enabled.

## Contributing & Security

- Read [CONTRIBUTING.md](CONTRIBUTING.md) and our [Code of Conduct](CODE_OF_CONDUCT.md) before opening a Pull Request.
- Ask questions or share ideas in [GitHub Discussions](https://github.com/creditbird/nep/discussions), or track changes in [CHANGELOG.md](CHANGELOG.md).
- Report security issues privately following [SECURITY.md](SECURITY.md).

## License

Dual-licensed under either the [Apache License, Version 2.0](LICENSE-APACHE) or the [MIT License](LICENSE-MIT), at your option. See [NOTICE](NOTICE) for attribution details.

# Changelog

All notable changes to **NEP** will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.3.2] - 2027-01-01

### Added
- Releases include a Windows `x86_64` binary, `nepd-x86_64-windows.exe`. It needs a CPU with AVX and three DLLs that Windows does not include; the README says where to get them (#21).

### Changed
- With `NEP_FORCE_ENTITY` set, `import` stores everything under the pinned entity, whatever `--entity` or the file says. A file with several entities is merged into that one: a fact they share is kept once, and the last summary in the file replaces the entity's current one (#81).
- With `NEP_FORCE_ENTITY` set, `export` and `status` cover only the pinned entity's data, so such an export is not a full backup of the database (#81).

### Fixed
- One-shot CLI commands and `nepd hook` now honor `NEP_FORCE_ENTITY`. On an invalid value, CLI commands exit with code 2; `nepd hook` prints `{}`, warns on stderr and exits 0 (#81).
- `memory_list_entities` on a pinned server returns only the pinned entity (#81).
- The `x86_64-windows` build of `nepd` now starts and runs on Windows. It imported 28 functions that Windows does not export. CI runs the smoke test and feature checks on `windows-latest` (#21).

### Known limitations
- The Windows binary is not code-signed and is tested only on GitHub's `windows-latest` runner. The README lists the features CI does not cover there and the differences from Linux (#21).
- The limitations listed under 0.3.0 still apply, except that Windows is now supported as described above.

## [0.3.1] - 2027-01-01

### Added
- `nepd serve` and `nepd mcp` accept `--force-entity <id>` and `NEP_FORCE_ENTITY` (the flag wins). Every tool call that takes an `entity_id` then uses the pinned entity, whatever the client sends, including `*`. An empty or invalid value stops startup with exit code 2 (#79).

### Changed
- Ranking of `episodic` and `working` memories now ages them from their creation time, so a recall hit no longer resets their decay, and the access boost is capped at 1.15 for both. `episodic` decay is also bounded: it never drops below 0.90 (#78).
- `preference` decay is now bounded at 0.90 too, so a preference does not rank below an `episodic` memory of the same age, relevance and access count. Its rate (0.005 per day) and its anchor (last access) are unchanged. A preference nobody has used for a year now keeps 0.916 of its score instead of 0.161 (#78).
- For `libnep_core` callers: `nep_score_final` now reads the creation time (unix seconds) from slot 6 of each candidate; 0 falls back to the last access time (#78).

### Fixed
- Recall no longer crashes with an illegal instruction on x86-64 CPUs without FMA3. The `x86_64` build still needs AVX.
- `nepd recall` now ranks with the current time, so its order matches HTTP and MCP (#78).

### Known limitations
- `NEP_FORCE_ENTITY` covers `nepd serve` and `nepd mcp` only. CLI commands and `nepd hook` ignore it, so pass `--entity <id>` to hooks. On a pinned server, `memory_list_entities` still lists every entity, without their content (#81).
- The limitations listed under 0.3.0 still apply.

## [0.3.0] - 2026-12-28

### Changed
- Upgraded `nepd serve`'s HTTP/1.1 wire parser and event loop to `Enzy` (`enzy_wire` + `enzy_reactor`), adding support for `Transfer-Encoding: chunked`, `Expect: 100-continue`, non-blocking response writes, dedicated `/health` request slots, and unified wakeup handling for background workers (#71).
- `nepd serve` follows the HTTP/1.1 rules more strictly and now refuses some requests it used to accept: unencoded non-ASCII characters in the URL (`400`; percent-encode them, for example `/v1/context/kh%C3%A1ch-1`), an HTTP/1.1 request without `Host` or with two (`400`), more than 64 header lines (`431`), and an `Expect` other than `100-continue` (`417`) (#71).
- Requests refused before they reach an endpoint get a more specific status where there is one (`413`, `414`, `417`, `431`, `501`, `505`) and an error body of the form `{"error":{"code":"payload_too_large","message":"Payload too large"}}`. This includes a body over the size limit, which is unchanged at 507904 bytes. Errors from the endpoints themselves keep the form `{"error":"not_found","status":404}` (#71).
- `nepd serve` can work on more requests at once and uses more memory under load: after a mixed workload in our test, 35 MB of resident memory instead of 26 MB. Idle use is about the same, 7 MB (#71).

### Fixed
- Stopping `nepd serve` no longer cuts off a large answer that a slow client is still reading, even when the client has already sent its next request. Answered connections stay open until the client closes them, for 1 second at most, so a stop can take that much longer (#71).
- With an LLM configured, acknowledged turns (`202` / MCP `"status":"accepted"`) are no longer lost if `nepd` stops, is killed, closes early on MCP stdio, fills the in-memory debounce buffer, or hits an LLM or writer error. Each turn is recorded in a separate `extract_pending` table in the same SQLite transaction as its `episodes` row before entering the debounce queue, claimed atomically before calling the LLM, and cleared atomically when extracted facts commit (or when the LLM returns a valid empty answer). Failed calls retry with exponential backoff over more than 24 hours (up to 31 attempts; abandoning logs one line to stderr without conversation content), and `--data-dir` discovers pending turns as tenants are opened. Upgrading an existing database leaves `extract_pending` empty so old episodes are not sent to the LLM (#73).

### Known limitations
- The 5-second limit is when `nepd` asks to exit. A thread waiting inside the kernel for a slow disk can delay the actual end: with writes throttled to 500 kB/s, the process was gone after 6.3 seconds, still with status 0 (#70).
- The other limitations listed under 0.2.3 still apply, except the one about `SIGALRM` on slow storage.

## [0.2.4] - 2026-12-27

### Fixed
- Stopping `nepd serve` or `nepd mcp` on slow storage no longer ends with `SIGALRM` while final WAL checkpoints are still running: a watchdog thread ends the process with status 0 at the 5-second stop deadline, whichever thread is stuck, and the background checkpoint thread stops after at most one in-progress checkpoint. SQLite recovers any WAL left behind on the next open (#70).

### Known limitations
- The 5-second limit is when `nepd` asks to exit. A thread waiting inside the kernel for a slow disk can delay the actual end: with writes throttled to 500 kB/s, the process was gone after 6.3 seconds, still with status 0 (#70).
- With an LLM configured, a turn never becomes a memory if `nepd` stops while the turn is still in the debounce window (30 seconds of silence or 6 messages), or if the LLM call for it fails. There is no retry and nothing is logged; the text stays in the `episodes` table. Calling `POST /v1/flush` before stopping avoids the first case (#73).
- The other limitations listed under 0.2.3 still apply, except the one about `SIGALRM` on slow storage.

## [0.2.3] - 2026-12-26

### Fixed
- The PII guard also rejects a backticked `bearer` token wrapped in brackets, quotes or emphasis marks (#60). A git SHA or UUID written that way right after `bearer` is now rejected too, as the plain backticked form already was.
- Saves made faster than the embedder keeps up are no longer left without an embedding: pending embeddings now wait in an in-memory queue (up to 16384; anything beyond is logged), `nepd mcp` finishes them before exiting, and failed embeddings are logged. The queue is not persisted; see the shutdown entry below (#50).
- Stopping has a time limit and reports what it gave up on. On `SIGTERM` or `SIGINT`, `nepd serve` now stops accepting connections, finishes the requests in progress and the queued embeddings for up to 5 seconds, closes its databases, and exits; `nepd mcp` does the same on either signal or when its input ends. Embeddings still unfinished at the limit are dropped and counted on stderr as `nepd: exiting with unfinished embeds=N`; those memories stay searchable by text only. As a last resort `SIGALRM` ends a process that is still running 7 seconds after it began to stop, which can happen on slow storage (see the known limitations). Sessions waiting for LLM extraction are still discarded on stop (#64).
- Content-only saves no longer slow down as an entity grows: the duplicate lookup uses a partial index on the text of active facts, created on the next open of an existing database. Databases with many such facts grow by about 23-28% (#35).
- The server's write-ahead log is bounded: a long-running reader that blocks checkpoints can no longer fill the disk. Above 384 MiB the writer tries to restart the WAL without waiting; above 512 MiB, while that is not possible, it rejects write operations to that tenant with `503`. A restarted WAL shrinks to 64 MiB on the next write. CLI commands are not rejected (#51).
- Saves in `nepd serve` no longer wait for most checkpoint syncs: a background thread checkpoints each open tenant database about every 100 ms, and the writer checkpoints only once the write-ahead log passes 64 MiB. Each open tenant database uses one more connection, the log normally grows to 64 MiB or more instead of a few MiB, and stopping the server waits for the writer thread. CLI commands are unchanged (#51).

### Known limitations
- Under a continuous stream of saves, individual saves can still stall for more than a second. This was rarer than before in our longer test runs; shorter runs showed no difference. Recalls made during such a stream can be slower than before (#51).
- One very large transaction can take the write-ahead log past 512 MiB until the log restarts (#51).
- Several processes writing to one database at full speed can also take the log past 512 MiB and cause `503`. Processes older than 0.2.3 do not apply the limit, so restart all of them after upgrading (#51).
- On slow storage, stopping can take longer than 5 seconds, because it waits for the checkpoint in progress. After 7 seconds `SIGALRM` ends the process, which systemd reports as a failed stop. No acknowledged save was lost in our tests (#70).
- macOS support is partial: no binary is published, only a smoke test runs, and outbound connections (LLM extraction, embeddings, Qdrant, the CLI's running-server probe) are not ported (#25).
- Windows is not supported and no Windows binary is published: the cross-built executable exits at launch with `0xC0000139` (#21).

## [0.2.2] - 2026-12-24

### Added
- CI builds and runs the full E2E suite and a smoke test on a native Linux `aarch64` runner (#48).
- CI builds NEP on a `macos-latest` (Apple Silicon) runner and runs a smoke test: `--version`, save and recall, `sync-canonical`, and `serve --data-dir` (#25).
- CI checks the imported symbols of the macOS and Windows cross-builds, not only their file format (#21).

### Fixed
- On Linux `aarch64`, `sync-canonical` failed and `serve --data-dir` did not start, because `x86_64` `openat` flags and `struct stat` layout were used. The published 0.2.1 `nepd-aarch64` is affected (#48).
- With an embedder configured, memories saved through MCP `memory_save` (`POST /mcp` and `nepd mcp`) are now embedded, like those saved through `/v1/ingest` (#37).
- MCP `memory_recall` returns the top-ranked hits that fit instead of `response_too_large` when stored content is long (#36).
- `nepd import --format agentmemory` no longer closes a current record, or a memory created from an imported session, when the export is imported again (#39).
- The PII guard rejects fewer ordinary notes that mention a backticked `bearer`, and now catches bearer tokens in Python f-strings, YAML block scalars, concatenated string literals, after a non-breaking space and in quotes. Some placeholder exemptions are narrower (#23).
- The PII guard no longer misses a single-case hex token after a bare backticked `bearer` when sentence dots follow it inside the backticks (#49).
- `nepd connect claude-code` recognises hand-written hooks (extra spaces, a binary path, redirections, chained commands) and keeps shell syntax after `--db` / `--format` when upgrading them; hooks it cannot rewrite safely are reported as `unchanged` (#22).
- `nepd connect codex` accepts a `config.toml` with escaped keys that do not concern NEP (#22).
- `nepd connect` treats a quoted `nepd` path as the same hook instead of adding a second one (#52).
- `nepd connect` updates every managed hook on an event, and a command that only mentions the hook (`echo`, a comment) no longer prevents installing it (#55).
- `nepd connect` warns, naming the config file, event and hook position (never the command), when an event has several NEP hooks or when the hook also sits in quoted text handed to another program (`ssh`, `trap`, `echo … | sh`, …). Nothing is removed. A Claude Code hook event is reported as `written`, not `unchanged`, when its managed hook changed next to a custom one (#57).
- A macOS build from source now uses Darwin libc symbols, constants and struct layouts; the previous `aarch64-macos` executable imported symbols that `libSystem` does not provide (#25).

### Known limitations
- macOS support is partial: no binary is published, only a smoke test runs, and outbound connections (LLM extraction, embeddings, Qdrant, the CLI's running-server probe) are not ported (#25).
- Windows is not supported and no Windows binary is published: the cross-built executable exits at launch with `0xC0000139` (#21).
- Content-only saves slow down as one entity grows (#35).
- When more tenants than `--tenant-pool-size` save concurrently, some records are stored without an embedding and nothing reports it (#50).
- Under a continuous stream of saves, individual calls occasionally stall for 0.1 to 3 seconds (#51).
- The PII guard misses a bearer token wrapped in brackets, quotes or emphasis marks around the backticks (#60).

## [0.2.1] - 2026-12-24

### Added
- Without an LLM, `content` saved with no `facts` is now stored as `episodic` fact(s), recallable at once, instead of only an episode; text over 8192 bytes is split, identical content is not stored twice (#29).
- Recall across entities: `entity_id` `"*"` on `POST /v1/recall`, MCP `memory_recall` and `nepd recall` (also `--all-entities`); every hit reports its real `entity_id` (#28).
- `nepd import --entity <id>` stores every record under one entity (#27).
- `nepd import` imports agentmemory `lessons`, and prints per-type counts (`counts`), every skipped record with its reason (`skipped_records`) and the record types it does not import (`not_imported`). PII rejections name the record id and the rule, never the text (#27).
- `nepd import --format agentmemory --pii-allow-ids <file>`: reviewed source ids pass the PII rules and are counted as `pii_allowed`; off by default, and a bad list writes nothing (#27).

### Changed
- Writes (ingest, save, feedback, invalidate, flush, import, hooks) now reject `entity_id` `"*"`; JSON recall hits include `entity_id` (#28).

### Fixed
- `nepd save` rejects an entity id that starts with `--`, so a mistyped option is no longer stored as an entity (#26).
- `scripts/install.sh` names the detected platform instead of reporting every unsupported one as Windows (#26).
- `benchmarks/longmemeval/prepare.ts` checks the dataset sha256 before parsing it (#26).
- READMEs list all 8 MCP tools, `install.sh` and the CLI subcommands, and state that the macOS and Windows build targets are compile checks only (#26).
- `nepd import` of agentmemory 0.9.16 exports keeps `createdAt`; records with `isLatest: false` are stored as closed (`valid_until`) instead of coming back as current; every session is imported, falling back to `firstPrompt` (#27).
- Imported sessions are stored as an episode plus a linked `episodic` memory, so `recall` and `export` return them; each is counted once, under `sessions` (#27).
- A second import of the same file creates no duplicates, and closes records that were superseded since the first run (#27).
- `nepd import` no longer lets a superseded record hide its replacement when both have the same entity, text and creation second and are in the same file (#27).
- `nepd import` exits 1 with `"status":"error"` when the database refuses a write (#27).
- `nepd recall --limit N` was ignored and always returned up to 8 results (#34). The MCP schema, `--help` and READMEs now state the real cap: 30 results without an embedder, 60 with one.

### Known limitations
- Content-only saves slow down as one entity grows, because the duplicate lookup scans its active facts (#35).
- MCP `memory_recall` can return `response_too_large` for long stored content; a lower limit or `POST /v1/recall` works (#36).
- With an embedder configured, memories saved through `/mcp` are not embedded; they are recallable by full text only (#37).
- Importing another agentmemory export into a database that already has data can close a current record (#39). Importing that same file again usually restores it; the exception is a session memory with the same entity, content and creation second as a superseded memory.

## [0.2.0] - 2026-12-24

### Added
- Closed-loop `nepd hook on-stop`: forwards new turns to a running server (`--server` / `NEP_SERVER_URL`) or stores a working-tier memory locally (#11).
- `nepd hook --format claude|codex` selects the Claude Code or Codex output format (default `agy`, also `NEP_HOOK_FORMAT`) (#11).
- Optional batched `Sq8` fast-scan with exact rerank on recall (`--sq8-fast-scan-threshold` / `NEP_SQ8_FAST_SCAN_THRESHOLD`); off by default (`0`) (#11).
- CLI subcommands `init`, `connect`, `status`, `doctor`, `recall`, `save`, `export` and `import`, including migration from `agentmemory` JSON exports (#12).
- MCP tools `memory_list_entities`, `memory_sync_canonical` and `memory_flush` (8 tools in total); `entity_id` is now optional (#12).
- Multi-agent skill and config templates in `plugins/nep/`, and a checksum-verifying installer, `scripts/install.sh` (#12).
- Reproducible LongMemEval-S retrieval benchmark; methodology and results are in [`benchmarks/LONGMEMEVAL.md`](benchmarks/LONGMEMEVAL.md) (#13).

### Removed
- No Windows executable is published: the `x86_64-windows` build imports symbols that `ucrtbase.dll` does not provide, so Windows is not supported yet ([#21](https://github.com/creditbird/nep/issues/21)).
- No macOS executable is published: the `aarch64-macos` build imports Linux-only symbols that `libSystem` does not provide, so macOS is not supported yet ([#25](https://github.com/creditbird/nep/issues/25)). This release ships binaries for Linux `x86_64` and `aarch64`.

### Fixed
- `nepd connect claude-code` writes `--format claude` in its hook commands and upgrades older NEP hooks in place, keeping user-added arguments.
- `nepd connect codex` leaves multi-line TOML strings alone and refuses keys spelled with `\u` escapes.
- `nepd hook on-stop`: a failed `--server` forward no longer corrupts the inline message saved locally, and reports HTTP status, SSRF block, bad URL or unreachable (claude/codex: `systemMessage`).
- Tool-result lines no longer cut the user prompt out of the last turn.
- PII is scanned before truncation and also on `session_id` / `entity_id`.
- `http://localhost` is forwarded over IPv4.

### Security
- `nep_guard::scan_pii` now flags `Authorization: Bearer <token>` headers and PEM private key block headers (#17).
- The bearer check also covers header setters (`set("Authorization", "Bearer ...")`), backtick-wrapped tokens and folded header lines, flags Stripe `sk_live_` / `rk_live_` keys, and no longer rejects placeholders such as `YOUR_TOKEN` (#19).

### Documentation
- Redesigned `README.md` for quick onboarding and added `README.vi.md`.
- Added open-source community health files (`CONTRIBUTING.md`, `CODE_OF_CONDUCT.md`, `SECURITY.md`, `NOTICE`, `CHANGELOG.md`, and GitHub Issue/PR templates).

## [0.1.0] - 2026-12-23

### Added
- **Core `CAP_NONE` Algorithms**: UTF-8 Vietnamese diacritics normalizer (`đ`/`Đ -> d`), `O(N)` Byte-DFA query router, `dot8` `RegionColumn f64x8` SIMD cosine & `Sq8` vector decoder, hybrid RRF (`k=60`) + Hebbian + EMA + 4-tier exponential decay scorer with deterministic tie-breaking, and PII/Luhn/API-key/JWT + XML anti-injection guardrails (`102/102` bit-exact `Tier 0 == Native AOT` checks).
- **Bi-Temporal SQLite Storage & HTTP API**: SQLite `WAL` + `FTS5` schema, dedicated single-writer task (`TaskSpawn` + bounded MPMC channel + `ChanBindEventfd`, `0% SQLITE_BUSY`), `GET /health`, `GET /v1/context/{entity_id}`, `POST /v1/recall`, `POST /v1/ingest`, `POST /v1/flush`, `POST /v1/feedback`, `POST /v1/invalidate`, 1-hop `memory_edges`, and `nepd sync-canonical` (SHA-256 read-only Markdown policy sync).
- **Async Extraction & Multi-Tenancy**: Sliding-window debounce queue (`30 s` / `6` messages / `session_end`), 1-call structured LLM extractor (OpenAI-compatible & Gemini), HTTP/TLS embedding client (Ollama / OpenAI / Gemini) with SSRF guards, secret zeroization, circuit breaker & offline FTS5 fallback, and multi-tenant LRU SQLite WAL pool (`--data-dir`, `X-Tenant-Id`).
- **MCP Server, CLI Hooks, Qdrant & C-ABI**: Dual-transport MCP server (`nepd mcp` over `stdio` and `POST /mcp` Streamable HTTP, 5 tools), CLI lifecycle hooks (`nepd hook session-start|pre-invocation|on-stop`) with ready-made plugin in `plugins/nep/`, optional Qdrant REST adapter, `RLFX v1` C-ABI shared library (`libnep_core.so` + `nep_core.h`, `83/83` boundary checks), and 4-target AOT release binaries (`x86_64`, `aarch64`, `aarch64-macos`, `x86_64-windows`).

[Unreleased]: https://github.com/creditbird/nep/compare/v0.3.2...HEAD
[0.3.2]: https://github.com/creditbird/nep/compare/v0.3.1...v0.3.2
[0.3.1]: https://github.com/creditbird/nep/compare/v0.3.0...v0.3.1
[0.3.0]: https://github.com/creditbird/nep/compare/v0.2.4...v0.3.0
[0.2.4]: https://github.com/creditbird/nep/compare/v0.2.3...v0.2.4
[0.2.3]: https://github.com/creditbird/nep/compare/v0.2.2...v0.2.3
[0.2.2]: https://github.com/creditbird/nep/compare/v0.2.1...v0.2.2
[0.2.1]: https://github.com/creditbird/nep/compare/v0.2.0...v0.2.1
[0.2.0]: https://github.com/creditbird/nep/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/creditbird/nep/releases/tag/v0.1.0

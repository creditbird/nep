# Contributing to NEP

Thank you for your interest in contributing to **NEP** (`nepd`)!

NEP is a single-binary, bi-temporal AI memory engine written in **100% pure [Rul](https://github.com/rul-lang/rul)** (`.rul` / `.rl`, v1.3.3+). Every contribution must keep the binary small, statically verified, and safe to run locally.

## Where to Start

- **Questions & Ideas**: Start a thread in [GitHub Discussions](https://github.com/creditbird/nep/discussions).
- **Bug Reports**: Use the [Bug Report](https://github.com/creditbird/nep/issues/new?template=bug_report.yml) form with reproduction steps and `nepd --version` output.
- **Feature Requests**: Use the [Feature Request](https://github.com/creditbird/nep/issues/new?template=feature_request.yml) form.
- **Security Issues**: Do **not** open a public issue. Follow [SECURITY.md](SECURITY.md) to report privately.

## Engineering Invariants

1. **100% Pure Rul (`.rul` / `.rl`)**: Do not add Rust (`.rs` / `Cargo.toml`) or other compiled language runtime dependencies to `src/`. (C is permitted only for C-ABI test harnesses under `tests/cabi/`.)
2. **Static Region Budget (`<= 60 / 64`)**: Linked `build/nepd.rl` must stay within the build budget (`<= 60` regions, hard Rul static limit `64`). Reuse existing scratch buffers rather than adding duplicate regions.
3. **Least-Privilege Capability Isolation**: All parsers, normalizers, query routers, SIMD math, scoring, and guardrails belong under `src/core/` with `cap NONE (0x0)` and explicit `LoopBound` witnesses.
4. **Fail-Closed & Zero Silent Error Swallowing**: Boundary errors, malformed JSON/HTTP payloads, PII matches, SSRF attempts, and SQLite errors must return explicit status codes—never silently ignore errors or trap the host process.
5. **Bit-Exact Differential Parity**: Every `CAP_NONE` core change must include assertions in `tests/core_diff_test.rul` passing `Tier 0 == Native AOT` via `./scripts/build.sh test-core`.

## Local Development Workflow

1. Fork and clone the repository:
   ```bash
   git clone https://github.com/<your-username>/nep.git
   cd nep
   ```
2. Create a feature or fix branch:
   ```bash
   git checkout -b feat/your-change
   ```
3. Run the full verification pipeline before opening a Pull Request:
   ```bash
   export RUL_STDLIB=/path/to/rul/stdlib
   export RUL_EXT=/path/to/rul-ext
   export RUL_ENZY=/path/to/enzy

   ./scripts/build.sh check      # O(N) static verification of all .rul modules
   ./scripts/build.sh test-core  # Tier 0 == Native AOT bit-exact differential suite
   ./scripts/build.sh build      # Link, enforce region budget & compile build/nepd
   ./scripts/build.sh e2e        # HTTP, MCP, CLI hooks & latency integration suite
   ./scripts/build.sh shared     # C-ABI shared library & 83-check boundary harness
   ```

## License

Unless you explicitly state otherwise, any contribution intentionally submitted for inclusion in NEP (as defined in the Apache-2.0 license) shall be dual-licensed under both the [MIT License](LICENSE-MIT) and the [Apache License, Version 2.0](LICENSE-APACHE), without any additional terms or conditions.

#!/usr/bin/env bash
# One command: build nepd, fetch + embed LongMemEval-S, run every configuration, render tables.
# The agentmemory baseline runs only when AGENTMEMORY_DIR points at an agentmemory source checkout.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
[[ -n "${NEPD_BIN:-}" ]] || ../../scripts/build.sh build
bun install
bun prepare.ts
for config in nep-fts5 nep-hybrid-f32 nep-hybrid-sq8 nep-hybrid-sq8-fast-scan nep-hybrid-f32-first-chunk; do
  bun run_nep.ts "$config"
done
if [[ -n "${AGENTMEMORY_DIR:-}" ]]; then
  bun run_agentmemory.ts bm25
  bun run_agentmemory.ts hybrid
fi
bun report.ts

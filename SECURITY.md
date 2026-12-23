# Security Policy

## Supported Versions

Security updates are applied to the latest release on the `main` branch:

| Version | Supported |
| :--- | :--- |
| `0.1.x` (`main`) | Yes |

## Scope

We treat the following classes of bugs in **NEP** (`nepd` and `libnep_core`) as security vulnerabilities:

- **Guardrail & Prompt-Injection Bypasses (`src/core/guardrails.rul`)**: PII, credit card numbers (Luhn), API keys, or JWTs bypassing storage filters, or unescaped XML/control characters breaking `<entity_memory_context>` data-only framing.
- **Tenant Isolation & Authorization Escapes (`src/server/tenant_pool.rul`, `src/core/bitemporal.rul`)**: Cross-tenant or cross-entity reads, overwrites, invalidations, or path/symlink escapes outside `--data-dir` or `--dir`.
- **SSRF & Secret Leakage (`src/server/extractor.rul`)**: Bypassing cloud metadata / private IP blocks, CRLF header injection, or API key leakage in logs or unzeroized buffers.
- **Filesystem & Hook Path Traversal (`src/core/canonical.rul`, `src/bin/hook.rul`)**: Symlink traversal or arbitrary file reads via `nepd sync-canonical` or `nepd hook on-stop`.
- **Parser DoS, HTTP Smuggling, SQL Injection & C-ABI Boundary Escapes**: Crafted HTTP, JSON-RPC/MCP, or `libnep_core` inputs causing out-of-bounds traps, host crashes, connection exhaustion, or SQL injection.

## Reporting a Vulnerability

**Please do NOT report security vulnerabilities through public GitHub Issues or Discussions.**

Report privately through one of these channels:

1. **GitHub Private Vulnerability Reporting (Preferred)**:
   Submit a private advisory at [https://github.com/creditbird/nep/security/advisories/new](https://github.com/creditbird/nep/security/advisories/new).
2. **Direct Maintainer Email**:
   Email **Tran Trong Tri (Tymon Tran)** at `tymon3568@gmail.com` with subject `[NEP SECURITY] <brief summary>`.

Please include reproduction steps, affected endpoint/command/C-ABI symbol, and `nepd --version` output.

## Response Timeline

- **Initial acknowledgment**: within 48 hours.
- **Triage & coordinated fix**: within 7 days for critical vulnerabilities, followed by a security release and advisory credit.

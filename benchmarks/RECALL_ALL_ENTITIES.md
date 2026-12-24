# Recall across entities (`entity_id` `"*"`): latency

Synthetic store: 3,400 facts with 768-dimension vectors in 300 entities (one entity holds 566 facts, the rest 9 or 10 each). 500 requests per row over one keep-alive HTTP connection, `top_k = 8`, client-side timing, query vectors sent in the request (no embedder time included). Linux x86_64, release build with Rul 1.3.2, on a shared developer machine (load average about 5-8). Measured while [#28](https://github.com/creditbird/nep/issues/28) was being developed (merged as `520776a`, before 0.2.1); not re-run for this release.

```bash
python3 benchmarks/recall_all_entities.py build/nepd --baseline <older nepd> [--codec sq8] [--fast-scan 1]
```

## f32 vectors, range over 3 runs

| Retrieval | Scope | p50 ms | p95 ms |
|---|---|---|---|
| FTS5 only | all entities | 5.6 - 6.4 | 7.4 - 8.3 |
| FTS5 only | one entity, 9 facts | 3.1 - 3.4 | 4.5 - 4.6 |
| FTS5 only | one entity, 9 facts, before this change | 3.0 - 3.8 | 4.2 - 5.6 |
| FTS5 only | one entity, 566 facts | 4.1 - 4.5 | 5.1 - 8.0 |
| FTS5 only | one entity, 566 facts, before this change | 3.9 - 4.2 | 4.9 - 6.2 |
| FTS5 + vector | all entities | 114 - 133 | 141 - 173 |
| FTS5 + vector | one entity, 9 facts | 3.5 - 4.4 | 4.7 - 5.7 |
| FTS5 + vector | one entity, 9 facts, before this change | 3.5 - 4.5 | 4.9 - 6.0 |
| FTS5 + vector | one entity, 566 facts | 23.6 - 27.9 | 29.4 - 37.5 |
| FTS5 + vector | one entity, 566 facts, before this change | 24.0 - 27.1 | 27.2 - 28.9 |

"Before this change" is `main` at `f8b42e5`, built with the same toolchain.

## sq8 vectors, one run, all entities, FTS5 + vector

| Scan | p50 ms | p95 ms |
|---|---|---|
| scalar (default) | 110 | 134 |
| fast scan (`--sq8-fast-scan-threshold 1`) | 131 | 151 |

## Reading the numbers

Single-entity recall is unchanged within run-to-run noise. Recall across entities costs about the same as before with full-text search only. With vectors it is a linear scan of every stored vector of the tenant, so latency grows with store size (about 35-40 us per 768-dimension f32 vector here). The optional Qdrant adapter is not used for `"*"`; the local scan is used instead.

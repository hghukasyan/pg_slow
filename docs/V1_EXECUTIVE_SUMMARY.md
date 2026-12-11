# Executive summary — pg_slow 1.0.0

**Verdict: READY_FOR_V1_0_0_RELEASE**

pg_slow 1.0.0 freezes the 0.9.0 RC functionality as a stable public contract. No new major diagnostics were added. Mandatory PostgreSQL 14–18 installcheck evidence exists via GitHub Actions on the RC revision; local 17/18 installcheck (11 suites) and fresh≡upgrade drift pass on the 1.0.0 packaging. Security remains INVOKER-only with snapshot ownership and historical query-text redaction.

**Not claimed:** zero overhead, unlimited scale, automatic root cause, app-TPS certification in this pass, or third-party security certification.

**Artifacts:** `dist/pg_slow-1.0.0.tar.gz` + `.sha256`  
**Do not push/tag/publish without explicit maintainer authorization.**

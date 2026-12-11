# Post-v1.0 development policy

Prioritize:

1. Bug reports and correctness defects
2. Security fixes
3. Compatibility with new PostgreSQL major versions
4. Diagnostic accuracy / false-positive reduction
5. Performance regressions
6. Documentation
7. External user feedback

Do **not** immediately start a large feature release.

Future features require real usage evidence and maintainability review. Public API changes follow `docs/VERSIONING.md`.

Out of scope unless separately justified: C extensions, AI diagnosis, auto-remediation, background workers, continuous collectors, dashboards, Prometheus exporters, hosted services.

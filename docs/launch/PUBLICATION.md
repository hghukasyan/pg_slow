# Publication checklist — pg_slow v1.0.3

**Do not run these until READY_FOR_PUBLICATION and you intend to publish.**

## Build identity (fill from provenance after archive build)

```sh
git checkout main
git status --porcelain   # must be clean except ignored paths
./scripts/make_release_archive.sh
cat dist/pg_slow-1.0.3.tar.gz.provenance.txt
# Expect version=1.0.3 and matching sha256 file
```

| Item | Source |
|---|---|
| Commit | `git_commit=` in provenance |
| Version | `1.0.3` |
| Archive | `dist/pg_slow-1.0.3.tar.gz` |
| SHA-256 | `dist/pg_slow-1.0.3.tar.gz.sha256` |

## Tag (annotated)

```sh
git rev-parse HEAD   # must match provenance git_commit
git tag -a v1.0.3 -m "$(cat <<'EOF'
pg_slow 1.0.3

Corrective security/correctness release. No new diagnostics.
EOF
)"
git push origin main
git push origin v1.0.3
```

## GitHub release

Mark **v1.0.3** as latest. Older **v1.0.0** remains affected/outdated — see `docs/launch/SECURITY_UPGRADE_NOTICE.md`.

```sh
gh release create v1.0.3 \
  dist/pg_slow-1.0.3.tar.gz \
  dist/pg_slow-1.0.3.tar.gz.sha256 \
  --title "pg_slow 1.0.3" \
  --notes-file docs/launch/GITHUB_RELEASE.md
```

## PGXN

See `docs/launch/PGXN.md`.

## Announcements

- LinkedIn: `docs/launch/LINKEDIN.md`
- Show HN: `docs/launch/HACKER_NEWS.md`
- Upgrade notice: `docs/launch/SECURITY_UPGRADE_NOTICE.md`

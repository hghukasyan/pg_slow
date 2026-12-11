# Publication checklist — pg_slow v1.0.3

**Do not run these until READY_FOR_PUBLICATION and you intend to publish.**

## Identity

| Item | Value |
|---|---|
| Commit | `435fb72ad8c6bf63a90bbf6659b99e3e981b9d46` |
| Version | `1.0.3` |
| Archive | `dist/pg_slow-1.0.3.tar.gz` |
| SHA-256 | `8e5900eecef03cd2f9f771269dac375fb4d65d0dd3e5496148da7add4d7d94a0` |

## Optional: commit regenerated checksum + launch drafts

```sh
git add dist/pg_slow-1.0.3.tar.gz.sha256 RELEASE_NOTES_1.0.3.md docs/launch/
git status
git commit -m "$(cat <<'EOF'
Record 1.0.3 release archive checksum and publication drafts.

EOF
)"
git push origin main
```

## Tag (annotated)

```sh
git checkout main
git pull --ff-only
git rev-parse HEAD   # must be 040a3e1… or the follow-up commit above
git tag -a v1.0.3 -m "$(cat <<'EOF'
pg_slow 1.0.3

Corrective security/correctness release. No new diagnostics.
EOF
)"
git push origin v1.0.3
```

## GitHub release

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

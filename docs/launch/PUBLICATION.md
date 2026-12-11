# Publication checklist — pg_slow v1.0.3

**Do not run these until READY_FOR_PUBLICATION and you intend to publish.**

## Identity

| Item | Value |
|---|---|
| Commit | `040a3e1ce0ff7dc842cfd85732e618524cd0b6fc` |
| Version | `1.0.3` |
| Archive | `dist/pg_slow-1.0.3.tar.gz` |
| SHA-256 | `0ae27b1b5f6bf1af7af6ecc8603a3d75c3cb707265396cf4958cb690c66436ef` |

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

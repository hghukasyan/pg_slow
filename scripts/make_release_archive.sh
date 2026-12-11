#!/usr/bin/env bash
# Build a release tarball from an exact Git revision (default: HEAD).
# Content comes only from that revision via git archive (not the working tree).
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

REV_INPUT="${1:-HEAD}"
REV=$(git rev-parse --verify "${REV_INPUT}^{commit}")
SHORT=$(git rev-parse --short "$REV")

# Ignore dist/ checksum churn from prior builds; everything else must match REV.
DIRTY_TRACKED=$(git diff-index --name-only "$REV" -- . ':!dist/' || true)
DIRTY_UNTRACKED=$(git ls-files --others --exclude-standard | grep -v '^dist/' || true)
if [[ -n "$DIRTY_TRACKED$DIRTY_UNTRACKED" ]]; then
  if [[ "${ALLOW_DIRTY:-0}" != "1" ]]; then
    echo "error: working tree is dirty relative to ${SHORT} (excluding dist/)." >&2
    echo "Commit or stash changes, or set ALLOW_DIRTY=1 to archive that revision anyway" >&2
    echo "(archive content still comes only from the Git tree; uncommitted edits are omitted)." >&2
    [[ -n "$DIRTY_TRACKED" ]] && printf 'tracked:\n%s\n' "$DIRTY_TRACKED" >&2
    [[ -n "$DIRTY_UNTRACKED" ]] && printf 'untracked:\n%s\n' "$DIRTY_UNTRACKED" >&2
    exit 1
  fi
  echo "warning: dirty working tree; archiving Git revision ${SHORT} only" >&2
fi

# Version from the selected revision's control file
VERSION=$(git show "${REV}:pg_slow.control" | grep default_version | sed -E "s/.*'([^']+)'.*/\1/")
if [[ -z "$VERSION" ]]; then
  echo "error: could not read default_version from ${SHORT}:pg_slow.control" >&2
  exit 1
fi

# Required packaging members at that revision (version-generic)
for path in \
  pg_slow.control \
  META.json \
  Makefile \
  "sql/pg_slow--${VERSION}.sql"
do
  if ! git cat-file -e "${REV}:${path}" 2>/dev/null; then
    echo "error: missing required path at ${SHORT}: ${path}" >&2
    exit 1
  fi
done

mkdir -p "$ROOT/dist"
PREFIX="pg_slow-${VERSION}"
OUT="$ROOT/dist/pg_slow-${VERSION}.tar.gz"
export COPYFILE_DISABLE=1

# Deterministic package: git archive (honors .gitattributes export-ignore) | gzip -n.
# Pin mtime so checksum-only commits (export-ignored dist/) do not change the tarball.
# Archive the tree OID so packaging is content-addressed for exportable paths.
TREE=$(git rev-parse "${REV}^{tree}")
if git archive -h 2>&1 | grep -q -- '--mtime'; then
  git archive --format=tar --prefix="${PREFIX}/" --mtime='2026-12-10 19:00:00' "$TREE" \
    | gzip -n > "$OUT"
else
  git archive --format=tar --prefix="${PREFIX}/" "$TREE" | gzip -n > "$OUT"
fi

SUM="$ROOT/dist/pg_slow-${VERSION}.tar.gz.sha256"
(
  cd "$ROOT"
  shasum -a 256 "dist/pg_slow-${VERSION}.tar.gz" | awk '{print $1"  dist/pg_slow-'"${VERSION}"'.tar.gz"}' \
    | tee "$SUM"
)

{
  echo "version=${VERSION}"
  echo "git_commit=${REV}"
  echo "git_commit_short=${SHORT}"
  echo "built_at_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "sha256=$(awk '{print $1}' "$SUM")"
} > "$ROOT/dist/pg_slow-${VERSION}.tar.gz.provenance.txt"

echo "Wrote dist/pg_slow-${VERSION}.tar.gz from ${SHORT}"
echo "Provenance: dist/pg_slow-${VERSION}.tar.gz.provenance.txt"

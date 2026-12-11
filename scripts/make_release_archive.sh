#!/usr/bin/env bash
# Build a release tarball from an exact Git revision (default: HEAD).
# Does not package the working tree; untracked and dirty files are excluded.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

VERSION=$(grep default_version "$ROOT/pg_slow.control" | sed -E "s/.*'([^']+)'.*/\1/")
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

# Confirm control file version at that revision
CTRL_VER=$(git show "${REV}:pg_slow.control" | grep default_version | sed -E "s/.*'([^']+)'.*/\1/")
if [[ "$CTRL_VER" != "$VERSION" ]]; then
  echo "error: working-tree control version ${VERSION} != ${REV} control version ${CTRL_VER}" >&2
  echo "Pass an explicit revision or sync the working tree." >&2
  exit 1
fi

# Required packaging members at that revision
for path in \
  pg_slow.control \
  META.json \
  Makefile \
  "sql/pg_slow--${VERSION}.sql" \
  "sql/pg_slow--1.0.2--1.0.3.sql"
do
  if ! git cat-file -e "${REV}:${path}" 2>/dev/null; then
    echo "error: missing required path at ${SHORT}: ${path}" >&2
    exit 1
  fi
done

mkdir -p "$ROOT/dist"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

PREFIX="pg_slow-${VERSION}"
STAGE="$TMP/$PREFIX"
mkdir -p "$STAGE"

# Exact tree; respects .gitattributes export-ignore
git archive --format=tar --prefix="${PREFIX}/" "$REV" | tar -x -C "$TMP"

# Reproducible metadata (portable on macOS + Linux)
export COPYFILE_DISABLE=1
find "$STAGE" -exec touch -t 202612101900.00 {} +
# Drop AppleDouble / resource forks if any slipped in
find "$STAGE" -name '._*' -delete 2>/dev/null || true

OUT="$ROOT/dist/pg_slow-${VERSION}.tar.gz"
# Reproducible tar + gzip (-n omits gzip header timestamp)
if tar --version 2>/dev/null | head -1 | grep -qi 'gnu tar'; then
  tar -C "$TMP" --sort=name --owner=0 --group=0 --numeric-owner \
    --mtime='2026-12-10 19:00:00 UTC' -cf - "$PREFIX" | gzip -n > "$OUT"
else
  tar -C "$TMP" -cf - "$PREFIX" | gzip -n > "$OUT"
fi

SUM="$ROOT/dist/pg_slow-${VERSION}.tar.gz.sha256"
(
  cd "$ROOT"
  shasum -a 256 "dist/pg_slow-${VERSION}.tar.gz" | awk '{print $1"  dist/pg_slow-'"${VERSION}"'.tar.gz"}' \
    | tee "$SUM"
)

# Record provenance beside the checksum
{
  echo "version=${VERSION}"
  echo "git_commit=${REV}"
  echo "git_commit_short=${SHORT}"
  echo "built_at_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "sha256=$(awk '{print $1}' "$SUM")"
} > "$ROOT/dist/pg_slow-${VERSION}.tar.gz.provenance.txt"

echo "Wrote dist/pg_slow-${VERSION}.tar.gz from ${SHORT}"
echo "Provenance: dist/pg_slow-${VERSION}.tar.gz.provenance.txt"

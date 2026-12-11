#!/usr/bin/env bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
VERSION=$(grep default_version "$ROOT/pg_slow.control" | sed -E "s/.*'([^']+)'.*/\1/")
mkdir -p "$ROOT/dist"
TMP=$(mktemp -d)
STAGE="$TMP/pg_slow-$VERSION"
mkdir -p "$STAGE"
rsync -a --exclude '.git' --exclude '.pgdata*' --exclude 'results' --exclude 'tmp_check*' \
  --exclude 'log' --exclude '__pycache__' --exclude 'dist' --exclude '.DS_Store' \
  --exclude 'regression.diffs' --exclude 'regression.out' \
  --exclude '.audit*' --exclude 'AUDIT_FINAL.md' --exclude 'agent-transcripts' \
  "$ROOT"/ "$STAGE"/
find "$STAGE" -exec touch -t 202612101900.00 {} +
COPYFILE_DISABLE=1 tar -C "$TMP" -czf "$ROOT/dist/pg_slow-$VERSION.tar.gz" "pg_slow-$VERSION"
shasum -a 256 "$ROOT/dist/pg_slow-$VERSION.tar.gz" | tee "$ROOT/dist/pg_slow-$VERSION.tar.gz.sha256"
rm -rf "$TMP"
echo "Wrote dist/pg_slow-$VERSION.tar.gz"

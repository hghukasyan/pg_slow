#!/usr/bin/env bash
# Reproducible overhead benchmark for pg_slow functions.
#
# Usage:
#   PGHOST=... PGPORT=... PGDATABASE=... ./bench/run_bench.sh [target_entries]
#
# Requires: PostgreSQL with pg_stat_statements preloaded and pg_slow installed.
# Distinct top-level statements are generated via uniquely named relations
# (constants alone are normalized away by query jumbling).
set -euo pipefail

TARGET="${1:-1000}"
ITERATIONS="${ITERATIONS:-31}"
PGHOST="${PGHOST:-/tmp}"
PGPORT="${PGPORT:-5432}"
PGDATABASE="${PGDATABASE:-postgres}"
PSQL=(psql -v ON_ERROR_STOP=1 -h "$PGHOST" -p "$PGPORT" -d "$PGDATABASE" -X -q)

echo "=== pg_slow benchmark ==="
echo "host=$PGHOST port=$PGPORT db=$PGDATABASE target_entries=$TARGET iterations=$ITERATIONS"
"${PSQL[@]}" -Atc "SELECT version();"
"${PSQL[@]}" -Atc "SHOW shared_buffers;"
"${PSQL[@]}" -Atc "SHOW max_connections;"
"${PSQL[@]}" -Atc "SHOW pg_stat_statements.max;"
"${PSQL[@]}" -Atc "SELECT extversion FROM pg_extension WHERE extname = 'pg_slow';"
MAX_TRACK=$("${PSQL[@]}" -Atc "SHOW pg_stat_statements.max;")
if [ "$TARGET" -gt "$MAX_TRACK" ]; then
  echo "WARNING: target_entries=$TARGET exceeds pg_stat_statements.max=$MAX_TRACK"
  echo "WARNING: actual tracked entries will be capped; raise pg_stat_statements.max and restart to measure larger sets."
fi

echo "Resetting statistics and generating distinct top-level statements..."
"${PSQL[@]}" -c "CREATE EXTENSION IF NOT EXISTS pg_stat_statements;"
"${PSQL[@]}" -c "CREATE EXTENSION IF NOT EXISTS pg_slow;"
"${PSQL[@]}" -c "SELECT pg_stat_statements_reset();"
"${PSQL[@]}" -c "SET client_min_messages = warning; DROP SCHEMA IF EXISTS slow_bench CASCADE;"
"${PSQL[@]}" -c "CREATE SCHEMA slow_bench;"

WORKDIR=$(mktemp -d)
BATCH=200
created=0
while [ "$created" -lt "$TARGET" ]; do
  start=$((created + 1))
  end=$((created + BATCH))
  if [ "$end" -gt "$TARGET" ]; then end=$TARGET; fi
  {
    echo "BEGIN;"
    for i in $(seq "$start" "$end"); do
      echo "CREATE UNLOGGED TABLE slow_bench.t_${i} (x int);"
    done
    echo "COMMIT;"
    for i in $(seq "$start" "$end"); do
      echo "SELECT count(*) FROM slow_bench.t_${i};"
    done
  } > "$WORKDIR/batch.sql"
  "${PSQL[@]}" -f "$WORKDIR/batch.sql" >/dev/null
  created=$end
  echo "generated=$created/$TARGET"
done

ACTUAL=$("${PSQL[@]}" -Atc "
  SELECT count(*)
  FROM pg_stat_statements
  WHERE dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
    AND queryid IS NOT NULL;
")
echo "actual_tracked_entries=$ACTUAL"

median() {
  sort -n "$1" | awk '{a[NR]=$1} END {
    if (NR < 1) { print "n/a"; exit }
    if (NR % 2) printf "%.3f", a[int(NR/2)+1]
    else printf "%.3f", (a[NR/2] + a[NR/2+1]) / 2
  }'
}

percentile() {
  sort -n "$1" | awk -v p="$2" '{a[NR]=$1} END {
    if (NR < 1) { print "n/a"; exit }
    idx = int((p/100.0)*(NR-1)) + 1
    if (idx < 1) idx = 1
    if (idx > NR) idx = NR
    printf "%.3f", a[idx]
  }'
}

measure() {
  local label="$1"
  local sql="$2"
  local tmp samples i
  tmp=$(mktemp)
  samples=$(mktemp)
  for i in $(seq 1 "$ITERATIONS"); do
    "${PSQL[@]}" -c "EXPLAIN (ANALYZE, TIMING OFF, SUMMARY ON) $sql" \
      | awk '/Execution Time:/ {print $3}' >> "$tmp"
  done
  tail -n +2 "$tmp" > "$samples"
  echo "$label median_ms=$(median "$samples") p95_ms=$(percentile "$samples" 95)"
  rm -f "$tmp" "$samples"
}

measure "pg_slow()" "SELECT * FROM pg_slow(10, 1)"
measure "pg_slow(total,current_database)" "SELECT * FROM pg_slow(10, 1, 'total', 'current_database')"
measure "pg_slow_diagnose()" "SELECT * FROM pg_slow_diagnose(10, 1, 'current_database')"
measure "pg_slow_summary()" "SELECT * FROM pg_slow_summary('current_database')"

"${PSQL[@]}" -c "SET client_min_messages = warning; DROP SCHEMA IF EXISTS slow_bench CASCADE;"
rm -rf "$WORKDIR"
echo "=== done ==="

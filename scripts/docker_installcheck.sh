#!/usr/bin/env bash
# Run full pg_slow installcheck inside official postgres:N containers.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VER="${1:?usage: docker_installcheck.sh <14|15|16|17|18>}"
NAME="pg_slow_ic_${VER}"
IMG="postgres:${VER}"

docker rm -f "$NAME" >/dev/null 2>&1 || true
docker pull "$IMG" >/dev/null

docker run -d --name "$NAME" \
  -e POSTGRES_HOST_AUTH_METHOD=trust \
  -v "$ROOT:/src:ro" \
  "$IMG" >/dev/null

cleanup() { docker rm -f "$NAME" >/dev/null 2>&1 || true; }
trap cleanup EXIT

for i in $(seq 1 30); do
  docker exec "$NAME" pg_isready -U postgres >/dev/null 2>&1 && break
  sleep 1
done

docker exec -u root "$NAME" bash -lc "
set -e
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq postgresql-server-dev-${VER} make gcc >/dev/null
SHARE=\$(pg_config --sharedir)/extension
cp /src/pg_slow.control \"\$SHARE\"/
cp /src/sql/pg_slow--*.sql \"\$SHARE\"/
# shared_preload for pg_stat_statements
CONF=\$PGDATA/postgresql.conf
grep -q \"shared_preload_libraries\" \"\$CONF\" \
  && sed -i \"s/^#*shared_preload_libraries.*/shared_preload_libraries = 'pg_stat_statements'/\" \"\$CONF\" \
  || echo \"shared_preload_libraries = 'pg_stat_statements'\" >> \"\$CONF\"
"

docker restart "$NAME" >/dev/null
for i in $(seq 1 30); do
  docker exec "$NAME" pg_isready -U postgres >/dev/null 2>&1 && break
  sleep 1
done

# Copy writable tree for regress expected/results
docker exec -u root "$NAME" bash -lc "
set -e
rm -rf /work && mkdir -p /work
cp -a /src/sql /src/expected /src/test /src/Makefile /src/pg_slow.control /work/
# pg_stat_statements must exist; create in template if needed via regress config
cd /work
# Run installcheck against the already-running server
export PGHOST=/var/run/postgresql
export PGUSER=postgres
# Ensure extension files present (already copied to share)
make installcheck PG_CONFIG=\$(which pg_config) 2>&1
" | tee "/tmp/pg_slow_ic_${VER}.txt"

tail -20 "/tmp/pg_slow_ic_${VER}.txt"

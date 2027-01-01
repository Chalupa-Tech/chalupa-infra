#!/usr/bin/env bash
# Runs the "Start TimescaleDB" step of python-ci-reusable.yml and
# go-ci-reusable.yml, as it stands there, with the real image: the database
# answers, its data is in memory and not on the drive, and a hypertable works.
# Usage: scripts/ci-tests/ci-database-start-test.sh <image>
# Needs docker, a free port 5432, and python3 with PyYAML.
set -euo pipefail
cd "$(dirname "$0")/../.."
export IMAGE=$1
work=$(mktemp -d "${TMPDIR:-/tmp}/ci-db-start.XXXXXX")
if docker container inspect timescaledb >/dev/null 2>&1; then
  echo "FAIL: a container named timescaledb exists already" >&2; exit 1
fi
trap 'docker rm -f -v timescaledb >/dev/null 2>&1 || true; rm -rf "$work"' EXIT

python3 - "$work" <<'PY'
import sys, yaml
steps = []
for name, job in (("python-ci-reusable", "db-tests"), ("go-ci-reusable", None)):
    jobs = yaml.safe_load(open(f".github/workflows/{name}.yml"))["jobs"]
    found = [s["run"] for j, v in jobs.items() if job in (None, j) for s in v.get("steps", []) if s.get("name") == "Start TimescaleDB"]
    if len(found) != 1:
        sys.exit(f"FAIL: {name}.yml has {len(found)} steps named Start TimescaleDB, not 1")
    steps += found
if steps[0] != steps[1]:
    sys.exit("FAIL: the two workflows start the database differently")
open(sys.argv[1] + "/start.sh", "w").write(steps[0])
PY

bash -eo pipefail "$work/start.sh"
sql() { docker exec -i -e PGPASSWORD=ci timescaledb psql -h 127.0.0.1 -U postgres -v ON_ERROR_STOP=1 -Atq -c "$1"; }
dir=$(sql 'SHOW data_directory')
kind=$(docker exec timescaledb stat -f -c %T "$dir")
[ "$kind" = tmpfs ] || {
  echo "FAIL: the data is in $dir, on $kind and not in memory" >&2; exit 1
}
# The callers' tests use the extension without creating it.
[ "$(sql "SELECT count(*) FROM pg_extension WHERE extname = 'timescaledb'")" = 1 ] || {
  echo "FAIL: the image started without the timescaledb extension" >&2
  exit 1
}
sql 'CREATE TABLE t (at timestamptz NOT NULL, v int)'
sql "SELECT create_hypertable('t', 'at')" >/dev/null
sql "INSERT INTO t SELECT now() - i * interval '1 hour', i FROM generate_series(1, 1000) i"
[ "$(sql 'SELECT count(*) FROM t')" = 1000 ] || {
  echo "FAIL: the rows written are not read back" >&2; exit 1
}
echo "ok: $IMAGE answers, its data in $dir is in memory ($(docker exec timescaledb du -sh "$dir" | cut -f1) used)"

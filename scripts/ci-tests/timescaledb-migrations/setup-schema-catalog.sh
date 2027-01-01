# shellcheck shell=bash disable=SC2034,SC2154
# Tests: none
# The catalog the chart produces, compared with the committed copy that the
# dataset register's check reads (data-contracts/schema-catalog.json). Same
# relation filter as the register's collector. Taken here, before this script
# starts changing the database. OUT=<path> writes it instead of comparing.
echo "== schema catalog matches data-contracts/schema-catalog.json"
catalog="$(cd "$(dirname "$0")/../.." && pwd)/data-contracts/schema-catalog.json"
psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" >"$work/catalog.json" <<'SQL'
SET search_path = pg_catalog;
SET intervalstyle = 'postgres';
SELECT jsonb_pretty(jsonb_build_object(
  'source', 'k8s/apps/schwab/timescaledb bootstrap SQL and migrations on a fresh database: scripts/ci-tests/timescaledb-migrations-db-test.sh',
  'timescaledb', (SELECT extversion FROM pg_extension WHERE extname = 'timescaledb'),
  'relations', (
    SELECT coalesce(jsonb_agg(jsonb_build_object(
             'name', n.nspname || '.' || c.relname,
             'kind', CASE WHEN h.hypertable_name IS NOT NULL THEN 'hypertable'
                          WHEN a.view_name IS NOT NULL THEN 'cagg'
                          WHEN c.relkind = 'v' THEN 'view'
                          WHEN c.relkind = 'm' THEN 'matview'
                          WHEN c.relkind = 'f' THEN 'foreign'
                          ELSE 'table' END)
           ORDER BY n.nspname, c.relname), '[]'::jsonb)
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    LEFT JOIN timescaledb_information.hypertables h ON h.hypertable_schema = n.nspname AND h.hypertable_name = c.relname
    LEFT JOIN timescaledb_information.continuous_aggregates a ON a.view_schema = n.nspname AND a.view_name = c.relname
    -- TimescaleDB's own schemas by name; a user schema with a similar name is included.
    WHERE c.relkind IN ('r', 'v', 'm', 'p', 'f')
      AND n.nspname NOT IN ('information_schema', 'timescaledb_information', 'timescaledb_experimental')
      AND n.nspname !~ '^(pg_|_timescaledb_)'),
  'policies', (
    SELECT coalesce(jsonb_agg(jsonb_build_object(
             -- a refresh job's table is its continuous aggregate, by whichever
             -- of its two names this version's view gives
             'table', t.name,
             'policy', CASE j.proc_name WHEN 'policy_retention' THEN 'retention' WHEN 'policy_compression' THEN 'compression' ELSE 'refresh' END,
             -- the config key that defines the policy: data age or creation
             -- age; a refresh policy has a row for each end of its window
             'setting', k.setting,
             -- PostgreSQL's canonical text of the interval, by the same rule
             -- as the register's live read: a string that is an interval, or
             -- null for a setting that is null (an open end of a refresh
             -- window). A setting that is missing, a number or no interval is
             -- said in words, which the register refuses as an interval
             'interval', CASE WHEN jsonb_typeof(j.config -> k.setting) = 'null' THEN NULL
                              WHEN jsonb_typeof(j.config -> k.setting) = 'string' AND pg_input_is_valid(j.config ->> k.setting, 'interval')
                              THEN ((j.config ->> k.setting)::interval)::text
                              ELSE 'not an interval: ' || coalesce(jsonb_typeof(j.config -> k.setting), 'missing') END,
             -- paused by either of the two ways the live read knows
             'scheduled', j.scheduled AND coalesce(j.next_start <> 'infinity'::timestamptz, true))
           ORDER BY t.name, j.proc_name, k.setting), '[]'::jsonb)
    FROM timescaledb_information.jobs j
    LEFT JOIN timescaledb_information.continuous_aggregates a
           ON a.materialization_hypertable_schema = j.hypertable_schema AND a.materialization_hypertable_name = j.hypertable_name
    CROSS JOIN LATERAL (SELECT coalesce(a.view_schema || '.' || a.view_name, j.hypertable_schema || '.' || j.hypertable_name) AS name) t
    -- the one defining key; null when there is none or more than one, and
    -- the register refuses a catalog with a null setting
    CROSS JOIN LATERAL (
             SELECT CASE WHEN count(*) = 1 THEN min(key) END AS setting
             FROM unnest(array['drop_after', 'drop_created_before', 'compress_after', 'compress_created_before']) AS key
             WHERE j.config ? key AND j.proc_name <> 'policy_refresh_continuous_aggregate'
             HAVING j.proc_name <> 'policy_refresh_continuous_aggregate'
             UNION ALL
             SELECT key FROM unnest(array['start_offset', 'end_offset']) AS key
             WHERE j.proc_name = 'policy_refresh_continuous_aggregate') k
    WHERE j.proc_schema = '_timescaledb_functions'
      AND j.proc_name IN ('policy_retention', 'policy_compression', 'policy_refresh_continuous_aggregate'))));
SQL
norm() { python3 -I -c 'import json, sys; json.dump(json.load(open(sys.argv[1])), sys.stdout, indent=2, sort_keys=True); print()' "$1"; }
norm "$work/catalog.json" >"$work/catalog.norm.json"
if [ -n "${TSDB_UPDATE:-}${TSDB_BOOTSTRAP_AT_DEFAULT:-}" ]; then
  [ -z "${OUT:-}" ] || fail "OUT writes the catalog at the chart's version; run it without TSDB_UPDATE or TSDB_BOOTSTRAP_AT_DEFAULT"
  # The committed catalog is the chart version's: on the other version every
  # relation and policy must be the same, and only the version differs.
  python3 -I -c 'import json, sys; c = json.load(open(sys.argv[1])); assert c["timescaledb"] == sys.argv[2], "the committed catalog names " + c["timescaledb"] + ", the chart bootstraps " + sys.argv[2]; c["timescaledb"] = sys.argv[3]; json.dump(c, open(sys.argv[4], "w"))' \
    "$catalog" "$chart_version" "$target" "$work/catalog.committed.json" || fail "the committed catalog is not the chart version's"
  catalog="$work/catalog.committed.json"
  norm "$catalog" >"$work/catalog.committed.norm.json"
  catalog="$work/catalog.committed.norm.json"
fi
if [ -n "${OUT:-}" ]; then
  cp "$work/catalog.norm.json" "$OUT"
  echo "wrote $OUT"
elif ! diff -u "$catalog" "$work/catalog.norm.json"; then
  echo "--- the catalog this chart produces:"
  cat "$work/catalog.norm.json"
  fail "data-contracts/schema-catalog.json is stale: replace it with the catalog above (or run this script with OUT=data-contracts/schema-catalog.json)"
fi

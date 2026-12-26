#!/usr/bin/env bash
# Fails when any restricted data set in the market database can be reached by a role, view, function
# or publication its declaration does not name (checks/restricted-grants.sql lists what is checked).
#
#   restricted-grants.sh [declaration.yaml]
#
# Declaration: restricted-schemas.yaml beside this directory unless given; a .json file is the same
# fields as JSON, read without PyYAML (the database image has none). Connection: whatever psql
# finds in PGHOST, PGUSER, PGDATABASE and so on, as a superuser (the check reads every role's rights),
# or the command in PSQL, for example the live database:
#   PSQL="kubectl exec -i -n schwab-ddowell svc/timescaledb-rw -c postgres -- psql -U postgres -d market" \
#     k8s/apps/schwab/timescaledb/checks/restricted-grants.sh
# Read-only: the SQL runs in a READ ONLY transaction that is rolled back.
# Exit: 0 no problems; 1 problems listed; 2 the check could not run, did not finish, or ran in a database
# other than EXPECT_DB (default market).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
decl_file="${1:-$here/../restricted-schemas.yaml}"

decl="$(python3 -I - "$decl_file" <<'PY'
import json, re, sys

def no_duplicate_keys(pairs):
    if len(dict(pairs)) != len(pairs):
        sys.exit(f"{sys.argv[1]}: duplicate key")
    return dict(pairs)

def load_json(path):
    return json.load(open(path), object_pairs_hook=no_duplicate_keys)

def load_yaml(path):
    import yaml

    class Loader(yaml.SafeLoader):
        pass

    Loader.add_constructor(yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG, no_duplicates)
    return yaml.load(open(path), Loader=Loader)

def no_duplicates(loader, node, deep=False):
    # A repeated key would let a later readers: or released: replace an earlier one unseen.
    seen = set()
    for k, _ in node.value:
        key = loader.construct_object(k, deep=deep)
        if key in seen:
            sys.exit(f"{sys.argv[1]}: duplicate key {key!r} (line {k.start_mark.line + 1})")
        seen.add(key)
    return loader.construct_mapping(node, deep=deep)

doc = (load_json if sys.argv[1].endswith(".json") else load_yaml)(sys.argv[1]) or {}
if set(doc) - {"restricted_sets"}:
    sys.exit(f"{sys.argv[1]}: unknown top-level keys {sorted(set(doc) - {'restricted_sets'})}")
sets = doc.get("restricted_sets") or []
ident = re.compile(r"^(?!pg_)[a-z][a-z0-9_]{0,62}$")  # never a predefined pg_* role
keys = {"schema", "owner", "readers", "writers", "released", "release_paths", "why"}
seen = set()
for s in sets:
    if not isinstance(s, dict) or set(s) - keys or not {"schema", "owner", "readers", "why"} <= set(s):
        sys.exit(f"{sys.argv[1]}: each set needs schema, owner, readers and why, and only {sorted(keys)}: {s!r}")
    for k in ("schema", "owner"):
        if not isinstance(s[k], str) or not ident.match(s[k]):
            sys.exit(f"{sys.argv[1]}: {k} {s[k]!r} is not a lower-case identifier")
    for k in ("readers", "writers", "release_paths"):
        v = s.get(k) or []
        if not isinstance(v, list) or not all(isinstance(r, str) and ident.match(r) for r in v):
            sys.exit(f"{sys.argv[1]}: {s['schema']}.{k} must be a list of role names")
        s[k] = v
    if not s["readers"] and not s["writers"]:
        sys.exit(f"{sys.argv[1]}: {s['schema']} names no reader or writer")
    if not set(s["release_paths"]) <= set(s["readers"]) | set(s["writers"]):
        sys.exit(f"{sys.argv[1]}: {s['schema']}.release_paths names a role that is neither reader nor writer")
    s["released"] = s.get("released") or []
    if not isinstance(s["released"], list) or not all(isinstance(r, str) for r in s["released"]):
        sys.exit(f"{sys.argv[1]}: {s['schema']}.released must be a list")
    if s["schema"] in seen:
        sys.exit(f"{sys.argv[1]}: {s['schema']} declared twice")
    seen.add(s["schema"])
    s.pop("why")
print(json.dumps(sets))
PY
)"

# Read the SQL here, so a missing or unreadable file stops the run instead of sending psql nothing.
check_sql="$(cat "$here/restricted-grants.sql")" || { echo "restricted grants: cannot read $here/restricted-grants.sql" >&2; exit 2; }
[ -n "$check_sql" ] || { echo "restricted grants: $here/restricted-grants.sql is empty" >&2; exit 2; }
read -r -a psql_cmd <<<"${PSQL:-psql}"
out="$(printf 'BEGIN READ ONLY;\n%s\nROLLBACK;\n' "$check_sql" \
  | "${psql_cmd[@]}" --no-psqlrc -X -q -At -F ' | ' -v ON_ERROR_STOP=1 -v decl="$decl" -f - )" \
  || { echo "restricted grants: the check did not run (psql failed)" >&2; exit 2; }
# The SQL's last line says it ran to the end; anything less is not a pass.
last="$(tail -n 1 <<<"$out")"
expect_db="${EXPECT_DB:-market}"   # the database the declaration is for; CI sets its own
[ "$last" = "restricted-grants-complete | $expect_db | " ] \
  || { echo "restricted grants: the check did not finish in database $expect_db: ${out:-no output}" >&2; exit 2; }
out="$(sed '$d' <<<"$out")"
n_sets="$(python3 -I -c 'import json, sys; print(len(json.loads(sys.argv[1])))' "$decl")"
if [ -n "$out" ]; then
  echo "restricted grants: $(wc -l <<<"$out" | tr -d ' ') problem(s) across $n_sets declared set(s):" >&2
  echo "$out" >&2
  exit 1
fi
echo "restricted grants: ok ($n_sets declared set(s))"

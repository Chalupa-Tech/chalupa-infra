#!/bin/sh
# Creates or updates one private Grafana organization: the organization, its
# PostgreSQL datasource, its dashboard and its home page. Run by the
# grafana-private-org Job after each sync; a second run changes nothing.
#
# Not file provisioning: Grafana does not start when a provisioning file names
# an organization that does not exist, so a Grafana that lost its volume would
# stay down, with nothing able to create the organization
# (docs/runbooks/grafana-private-organization.md).
#
# Env: ORG_NAME, ORG_ID (optional: the id auth.generic_oauth's org_mapping
# names; an organization found or just created with another id stops the run
# before the datasource or the dashboard is written),
# DS_UID, DS_NAME, DB_URL, DB_NAME, DB_USER, DB_KV_PATH,
# DB_TABLES (the tables it must be able to read), DASHBOARD_FILE,
# WAIT_TRIES and WAIT_SECONDS (how long to wait for each dependency).
# No secret is printed or passed as an argument.
set -eu

GRAFANA_URL="${GRAFANA_URL:-http://observability-grafana.observability.svc.cluster.local}"
BAO_ADDR="${BAO_ADDR:-http://openbao.openbao.svc.cluster.local:8200}"
BAO_ROLE="${BAO_ROLE:-grafana-private-org-role}"
SA_TOKEN_FILE="${SA_TOKEN_FILE:-/var/run/secrets/kubernetes.io/serviceaccount/token}"
WAIT_TRIES="${WAIT_TRIES:-80}"
WAIT_SECONDS="${WAIT_SECONDS:-15}"

umask 077
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

# wait_for <what> <command...>: the deploy that writes the OpenBao role and the
# database's own sync run beside this one, so each may be minutes behind.
wait_for() {
  what="$1"; shift
  n=1
  until "$@"; do
    [ "$n" -lt "$WAIT_TRIES" ] || fail "$what: not ready after $WAIT_TRIES tries"
    [ "$n" -ne 1 ] || echo "waiting for $what"
    n=$((n + 1))
    sleep "$WAIT_SECONDS"
  done
}

# call <curl config> <method> <url> [body file]: the answer goes to $work/body
# and the HTTP status to $status (000 when there was no answer).
call() {
  config="$1"; method="$2"; url="$3"; body="${4:-}"
  if [ -n "$body" ]; then
    status="$(curl -s -m 60 -K "$config" -H 'Content-Type: application/json' -X "$method" --data-binary "@$body" \
      -o "$work/body" -w '%{http_code}' "$url")" || status=000
  else
    status="$(curl -s -m 60 -K "$config" -X "$method" -o "$work/body" -w '%{http_code}' "$url")" || status=000
  fi
}

# A refused call prints Grafana's message and never the request.
refused() { fail "$1: HTTP $status $(jq -r '.message // empty' "$work/body" 2>/dev/null || true)"; }

# ----- OpenBao -----
: >"$work/none"
jq -n --arg role "$BAO_ROLE" --rawfile jwt "$SA_TOKEN_FILE" '{role: $role, jwt: ($jwt | rtrimstr("\n"))}' >"$work/login.json"
bao_login() {
  call "$work/none" POST "$BAO_ADDR/v1/auth/kubernetes/login" "$work/login.json"
  [ "$status" = 200 ] && jq -e '.auth.client_token // empty' "$work/body" >/dev/null
}
wait_for "the OpenBao role $BAO_ROLE" bao_login
jq -r '"header = \"X-Vault-Token: \(.auth.client_token)\""' "$work/body" >"$work/bao"

call "$work/bao" GET "$BAO_ADDR/v1/secret/data/platform/grafana/admin-password"
[ "$status" = 200 ] || fail "reading Grafana's admin login from OpenBao: HTTP $status"
# curl's config syntax escapes a backslash and a double quote.
jq -er '.data.data | select((.["admin-user"] // "") != "" and (.["admin-password"] // "") != "")
  | "\(.["admin-user"]):\(.["admin-password"])" | gsub("\\\\"; "\\\\") | gsub("\""; "\\\"") | "user = \"\(.)\""' \
  "$work/body" >"$work/grafana" || fail "OpenBao holds no Grafana admin login"
jq '.data.data["admin-user"]' "$work/body" >"$work/admin.json"

call "$work/bao" GET "$BAO_ADDR/v1/secret/data/$DB_KV_PATH"
[ "$status" = 200 ] || fail "reading $DB_KV_PATH from OpenBao: HTTP $status (seed it: docs/runbooks/grafana-private-organization.md)"
jq -e '.data.data.password // empty | select(. != "") | {password: .}' "$work/body" >"$work/db.json" || fail "$DB_KV_PATH has no password property"

# ----- The organization -----
grafana_up() { call "$work/none" GET "$GRAFANA_URL/api/health"; [ "$status" = 200 ]; }
wait_for "Grafana" grafana_up

org_path="$(jq -rn --arg n "$ORG_NAME" '$n | @uri')"
call "$work/grafana" GET "$GRAFANA_URL/api/orgs/name/$org_path"
case "$status" in
  200) org_id="$(jq -r '.id // empty' "$work/body")"; did=found ;;
  404)
    jq -n --arg n "$ORG_NAME" '{name: $n}' >"$work/org.json"
    call "$work/grafana" POST "$GRAFANA_URL/api/orgs" "$work/org.json"
    [ "$status" = 200 ] || refused "creating organization $ORG_NAME"
    org_id="$(jq -r '.orgId // empty' "$work/body")"; did=created ;;
  *) refused "looking up organization $ORG_NAME" ;;
esac
case "$org_id" in '' | *[!0-9]*) fail "Grafana gave no id for organization $ORG_NAME" ;; esac
echo "organization $ORG_NAME: $did, id $org_id"
# Organization 1 is the main one, where every ordinary login is a member.
[ "$org_id" != 1 ] || fail "organization $ORG_NAME is the main organization"
[ -z "${ORG_ID:-}" ] || [ "$org_id" = "$ORG_ID" ] \
  || fail "organization $ORG_NAME has id $org_id, but org_mapping and ORG_ID say $ORG_ID: correct both in values.yaml"
# Until its id is pinned, an organization found by name is this Job's own only if nobody else is in it.
if [ "$did" = found ] && [ -z "${ORG_ID:-}" ]; then
  call "$work/grafana" GET "$GRAFANA_URL/api/orgs/$org_id/users"
  [ "$status" = 200 ] || refused "listing the members of organization $ORG_NAME"
  jq -e --slurpfile admin "$work/admin.json" 'length == 1 and .[0].login == $admin[0]' "$work/body" >/dev/null \
    || fail "organization $ORG_NAME (id $org_id) already has other members: check them, then set grafanaPrivateOrg.id in values.yaml"
fi

cp "$work/grafana" "$work/org"
echo "header = \"X-Grafana-Org-Id: $org_id\"" >>"$work/org"
# Everything below goes to the organization Grafana says it is acting in, never to the main one by accident.
call "$work/org" GET "$GRAFANA_URL/api/org"
[ "$status" = 200 ] || refused "opening organization $ORG_NAME"
[ "$(jq -r '.id // empty' "$work/body")" = "$org_id" ] || fail "Grafana answered for another organization than $ORG_NAME: is the admin a member of it?"

# ----- The datasource -----
jq -n --slurpfile db "$work/db.json" --arg uid "$DS_UID" --arg name "$DS_NAME" --arg url "$DB_URL" \
  --arg database "$DB_NAME" --arg user "$DB_USER" '{
    uid: $uid, name: $name, type: "grafana-postgresql-datasource", access: "proxy", url: $url, user: $user, isDefault: true,
    jsonData: {database: $database, sslmode: "disable", timescaledb: true, postgresVersion: 1600, maxOpenConns: 3},
    secureJsonData: {password: $db[0].password}}' >"$work/ds.json"
call "$work/org" GET "$GRAFANA_URL/api/datasources/uid/$DS_UID"
case "$status" in
  200) call "$work/org" PUT "$GRAFANA_URL/api/datasources/uid/$DS_UID" "$work/ds.json"; did=updated ;;
  404) call "$work/org" POST "$GRAFANA_URL/api/datasources" "$work/ds.json"; did=created ;;
  *) refused "looking up datasource $DS_UID" ;;
esac
[ "$status" = 200 ] || refused "writing datasource $DS_UID"
echo "datasource $DS_UID: $did"

# Grafana's own health check only connects. This asks, through the datasource, who it is and what it can read: the
# login and its grants arrive separately (CloudNativePG and migration 028).
jq -n --arg uid "$DS_UID" --arg tables "$DB_TABLES" '{from: "now-1h", to: "now", queries: [{
    refId: "A", datasource: {uid: $uid, type: "grafana-postgresql-datasource"}, format: "table",
    rawSql: "SELECT current_user::text AS login, count(*) FILTER (WHERE has_table_privilege(t, \u0027SELECT\u0027)) = count(*) AS reads FROM unnest(string_to_array(\u0027\($tables)\u0027, \u0027 \u0027)) t"}]}' \
  >"$work/probe.json"
ds_reads() {
  call "$work/org" POST "$GRAFANA_URL/api/ds/query" "$work/probe.json"
  [ "$status" = 200 ] && jq -e --arg user "$DB_USER" '.results.A.frames[0].data.values == [[$user], [true]]' "$work/body" >/dev/null 2>&1
}
wait_for "the database login $DB_USER to read its tables" ds_reads
echo "datasource $DS_UID: reads as $DB_USER"

# ----- The dashboard and the home page -----
jq '{dashboard: (. + {id: null}), overwrite: true, message: "grafana-private-org Job"}' "$DASHBOARD_FILE" >"$work/dash.json"
call "$work/org" POST "$GRAFANA_URL/api/dashboards/db" "$work/dash.json"
[ "$status" = 200 ] || refused "writing the dashboard"
dash_uid="$(jq -r '.uid // empty' "$work/body")"
echo "dashboard $dash_uid: written"

# Without it the organization opens on the main organization's home dashboard, whose datasources it does not have.
jq -n --arg uid "$dash_uid" '{homeDashboardUID: $uid}' >"$work/prefs.json"
call "$work/org" PATCH "$GRAFANA_URL/api/org/preferences" "$work/prefs.json"
[ "$status" = 200 ] || refused "setting the home dashboard"
echo "ok"

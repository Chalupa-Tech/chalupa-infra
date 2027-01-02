# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 080
# Rights: marketstore loses ALL on monthly_plans monthly_plan_state monthly_rehearsals monthly_rehearsal_results
# Rights: grafana loses SELECT on monthly_plans monthly_rehearsals monthly_rehearsal_results
# Rights: forward_log_writer reads monthly_plans monthly_rehearsal_results monthly_rehearsals
echo "== a monthly plan is named by its hash, its rehearsals are kept as they ended, and nothing of either is changed (080)"
mp="monthly_plans monthly_rehearsal_results monthly_rehearsals"
[ "$(reads monthly_rehearsal_writer INSERT)" = "$mp" ] || fail "080: the rehearsal's login inserts into $(reads monthly_rehearsal_writer INSERT)"
[ "$(reads monthly_rehearsal_writer SELECT)" = "forward_log_entries forward_log_events forward_log_lines forward_log_message_lines forward_log_rankings $mp" ] ||
  fail "080: the rehearsal's login reads $(reads monthly_rehearsal_writer SELECT)"
[ "$(reads monthly_rehearsal_writer 'UPDATE, DELETE, TRUNCATE')" = "" ] || fail "080: the rehearsal's login can change something"
[ "$(sql "SELECT count(*) FROM pg_class WHERE relnamespace = 'public'::regnamespace AND relkind IN ('r', 'p') AND relname ~ '^(forward_log|operator_pick)' AND has_any_column_privilege('monthly_rehearsal_writer', oid, 'INSERT, UPDATE')")" = 0 ] ||
  fail "080: the rehearsal's login can write a column of the log"
[ "$(sql "SELECT count(*) FROM pg_auth_members m JOIN pg_roles r ON r.oid = m.member WHERE r.rolname = 'monthly_rehearsal_writer'")" = 0 ] || fail "080: the rehearsal's login is a member of a role"
[ "$(sql "SELECT count(*) FROM pg_namespace WHERE has_schema_privilege('monthly_rehearsal_writer', oid, 'CREATE')")" = 0 ] || fail "080: the rehearsal's login can create in a schema"
[ "$(sql "SELECT string_agg(s, ' ' ORDER BY s) FROM pg_roles, unnest(rolconfig) s WHERE rolname = 'monthly_rehearsal_writer'")" = "idle_in_transaction_session_timeout=60s log_min_messages=panic statement_timeout=120s" ] ||
  fail "080: the rehearsal's login has other settings, or what it has refused would be logged"
if out="$(sql "SET SESSION AUTHORIZATION monthly_rehearsal_writer; SET log_min_messages = 'warning'" 2>&1)"; then fail "080: the rehearsal's login can turn its logging back on"; fi
# A right on one column counts too, and so do the server's own roles, the exporter's pg_monitor among them.
who080="$(sql "SELECT string_agg(r.rolname, ' ' ORDER BY r.rolname) FROM pg_roles r WHERE NOT r.rolsuper AND r.rolname NOT IN ('pg_read_all_data', 'pg_write_all_data')
  AND EXISTS (SELECT FROM unnest(ARRAY['monthly_plans', 'monthly_rehearsals', 'monthly_rehearsal_results']) t WHERE has_any_column_privilege(r.oid, t, 'SELECT, INSERT, UPDATE') OR has_table_privilege(r.oid, t, 'DELETE, TRUNCATE'))")"
[ "$who080" = "forward_log_writer monthly_rehearsal_writer" ] || fail "080: the plans and rehearsals are reached by $who080"
image080="rig@sha256:$(printf 'a%.0s' {1..64})"
# plan080 MARK: a plan's text; store080 TEXT [NAME] [FROM] [IMAGE]
plan080() { echo "{\"from\": \"2027-02\", \"image\": \"$image080\", \"kind\": \"monthly_plan\", \"mark\": \"$1\"}"; }
store080() {
  echo "INSERT INTO monthly_plans (plan_sha256, from_period, image, document)
    VALUES (coalesce(nullif('${2:-}', ''), encode(sha256(convert_to('$1', 'UTF8')), 'hex')), '${3:-2027-02}', '${4:-$image080}', '$1')"
}
as080() { sql "SET ROLE monthly_rehearsal_writer; $1"; }
bad080() { # what, error, statement
  local out
  if out="$(as080 "$3" 2>&1)"; then fail "080: took $1"; fi
  grep -q -e "$2" <<<"$out" || fail "080: $1 failed for another reason: $out"
}
as080 "$(store080 "$(plan080 one)")" >/dev/null || fail "080: the login cannot store a plan"
bad080 "a plan under another hash" monthly_plans_named_by_hash "$(store080 "$(plan080 two)" "$(printf '0%.0s' {1..64})")"
bad080 "a plan whose month is another" monthly_plans_as_written "$(store080 "$(plan080 two)" '' 2027-03)"
bad080 "a plan whose image is another" monthly_plans_as_written "$(store080 "$(plan080 two)" '' '' "rig@sha256:$(printf 'b%.0s' {1..64})")"
bad080 "a text that is no plan" monthly_plans_as_written "$(store080 '{"from": "2027-02"}')"
bad080 "a text of another kind" monthly_plans_as_written "$(
  other="$(plan080 two)"
  store080 "${other/monthly_plan/weekly_plan}"
)"
bad080 "an image by its tag" monthly_plans_image_check "$(
  tagged="$(plan080 two)"
  store080 "${tagged/"$image080"/rig:v0.27.0}" '' '' rig:v0.27.0
)"
bad080 "a plan stored at another time" "its transaction's own time" "INSERT INTO monthly_plans (plan_sha256, from_period, image, document, stored_at)
  SELECT encode(sha256(convert_to(d, 'UTF8')), 'hex'), '2027-02', '$image080', d, now() - interval '1 day' FROM (VALUES ('$(plan080 two)')) v(d)"
one080="$(sql "SELECT plan_sha256 FROM monthly_plans")"
bad080 "a rehearsal on another image than the plan's" monthly_rehearsals_of_plan "INSERT INTO monthly_rehearsals (run_id, plan_sha256, image, role)
  VALUES (gen_random_uuid(), '$one080', 'rig@sha256:$(printf 'b%.0s' {1..64})', 'live')"
[ "$(sql "SELECT count(*) FROM monthly_plan_state")" = 0 ] || fail "080: a state before any live rehearsal"
entry080='{"entries": [{"book": "contribution", "id": "m"}]}'
# ran080 N BEGAN-AGO ROLE [OUTCOME]: a rehearsal that began then and, with an outcome, ended 30 minutes later. replica: the guard of the times is off.
ran080() {
  echo "INSERT INTO monthly_rehearsals (run_id, plan_sha256, image, role, began_at) VALUES ('00000000-0000-0000-0000-00000000080$1', '$one080', '$image080', '$3', now() - interval '$2')"
  [ -z "${4:-}" ] || echo "; INSERT INTO monthly_rehearsal_results (run_id, outcome, session, as_of, document, ended_at)
    VALUES ('00000000-0000-0000-0000-00000000080$1', '$4', '2026-12-31', now(), '$entry080', now() - interval '$2' + interval '30 minutes')"
}
# What the exporter runs, as the login it runs as.
exported080() {
  RENDER="$work/render.yaml" QUERY="$1" python3 -I -c '
import os, yaml
cm = [d for d in yaml.safe_load_all(open(os.environ["RENDER"])) if d and d["kind"] == "ConfigMap" and d["metadata"]["name"] == "timescaledb-metrics"][0]
print(yaml.safe_load(cm["data"]["queries"])[os.environ["QUERY"]]["query"])'
}
query080="$(exported080 monthly_plan)"
open080="$(exported080 monthly_open)"
state080() { # rows: "passed-hours-ago stopped", rolled back
  sql "BEGIN; SET LOCAL session_replication_role = replica; $1; SET LOCAL session_replication_role = origin; SET LOCAL ROLE pg_monitor;
    SELECT 'got ' || CASE passed_at WHEN 0 THEN 'never' ELSE round(((extract(epoch FROM now()) - passed_at) / 3600)::numeric, 1)::text END || ' ' || stopped::boolean FROM ($query080) q; ROLLBACK" | sed -n 's/^got //p'
}
is080() {
  local got
  got="$(state080 "$3")"
  [ "$got" = "$1" ] || fail "080: $2: $got"
}
is080 "" "a candidate's rehearsal is not the live plan's" "$(ran080 1 '5 hours' candidate passed)"
is080 "never false" "a bad night alone" "$(ran080 1 '5 hours' live night)"
is080 "4.5 false" "a pass" "$(ran080 1 '5 hours' live passed)"
is080 "28.5 false" "a bad night after a pass" "$(ran080 1 '29 hours' live passed); $(ran080 2 '5 hours' live night)"
is080 "28.5 true" "a fault of the plan after a pass" "$(ran080 1 '29 hours' live passed); $(ran080 2 '5 hours' live plan); $(ran080 3 '3 hours' live night)"
is080 "2.5 false" "a pass after it" "$(ran080 1 '5 hours' live plan); $(ran080 2 '3 hours' live passed)"
# ended080 N AGO OUTCOME: run N, which ran080 began without an end, ended then.
ended080() { echo "INSERT INTO monthly_rehearsal_results (run_id, outcome, session, as_of, document, ended_at) VALUES ('00000000-0000-0000-0000-00000000080$1', '$3', '2026-12-31', now(), '$entry080', now() - interval '$2')"; }
is080 "3.0 false" "a pass that began first and ended last" "$(ran080 1 '6 hours' live); $(ran080 2 '5 hours' live plan); $(ended080 1 '3 hours' passed)"
is080 "4.5 true" "a fault that began first and ended last" "$(ran080 1 '6 hours' live); $(ran080 2 '5 hours' live passed); $(ended080 1 '3 hours' plan)"
is080 "4.0 true" "a fault and a pass that ended at the same moment" "$(ran080 1 '6 hours' live); $(ran080 2 '5 hours' live); $(ended080 1 '4 hours' plan); $(ended080 2 '4 hours' passed)"
is080 "28.5 false" "a run that may still be running" "$(ran080 1 '29 hours' live passed); $(ran080 2 '1 hour' live)"
is080 "28.5 true" "a run that was killed" "$(ran080 1 '29 hours' live passed); $(ran080 2 '3 hours' live)"
[ "$(sql "BEGIN; $(ran080 1 '0 hours' live); SELECT 'got ' || (first_open = forward_log_first_open(coming_period)) || ' ' || (first_open = (SELECT min(o) FROM generate_series(0, 2) k,
  forward_log_first_open(to_char(now() AT TIME ZONE 'America/New_York' + make_interval(months => k), 'YYYY-MM')) o WHERE o > now())) FROM monthly_plan_state; ROLLBACK" | sed -n 's/^got //p')" = "true true" ] ||
  fail "080: the coming month's first open"
# The plan that the newest live run is of: another plan, rehearsed later, takes the first one's place, its own state with it.
later080="$(plan080 other)"
as080 "$(store080 "${later080/2027-02/2099-12}" '' 2099-12)" >/dev/null
other080="$(sql "SELECT plan_sha256 FROM monthly_plans WHERE plan_sha256 <> '$one080'")"
second080="$(ran080 2 '3 hours' live)"
is080 "never true" "a second live plan, killed in its first run" "$(ran080 1 '5 hours' live passed); ${second080/"$one080"/$other080}"
# A plan for a month far ahead, one for a month long past and one for the coming month itself: both answers of `holds`, and its edge, on any day.
coming="$(sql "SELECT period FROM ($open080) o")"
now080="$(plan080 now)"
as080 "$(store080 "${now080/2027-02/$coming}" '' "$coming")" >/dev/null
now080="$(sql "SELECT plan_sha256 FROM monthly_plans WHERE document LIKE '%\"mark\": \"now\"%'")"
past080="$(plan080 past)"
as080 "$(store080 "${past080/2027-02/2026-01}" '' 2026-01)" >/dev/null
past080="$(sql "SELECT plan_sha256 FROM monthly_plans WHERE from_period = '2026-01'")"
for asked in "$other080 2099-12 0" "$past080 2026-01 1" "$now080 $coming 1"; do
  read -r sha from holds <<<"$asked"
  got="$(sql "BEGIN; SET LOCAL session_replication_role = replica; $(ran080 1 '5 hours' live passed); ${second080/"$one080"/$sha}; SET LOCAL session_replication_role = origin; SET LOCAL ROLE pg_monitor;
  SELECT 'got ' || q.plan || ' ' || q.from_period || ' ' || (q.coming_period = v.coming_period) || ' ' || q.holds || ' ' || (o.period = v.coming_period AND o.first_open = extract(epoch FROM v.first_open)) FROM ($query080) q, ($open080) o, monthly_plan_state v; ROLLBACK" | sed -n 's/^got //p')"
  [ "$got" = "${sha:0:12} $from true $holds true" ] || fail "080: the exporter's row of the plan from $from: $got"
done
for entries in '{}' '{"entries": []}' '{"entries": [{}]}' '{"entries": [null]}' '{"entries": [{"book": "contribution"}]}' '{"entries": {"book": "contribution", "id": "m"}}' '{"entries": [[{"book": "contribution", "id": "m"}]]}'; do
  bad080 "a pass that names no entry, $entries" monthly_rehearsal_results_ranked "INSERT INTO monthly_rehearsals (run_id, plan_sha256, image, role) VALUES ('00000000-0000-0000-0000-000000000809', '$one080', '$image080', 'live');
    INSERT INTO monthly_rehearsal_results (run_id, outcome, session, as_of, document) VALUES ('00000000-0000-0000-0000-000000000809', 'passed', '2026-12-31', now(), '$entries')"
done
for lacks in "NULL, now()" "'2026-12-31', NULL"; do
  bad080 "a pass without its session or its moment" monthly_rehearsal_results_ranked "INSERT INTO monthly_rehearsals (run_id, plan_sha256, image, role) VALUES ('00000000-0000-0000-0000-000000000809', '$one080', '$image080', 'live');
    INSERT INTO monthly_rehearsal_results (run_id, outcome, session, as_of, document) VALUES ('00000000-0000-0000-0000-000000000809', 'passed', $lacks, '$entry080')"
done
# The coming month on both sides of a first open: the view's own text, with a time in place of now().
view080="$(sql "SELECT pg_get_viewdef('public.monthly_plan_state'::regclass)")"
grep -q 'now()' <<<"$view080" || fail "080: the view does not read the time"
coming080() { # the time, SQL
  local at="($1)"
  sql "BEGIN; $(ran080 1 '0 hours' live); SELECT 'got ' || coming_period FROM (${view080//now()/$at}) v; ROLLBACK" | sed -n 's/^got //p'
}
view080="${view080%;}"
# The month that is recorded next is known with no plan at all, and is the view's.
open_at080() { sql "BEGIN; SET LOCAL ROLE pg_monitor; SELECT 'got ' || period || ' ' || (first_open = extract(epoch FROM forward_log_first_open(period))) FROM (${open080//now()/($1)}) o; ROLLBACK" | sed -n 's/^got //p'; }
[ "$(open_at080 "forward_log_first_open('2027-01') - interval '1 minute'") $(open_at080 "forward_log_first_open('2027-01')") $(open_at080 "timestamptz '2027-01-31 23:30 America/New_York'")" = "2027-01 true 2027-02 true 2027-02 true" ] ||
  fail "080: the exporter's coming month"
[ "$(coming080 "forward_log_first_open('2027-01') - interval '1 minute'") $(coming080 "forward_log_first_open('2027-01')") $(coming080 "timestamptz '2027-01-31 23:30 America/New_York'")" = "2027-01 2027-02 2027-02" ] ||
  fail "080: the coming month around a first open and a month's last evening"
for change in "UPDATE monthly_plans SET from_period = '2027-03'" "DELETE FROM monthly_rehearsals" "TRUNCATE monthly_rehearsal_results"; do
  bad080 "$change" 'permission denied for' "$change"
  if out="$(sql "$change" 2>&1)"; then fail "080: the owner ran $change"; fi
  grep -q 'append-only\|insert-only\|never' <<<"$out" || fail "080: the owner's $change was refused for another reason: $out"
done
[ -z "$(sql "SELECT attrelid::regclass || '.' || attname FROM pg_attribute WHERE attrelid IN ('public.monthly_plans'::regclass, 'public.monthly_rehearsals'::regclass, 'public.monthly_rehearsal_results'::regclass)
  AND attnum > 0 AND NOT attisdropped AND col_description(attrelid, attnum) IS NULL")" ] || fail "080: a column has no comment"
# A second run of the file changes nothing it holds, and no right.
as080 "$(ran080 1 '0 hours' live passed | sed "s/ + interval '30 minutes'//")" >/dev/null || fail "080: the login cannot store a rehearsal"
held080() {
  sql "SELECT md5(concat((SELECT string_agg(p::text, '|' ORDER BY plan_sha256) FROM monthly_plans p), (SELECT string_agg(r::text, '|' ORDER BY run_id) FROM monthly_rehearsals r),
    (SELECT string_agg(x::text, '|' ORDER BY run_id) FROM monthly_rehearsal_results x), (SELECT string_agg(c.relacl::text, '|' ORDER BY c.relname) FROM pg_class c WHERE c.relname ~ '^monthly_(plans|plan_state|rehearsals|rehearsal_results)$')))"
}
before080="$(held080)"
sql "DELETE FROM migrations.schema_migrations WHERE name = '080_monthly_plans.sql'"
out="$(migrate 2>&1)" || fail "080 re-run: $out"
[ "$(held080)" = "$before080" ] || fail "080 re-run changed the rows or the rights"
[ "$(sql "SELECT (SELECT count(*) FROM monthly_plans) || ' ' || (SELECT count(*) FROM monthly_rehearsal_results)")" = "4 1" ] || fail "080: the rows are not there"

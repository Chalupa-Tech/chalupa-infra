# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 081
echo "== the check of a month's picks: reads what it needs, adds checks and changes nothing, and two words of the second source (081)"
reads081="$(sql "SELECT string_agg(n.nspname || '.' || c.relname, ' ' ORDER BY n.nspname, c.relname) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE c.relkind IN ('r', 'p', 'v', 'm', 'f') AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname !~ '^_?timescaledb'
    AND has_any_column_privilege('picks_check', c.oid, 'SELECT')")"
[ "$reads081" = "derived.pick_checks derived.pick_headline_answers picks_check.events picks_check.forward_log_entries picks_check.forward_log_lines picks_check.forward_log_rankings picks_check.security_symbols public.corporate_actions public.listing_snapshots public.price_daily public.price_fetches public.universe_quotes" ] ||
  fail "081: picks_check reads $reads081"
[ "$(sql "SELECT string_agg(c.oid::regclass::text || ':' || p, ' ') FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  CROSS JOIN (VALUES ('INSERT'), ('UPDATE')) v(p) WHERE c.relkind IN ('r', 'p', 'v', 'f') AND n.nspname NOT IN ('pg_catalog', 'information_schema')
    AND n.nspname !~ '^_?timescaledb' AND has_any_column_privilege('picks_check', c.oid, p)")" = "derived.pick_checks:INSERT" ] || fail "081: picks_check writes elsewhere"
[ "$(sql "SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.relkind IN ('r', 'p', 'v', 'f') AND n.nspname NOT IN ('pg_catalog', 'information_schema')
    AND n.nspname !~ '^_?timescaledb' AND (has_table_privilege('picks_check', c.oid, 'DELETE') OR has_table_privilege('picks_check', c.oid, 'TRUNCATE'))")" = 0 ] || fail "081: picks_check can delete"
[ "$(sql "SELECT count(*) FROM pg_namespace WHERE has_schema_privilege('picks_check', oid, 'CREATE')")" = 0 ] || fail "081: picks_check can create in a schema"
[ "$(sql "SELECT count(*) FROM pg_auth_members m JOIN pg_roles r ON r.oid = m.member WHERE r.rolname = 'picks_check'")" = 0 ] || fail "081: picks_check is a member of a role"
row081() { # symbol second_source still_open [period]
  echo "SET ROLE picks_check; INSERT INTO derived.pick_checks (run_id, period, ranked_on, ranking_read_at, symbol, second_source, being_bought, found, still_open, headlines_unread, answers_known, code_version)
    VALUES ('00000000-0000-0000-0000-000000000081', '${4:-2027-02}', '2027-01-29', '2027-01-30 02:00+00', '$1', $2, false, '{}', '$3', 0, 0, 'unknown')"
}
bad081() { # what, constraint or message, statement
  if out="$(sql "$3" 2>&1)"; then fail "081: took $1"; fi
  grep -q "$2" <<<"$out" || fail "081: $1 refused for another reason: $out"
}
sql "$(row081 AAA "'agrees'" '{}')"
sql "$(row081 BBB NULL '{Last price not compared with a second source}')"
[ "$(sql "SELECT count(*) || ' ' || bool_and(checked_at > now() - INTERVAL '1 minute') FROM derived.pick_checks")" = "2 true" ] || fail "081: the rows as stored"
bad081 "another word of the second source" "pick_checks_second" "$(row081 CCC "'20.50'" '{}')"
bad081 "a stock without a word as checked" "pick_checks_no_word" "$(row081 CCC NULL '{}')"
bad081 "a stock twice in one check" "pick_checks_pkey" "$(row081 AAA "'differs'" '{}')"
bad081 "no month" "pick_checks_period" "$(row081 CCC "'agrees'" '{}' 2027-13)"
bad081 "a time of its own" "permission denied" "SET ROLE picks_check; INSERT INTO derived.pick_checks (run_id, checked_at) VALUES (gen_random_uuid(), now())"
bad081 "a change of a check" "permission denied" "SET ROLE picks_check; UPDATE derived.pick_checks SET being_bought = true"
bad081 "a deletion of a check" "permission denied" "SET ROLE picks_check; DELETE FROM derived.pick_checks"
bad081 "a change of the ranking" "permission denied" "SET ROLE picks_check; UPDATE public.forward_log_rankings SET rank = 1"
bad081 "a row in the ranking" "permission denied" "SET ROLE picks_check; INSERT INTO public.forward_log_rankings DEFAULT VALUES"
bad081 "an answer of its own" "permission denied" "SET ROLE picks_check; INSERT INTO derived.pick_headline_answers (symbol, headlines, kind, words, answered_by) VALUES ('AAA', '1-00000000', 'nothing', 'x', 'x')"
bad081 "a read of an account table" "permission denied" "SET ROLE picks_check; SELECT count(*) FROM public.orders"
bad081 "a read of every entry" "permission denied" "SET ROLE picks_check; SELECT count(*) FROM public.forward_log_entries"
bad081 "a read of every symbol" "permission denied" "SET ROLE picks_check; SELECT count(*) FROM public.security_symbols"
[ "$(sql "SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = 'picks_check' AND c.reloptions @> ARRAY['security_barrier=true']")" = 5 ] ||
  fail "081: a view of picks_check is no barrier"
# A list made of licensed data is there, and the login finds nothing of it; the other entries are all there.
[ "$(sql "BEGIN; SET ROLE forward_log_writer; $(dentry); $dline; $drank; SET CONSTRAINTS ALL IMMEDIATE; RESET ROLE;
      SELECT (SELECT count(*) FROM public.forward_log_entries) - (SELECT count(*) FROM picks_check.forward_log_entries),
        (SELECT count(*) FROM public.forward_log_lines WHERE entry_id = '$E5'), (SELECT count(*) FROM public.forward_log_rankings WHERE entry_id = '$E5');
      SET ROLE picks_check;
      SELECT (SELECT count(*) FROM picks_check.forward_log_entries WHERE entry_id = '$E5'), (SELECT count(*) FROM picks_check.forward_log_lines WHERE entry_id = '$E5'),
        (SELECT count(*) FROM picks_check.forward_log_rankings WHERE entry_id = '$E5');
      ROLLBACK" | paste -sd ' ' -)" = "1|1|2 0|0|0" ] || fail "081: an entry that is not free is shown, or a free one is not"
[ "$(sql "BEGIN; SET ROLE forward_log_writer; $(entry "$E5" 2099-05 contribution "'m9'" 12 NULL "$(hx 99)" "$(hx ab)"); $(line "$E5" 1 AAA 5 "$r0"); $(ranking "$E5" AAA 1);
      SET ROLE picks_check;
      SELECT (SELECT count(*) FROM picks_check.forward_log_entries WHERE entry_id = '$E5'), (SELECT count(*) FROM picks_check.forward_log_lines WHERE entry_id = '$E5'),
        (SELECT string_agg(symbol || rank, ' ') FROM picks_check.forward_log_rankings WHERE entry_id = '$E5');
      ROLLBACK")" = "1|1|AAA1" ] || fail "081: a free entry is not shown whole"
[ "$(sql "BEGIN; WITH i AS (INSERT INTO securities (name, security_class, first_seen, first_run_id, minted_for)
        VALUES ('PICKS', 'common', '2090-01-01', gen_random_uuid(), 'new_symbol') RETURNING security_id)
      INSERT INTO security_symbols (security_id, source, symbol, valid_from) SELECT i.security_id, x, 'PICKS', '2090-01-01' FROM i, unnest(ARRAY['listing', 'schwab', 'sec']) x;
      SET ROLE picks_check; SELECT string_agg(source, ' ') FROM picks_check.security_symbols WHERE symbol = 'PICKS'; ROLLBACK")" = "listing" ] || fail "081: a symbol that is not an exchange's own is shown"
[ "$(sql "SELECT string_agg(t || ':' || p || ':' || cols, ' ' ORDER BY t, p) FROM (SELECT table_name AS t, privilege_type AS p, string_agg(column_name, ',' ORDER BY column_name) AS cols
      FROM information_schema.column_privileges WHERE grantee = 'picks_check' AND table_schema = 'derived' GROUP BY 1, 2) x")" = "pick_checks:INSERT:answers_known,being_bought,code_version,found,headlines_unread,period,ranked_on,ranking_read_at,run_id,second_source,still_open,symbol pick_checks:SELECT:answers_known,checked_at,period,ranking_read_at pick_headline_answers:SELECT:answered_at,headlines,kind,symbol,words" ] ||
  fail "081: the columns picks_check reads and writes"
bad081 "a read of every event" "permission denied" "SET ROLE picks_check; SELECT count(*) FROM public.events"
# As the login itself, since SET ROLE takes no role settings: an unqualified `events` is headlines alone, and what check.py asks for can be read.
sql "INSERT INTO public.events (received_at, symbol, event_type, source, source_event_id, published_at, known_at, payload, content_hash)
  SELECT now(), 'PICKA', t, 'test081', t, now(), now(), '{\"headline\": \"PICKA to merge\"}', '\\x00' FROM unnest(ARRAY['headline', 'filing']) t"
sql "ALTER ROLE picks_check LOGIN PASSWORD 'picks-test'"
as081() { PGPASSWORD=picks-test psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -h "${PGHOST:-localhost}" -U picks_check -d "$db" -c "$1"; }
[ "$(as081 "SELECT string_agg(event_type, ' ') FROM events WHERE symbol = 'PICKA'")" = "headline" ] || fail "081: what picks_check finds under events"
as081 "SELECT count(*) FROM price_series('PICKA', now())" >/dev/null || fail "081: the price series"
as081 "SELECT count(*) FROM forward_log_entries e WHERE forward_log_tags_free(e.vendor_tags, e.subscription_ids)" >/dev/null || fail "081: the ranking"
as081 "SELECT string_agg(DISTINCT security_id::text, ' ') FROM security_symbols WHERE source = 'listing' AND valid_from <= now() AND coalesce(valid_to, now()) >= now()" >/dev/null || fail "081: the company ids"
[ "$(as081 "SELECT count(*) FROM derived.pick_checks WHERE period = '2027-02' AND checked_at IS NOT NULL")" = 2 ] || fail "081: whether a month is checked"
[ "$(as081 "BEGIN; SELECT pg_try_advisory_lock(hashtext('picks-check')) AND pg_current_wal_insert_lsn() IS NOT NULL; SELECT answers_known FROM derived.pick_checks WHERE period = '2027-02' ORDER BY checked_at DESC LIMIT 1; SELECT count(*) FROM derived.pick_headline_answers; COMMIT" | tr -d '\n')" = t00 ] || fail "081: what a check knew of the answers, under its lock"
[ "$(as081 "SHOW log_min_messages")" = "panic" ] || fail "081: what picks_check has refused would be logged"
sql "ALTER ROLE picks_check NOLOGIN PASSWORD NULL; DELETE FROM public.events WHERE source = 'test081'"
# A lost ledger runs 081 again over its own rows; another role's table is refused.
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '081'"
out="$(migrate 2>&1)" || fail "081 re-run: $out"
[ "$(sql "SELECT count(*) FROM derived.pick_checks")" = 2 ] || fail "081 re-run changed the rows"
if out="$( (
  echo "BEGIN; ALTER TABLE derived.pick_checks OWNER TO pg_monitor;"
  cat "$chart/migrations/081_pick_checks.sql"
  echo "ROLLBACK;"
) | psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d "$db" 2>&1)"; then fail "081: took over another role's table"; fi
grep -q 'derived.pick_checks belongs to another role' <<<"$out" || fail "081: with another role's table: $out"
sql "DELETE FROM derived.pick_checks"
# Rules that have only the names are set right again.
out="$( (
  echo "BEGIN; ALTER TABLE derived.pick_checks DROP CONSTRAINT pick_checks_second, DROP CONSTRAINT pick_checks_no_word,
    ADD CONSTRAINT pick_checks_second CHECK (second_source <> ''), ADD CONSTRAINT pick_checks_no_word CHECK (true);"
  cat "$chart/migrations/081_pick_checks.sql"
  echo "SELECT 'def ' || pg_get_constraintdef(oid) FROM pg_constraint WHERE conname IN ('pick_checks_second', 'pick_checks_no_word') ORDER BY conname; ROLLBACK;"
) | psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" 2>&1)" || fail "081: over rules of the same names: $out"
[[ "$(grep '^def ' <<<"$out" | paste -sd ' ' -)" = *cardinality*agrees*differs* ]] || fail "081: rules that have only the names were kept: $out"
if out="$( (
  echo "BEGIN; DROP TABLE derived.pick_checks CASCADE; GRANT SELECT ON public.orders TO picks_check;"
  cat "$chart/migrations/081_pick_checks.sql"
  echo "ROLLBACK;"
) | psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d "$db" 2>&1)"; then fail "081: took a role that could read already"; fi
grep -q 'rights that are not this file' <<<"$out" || fail "081: with a role that could read already: $out"
if out="$( (
  echo "BEGIN; GRANT pg_monitor TO picks_check;"
  cat "$chart/migrations/081_pick_checks.sql"
  echo "ROLLBACK;"
) | psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d "$db" 2>&1)"; then fail "081: took a role with rights of its own"; fi
grep -q 'rights that are not this file' <<<"$out" || fail "081: with a role that has rights of its own: $out"

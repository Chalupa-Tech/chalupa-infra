# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 023
# Rights: marketstore loses INSERT,UPDATE,DELETE on headline_tags headlines_tagged headline_tagger_names
echo "== headline tags (023): the tagger adds and never changes, each tag stays with its content, the view takes the newest version"
hx() { printf '%064d' "$1"; } # a 32-byte content hash, as hex
ev() {                        # id symbol(quoted or NULL) received_at hash [type] [supersedes]
  sql "INSERT INTO events (received_at, symbol, event_type, source, source_event_id, known_at, payload, content_hash, supersedes)
       VALUES ('$3', $2, '${5:-headline}', 'finnhub', '$1', '$3', '{}', decode('$(hx "$4")', 'hex'), ${6:-NULL}) RETURNING event_id"
}
tag() { # id version class type [hash] [received_at]
  sql "SET ROLE headline_tagger; INSERT INTO headline_tags
         (source, source_event_id, symbol, received_at, content_hash, method, method_version, subject_class, event_type, event_type_validated)
       VALUES ('finnhub', '$1', 'TST', '${6:-2026-12-01 10:00Z}', decode('$(hx "${5:-1}")', 'hex'), split_part('$2', '-', 1), '$2', '$3', '$4', false)
       ON CONFLICT (source, source_event_id, symbol, received_at, content_hash, method_version) DO NOTHING"
}
tagged() { sql "SELECT coalesce(method_version, '-') || ' ' || coalesce(subject_class, '-') || ' ' || coalesce(headline_type, '-') FROM headlines_tagged WHERE source_event_id = '$1'"; }
refused() { # what: the tag call before it must have failed
  fail "headline_tags accepted $1"
}
old="$(ev news:t1:TST "'TST'" '2026-12-01 09:00Z' 9)"
ev news:t1:TST "'TST'" '2026-12-01 10:00Z' 1 headline "$old" >/dev/null
ev news:t2:TST "'TST'" '2026-12-01 10:00Z' 1 >/dev/null
ev general:t3 NULL '2026-12-01 10:00Z' 1 >/dev/null
ev news:t4:TST "'TST'" '2026-12-01 10:00Z' 1 rating_change >/dev/null
# the superseded revision's tag, and a tag of other content under the current row's key, are not the current row's
tag news:t1:TST namematch-99 about deal 9 '2026-12-01 09:00Z'
tag news:t1:TST namematch-98 about legal 2
tag news:t1:TST namematch-97 about management 1 '2026-12-01 09:00Z'
[ "$(tagged news:t1:TST)" = "- - -" ] || fail "headlines_tagged joins another row's tag: $(tagged news:t1:TST)"
tag news:t1:TST namematch-10 about deal
tag news:t1:TST namematch-2 not other
tag news:t1:TST namematch-10 not other
[ "$(sql "SELECT count(*) FROM headline_tags")" = 5 ] || fail "a redelivered tag was written again"
[ "$(tagged news:t1:TST)" = "namematch-10 about deal" ] || fail "headlines_tagged: $(tagged news:t1:TST)"
tag news:t1:TST zmatch-10 about product
sql "UPDATE headline_tags SET tagged_at = now() - interval '1 minute' WHERE method_version = 'zmatch-10'"
[ "$(tagged news:t1:TST)" = "zmatch-10 about product" ] || fail "two methods at one number: $(tagged news:t1:TST)"
# A tag of another source or symbol under the same id is not this headline's.
sql "INSERT INTO headline_tags SELECT 'other', source_event_id, symbol, received_at, content_hash, method, 'zmatch-20', subject_class, event_type, event_type_validated, company_name, tagged_at FROM headline_tags WHERE method_version = 'zmatch-10'"
sql "INSERT INTO headline_tags SELECT source, source_event_id, 'ZZZ', received_at, content_hash, method, 'zmatch-30', subject_class, event_type, event_type_validated, company_name, tagged_at FROM headline_tags WHERE source = 'finnhub' AND method_version = 'zmatch-10'"
[ "$(tagged news:t1:TST)" = "zmatch-10 about product" ] || fail "headlines_tagged joins another source's or symbol's tag: $(tagged news:t1:TST)"
[ "$(sql "SELECT method || ' ' || event_type_validated || ' ' || coalesce(company_name, '-') || ' ' || (tagged_at > now() - interval '1 hour') FROM headlines_tagged WHERE source_event_id = 'news:t1:TST'")" = "zmatch false - true" ] ||
  fail "headlines_tagged does not show the tag's own columns"
sql "UPDATE headline_tags SET company_name = 'Test Co', event_type_validated = true WHERE method_version = 'zmatch-10' AND source = 'finnhub' AND symbol = 'TST'"
[ "$(sql "SELECT company_name || ' ' || event_type_validated FROM headlines_tagged WHERE source_event_id = 'news:t1:TST'")" = "Test Co true" ] ||
  fail "headlines_tagged does not show the tag's name and validation"
[ "$(sql "SELECT count(*) FROM (
     SELECT event_id, received_at, known_at, published_at, source, source_event_id, symbol, payload FROM headlines_tagged
     EXCEPT SELECT event_id, received_at, known_at, published_at, source, source_event_id, symbol, payload FROM events) x")" = 0 ] ||
  fail "headlines_tagged changes an event's columns"
[ "$(sql "SELECT count(*) FROM headlines_tagged WHERE source_event_id = 'news:t1:TST' AND event_id IS NOT NULL AND received_at = '2026-12-01 10:00Z'
     AND known_at = '2026-12-01 10:00Z' AND source = 'finnhub' AND symbol = 'TST' AND payload = '{}'::jsonb")" = 1 ] ||
  fail "headlines_tagged does not show the event's columns"
# Only finnhub's headlines, and only the current revision of each.
sql "INSERT INTO events (received_at, symbol, event_type, source, source_event_id, known_at, payload, content_hash)
     VALUES ('2026-12-01 10:00Z', 'TST', 'headline', 'other', 'news:t5:TST', '2026-12-01 10:00Z', '{}', decode('$(hx 1)', 'hex'))"
[ -z "$(tagged news:t5:TST)" ] || fail "another source's headline is in headlines_tagged"
[ "$(sql "SELECT count(*) FROM headlines_tagged WHERE source_event_id = 'news:t1:TST'")" = 1 ] || fail "a superseded revision is in headlines_tagged"
[ "$(tagged news:t2:TST)" = "- - -" ] || fail "an untagged headline is missing from headlines_tagged"
[ "$(tagged general:t3)" = "- - -" ] || fail "a headline with no symbol is missing from headlines_tagged"
[ -z "$(tagged news:t4:TST)" ] || fail "an event that is no headline is in headlines_tagged"
if out="$(tag news:t2:TST namematch-1 not deal 2>&1)"; then refused "an event type on a headline not about the company"; fi
if out="$(tag news:t2:TST namematch-01 about deal 2>&1)"; then refused "a version with a leading zero"; fi
if out="$(tag news:t2:TST namematch about deal 2>&1)"; then refused "a version with no number"; fi
if out="$(tag news:t2:TST namematch-1x about deal 2>&1)"; then refused "a version with more after its number"; fi
if out="$(tag news:t2:TST namematch-1234567 about deal 2>&1)"; then refused "a version number too long to order"; fi
if out="$(tag news:t2:TST namematch-1 maybe other 2>&1)"; then refused "an unknown subject class"; fi
if out="$(tag news:t2:TST namematch-1 about rumour 2>&1)"; then refused "an unknown event type"; fi
if out="$(sql "INSERT INTO headline_tags SELECT source, source_event_id, symbol, received_at, content_hash, 'other', 'namematch-500', subject_class, event_type, event_type_validated, company_name, tagged_at FROM headline_tags LIMIT 1" 2>&1)"; then refused "a version of another method"; fi
# Every event type the tagger writes is taken, and none of them without the subject.
n=100
for type in results guidance deal legal management product analyst regulatory other; do
  n=$((n + 1))
  tag news:types:TST "namematch-$n" about "$type"
  [ "$type" = other ] && continue
  if out="$(tag news:types:TST "namematch-$((n + 100))" not "$type" 2>&1)"; then refused "$type on a headline not about the company"; fi
done
# The columns, their nullability and defaults, and the key.
cols="$(sql "SELECT string_agg(column_name || ':' || data_type || ':' || is_nullable || ':' || coalesce(column_default, '-'), ' ' ORDER BY ordinal_position)
  FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'headline_tags'")"
[ "$cols" = "source:text:NO:- source_event_id:text:NO:- symbol:text:NO:- received_at:timestamp with time zone:NO:- content_hash:bytea:NO:- method:text:NO:- method_version:text:NO:- subject_class:text:NO:- event_type:text:NO:- event_type_validated:boolean:NO:- company_name:text:YES:- tagged_at:timestamp with time zone:NO:now()" ] ||
  fail "headline_tags columns: $cols"
[ "$(sql "SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid = 'public.headline_tags'::regclass AND contype = 'p'")" = "PRIMARY KEY (source, source_event_id, symbol, received_at, content_hash, method_version)" ] ||
  fail "headline_tags key"
if out="$(sql "INSERT INTO headline_tags VALUES ('finnhub', 'x', 'TST', now(), '\\x00', 'namematch', 'namematch-1', 'not', 'other', false)" 2>&1)"; then fail "a short content hash was taken"; fi
if out="$(sql "INSERT INTO headline_tags VALUES ('finnhub', 'x', 'TST', now(), decode(repeat('00', 33), 'hex'), 'namematch', 'namematch-1', 'not', 'other', false)" 2>&1)"; then fail "a long content hash was taken"; fi
# The names: every spelling in the newest listing of each symbol, at most thirty days back.
listing() { # days_ago run_digit source symbol name
  sql "INSERT INTO listing_snapshots (run_id, snapshot_date, source, symbol, name, security_class, raw, received_at)
       VALUES ('0000000$2-0000-0000-0000-000000000023', current_date - $1, '$3', '$4', $5, 'common', '{}', now())"
}
run() { # run_digit: completes it with the counts its rows have, as the guard requires
  sql "INSERT INTO listing_snapshot_runs (run_id, snapshot_date, row_counts, status, completed_at)
       SELECT run_id, snapshot_date, jsonb_object_agg(source, n), 'complete', now()
         FROM (SELECT run_id, snapshot_date, source, count(*) AS n FROM listing_snapshots
                WHERE run_id = '0000000$1-0000-0000-0000-000000000023' GROUP BY 1, 2, 3) c
        GROUP BY 1, 2"
}
listing 40 1 nasdaqlisted OLD023 "'Long Gone Inc'"
run 1
listing 2 2 nasdaqlisted REN023 "'Before Corp'"
listing 2 2 nasdaqlisted GONE023 "'Delisted Corp'"
listing 2 2 nasdaqlisted NONE023 "'Former Holder Inc'"
run 2
listing 1 3 nasdaqlisted REN023 "'After Corp - Common Stock'"
listing 1 3 sec_company_tickers REN023 "'AFTER CORP'"
listing 1 3 otherlisted REN023 NULL
listing 1 3 nasdaqlisted NONE023 NULL
run 3
names="$(sql "SET ROLE headline_tagger; SELECT string_agg(symbol || '=' || name, ';' ORDER BY symbol, name COLLATE \"C\") FROM headline_tagger_names WHERE symbol LIKE '%023'")"
[ "$names" = "GONE023=Delisted Corp;REN023=AFTER CORP;REN023=After Corp - Common Stock" ] || fail "headline_tagger_names: $names"
sql "SET listing.allow_delete = on; DELETE FROM listing_snapshot_runs WHERE run_id::text LIKE '%-000000000023'; DELETE FROM listing_snapshots WHERE symbol LIKE '%023'"
if out="$(sql "SET ROLE headline_tagger; SELECT count(*) FROM listing_snapshots_latest" 2>&1)"; then fail "headline_tagger reads the listing view itself"; fi
if out="$(sql "SET ROLE headline_tagger; UPDATE headline_tags SET subject_class = 'about'" 2>&1)"; then fail "headline_tagger updated a tag"; fi
if out="$(sql "SET ROLE headline_tagger; DELETE FROM headline_tags" 2>&1)"; then fail "headline_tagger deleted a tag"; fi
# Every privilege it holds on any relation, whole table or any column: exactly these three.
holds="$(sql "SELECT string_agg(n.nspname || '.' || c.relname || ':' || p.priv, ' ' ORDER BY n.nspname, c.relname, p.priv) FROM pg_class c
  JOIN pg_namespace n ON n.oid = c.relnamespace
  CROSS JOIN (VALUES ('SELECT'), ('INSERT'), ('UPDATE'), ('DELETE'), ('TRUNCATE'), ('REFERENCES'), ('TRIGGER')) p(priv)
  WHERE c.relkind IN ('r', 'v', 'm', 'p', 'f') AND n.nspname NOT IN ('pg_catalog', 'information_schema')
    AND n.nspname NOT LIKE '\\_timescaledb%' AND n.nspname NOT LIKE 'timescaledb\\_%'
    AND CASE WHEN p.priv IN ('SELECT', 'INSERT', 'UPDATE', 'REFERENCES') THEN has_any_column_privilege('headline_tagger', c.oid, p.priv)
             ELSE has_table_privilege('headline_tagger', c.oid, p.priv) END")"
[ "$holds" = "public.headline_tagger_names:SELECT public.headline_tags:INSERT public.headline_tags:SELECT" ] || fail "headline_tagger holds: $holds"
[ "$(sql "SELECT concat_ws(' ', rolsuper, rolcreaterole, rolcreatedb, rolbypassrls, rolreplication, rolcanlogin, array_to_string(rolconfig, ','),
     (SELECT count(*) FROM pg_auth_members m WHERE m.member = r.oid)) FROM pg_roles r WHERE rolname = 'headline_tagger'")" = "f f f f f f statement_timeout=30s 0" ] ||
  fail "headline_tagger's attributes"
# Every grant on the three objects to anyone but their owner, column grants and grant options included:
# the tagger adds, and the store and Grafana read.
acl="$(sql "SELECT string_agg(o || ':' || grantee || ':' || privilege || grantable, ' ' ORDER BY o::text COLLATE \"C\", grantee::text COLLATE \"C\", privilege COLLATE \"C\") FROM (
    SELECT c.relname AS o, coalesce(r.rolname, 'PUBLIC') AS grantee, a.privilege_type AS privilege,
           CASE WHEN a.is_grantable THEN '*' ELSE '' END AS grantable
      FROM pg_class c
      CROSS JOIN LATERAL (
        SELECT * FROM aclexplode(c.relacl)
        UNION ALL
        SELECT x.* FROM pg_attribute t CROSS JOIN LATERAL aclexplode(t.attacl) x WHERE t.attrelid = c.oid
      ) a
      LEFT JOIN pg_roles r ON r.oid = a.grantee
     WHERE c.oid IN ('public.headline_tags'::regclass, 'public.headlines_tagged'::regclass, 'public.headline_tagger_names'::regclass)
       AND a.grantee <> c.relowner) g")"
[ "$acl" = "headline_tagger_names:grafana:SELECT headline_tagger_names:headline_tagger:SELECT headline_tagger_names:marketstore:SELECT headline_tags:grafana:SELECT headline_tags:headline_tagger:INSERT headline_tags:headline_tagger:SELECT headline_tags:marketstore:SELECT headlines_tagged:grafana:SELECT headlines_tagged:marketstore:SELECT" ] ||
  fail "grants on the headline tag objects: $acl"
[ "$(sql "SELECT count(*) FROM pg_auth_members m JOIN pg_roles r ON r.oid IN (m.member, m.roleid) WHERE r.rolname = 'headline_tagger'")" = 0 ] ||
  fail "headline_tagger is in another role, or another role is in it"
# 023 refuses a table an application role made first.
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '023'"
sql "ALTER TABLE public.headline_tags OWNER TO papertrader"
if out="$(migrate 2>&1)"; then fail "023 adopted a table another role owns"; fi
grep -q "refusing to adopt" <<<"$out" || fail "023 failed for another reason: $out"
sql "ALTER TABLE public.headline_tags OWNER TO CURRENT_USER"
sql "ALTER VIEW public.headlines_tagged OWNER TO papertrader"
if out="$(migrate 2>&1)"; then fail "023 adopted a view another role owns"; fi
sql "ALTER VIEW public.headlines_tagged OWNER TO CURRENT_USER"
sql "ALTER VIEW public.headline_tagger_names OWNER TO papertrader"
if out="$(migrate 2>&1)"; then fail "023 adopted a names view another role owns"; fi
sql "ALTER VIEW public.headline_tagger_names OWNER TO CURRENT_USER"
out="$(migrate)" || fail "023 after the owners are back: $out"
# A lost ledger row runs 023 again over its own objects and rows.
before="$(sql "SELECT count(*) FROM headline_tags") $(tagged news:t1:TST)"
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '023'"
out="$(migrate)" || fail "023 re-run: $out"
[ "$(sql "SELECT count(*) FROM headline_tags") $(tagged news:t1:TST)" = "$before" ] || fail "023 re-run changed rows or the view"
sql "DELETE FROM headline_tags; DELETE FROM events WHERE source_event_id IN ('news:t1:TST', 'news:t2:TST', 'general:t3', 'news:t4:TST', 'news:t5:TST')"

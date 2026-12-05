package inventory

import (
	"os"
	"path/filepath"
	"reflect"
	"testing"
)

func TestCreatedRelations(t *testing.T) {
	sql := `
-- CREATE TABLE commented_out (x int);
/* CREATE VIEW also_out AS select 1; */
CREATE TABLE IF NOT EXISTS quotes (time timestamptz);
create or replace view public.candle_gaps as select 1;
CREATE MATERIALIZED VIEW IF NOT EXISTS candles_1h WITH (timescaledb.continuous) AS select 1;
CREATE TABLE IF NOT EXISTS migrations.schema_migrations (name text);
CREATE TEMP TABLE scratch (x int);
CREATE UNLOGGED TABLE staging (x int);
CREATE TABLE public."Quotes" (x int);
CREATE TABLE IF NOT EXISTS "Odd"""."Name" (x int);
CREATE TABLE quotesé (x int);
CREATE TABLE "a--b" (x int); /* outer /* nested CREATE TABLE hidden (x int); */ still comment */
SELECT '-- not a comment'; CREATE TABLE after_string (x int);
COMMENT ON TABLE quotes IS $c$ starts /* here $c$; CREATE TABLE after_dollar (x int);
CREATE FUNCTION f() RETURNS int AS $$ select $1 /* x */ $$ LANGUAGE sql; CREATE TABLE after_body (x int);
CREATE TABLE quoteś (x int);
SELECT * INTO public.select_into FROM quotes;
SELECT * INTO TEMP scratch2 FROM quotes;
WITH s AS (SELECT 1) INSERT INTO quotes SELECT * FROM s;
CREATE FUNCTION g() RETURNS int AS $$ DECLARE v int; BEGIN SELECT 1 INTO v; RETURN v; END $$ LANGUAGE plpgsql;
ALTER TABLE public.movers RENAME TO mover_snapshots;
ALTER TABLE IF EXISTS quotes SET SCHEMA archive;
ALTER TABLE quotes RENAME COLUMN x TO y;
SET LOCAL search_path = review_archive, public;
CREATE TABLE events (x int);
SET search_path TO "$user", public;
CREATE TABLE back_in_public (x int);
CREATE SCHEMA archive2 CREATE TABLE orders (x int) CREATE VIEW v AS SELECT 1;
CREATE SCHEMA AUTHORIZATION joe CREATE TABLE t (x int);
CREATE TABLE after_schema (x int);
SELECT 1 AS last_insert INTO public.alias_probe;
SELECT 1 AS insert INTO public.alias_probe2;
`
	got := CreatedRelations(sql)
	want := []string{"public.quotes", "public.candle_gaps", "public.candles_1h", "migrations.schema_migrations",
		"public.staging", "public.Quotes", `Odd".Name`, "public.quotesé", "public.a--b", "public.after_string",
		"public.after_dollar", "public.after_body", "public.quoteś", "review_archive.events", "public.back_in_public",
		"archive2.orders", "archive2.v", "joe.t", "public.after_schema", "public.select_into", "public.alias_probe", "public.alias_probe2",
		"public.mover_snapshots", "archive.quotes"}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("got %v, want %v", got, want)
	}
}

func TestStreamsAndPolicies(t *testing.T) {
	root := t.TempDir()
	put := func(rel, body string) {
		p := filepath.Join(root, rel)
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	put(AlertRuleSources[0], `expr: x{stream_name="EVENTS"} or y{stream_name="SCHWAB_MARKET",consumer_name="a"} or z{stream_name = "SPACED"}`)
	put("k8s/apps/schwab/timescaledb/templates/configmap-init-sql.yaml", `
    SELECT add_retention_policy('quotes', INTERVAL '30 days', if_not_exists => TRUE);
    SELECT add_compression_policy('quotes', INTERVAL '7 days');
    SELECT add_retention_policy ('events', INTERVAL '7 days');
    -- SELECT add_retention_policy('candles', INTERVAL '1 day');
`)
	s, err := Streams(root)
	if err != nil {
		t.Fatal(err)
	}
	if len(s) != 3 || s["EVENTS"] == "" || s["SCHWAB_MARKET"] == "" || s["SPACED"] == "" {
		t.Fatalf("streams %v", s)
	}
	p, err := Policies(root)
	if err != nil {
		t.Fatal(err)
	}
	if len(p) != 3 || p[1].Table != "public.quotes" || p[1].Kind != "retention" || p[1].Interval != "30 days" || p[2].Kind != "compression" {
		t.Fatalf("policies %+v", p)
	}
	// A later migration replaces one and removes another.
	put("k8s/apps/schwab/timescaledb/migrations/001_x.sql", `
SELECT remove_compression_policy('quotes');
SELECT add_compression_policy('quotes', INTERVAL '3 days');
SELECT remove_retention_policy('events', if_exists => true);
SELECT add_retention_policy(relation => 'paper_fills', drop_after => INTERVAL '7 days');
SELECT add_compression_policy(tbl, INTERVAL '1 day');
`)
	p, err = Policies(root)
	if err != nil {
		t.Fatal(err)
	}
	if len(p) != 4 || p[3].Kind != "compression" || p[3].Interval != "3 days" || p[2].Interval != "30 days" || p[1].Table != "public.paper_fills" || p[1].Interval != "7 days" ||
		p[0].Table != "(table not a literal in k8s/apps/schwab/timescaledb/migrations/001_x.sql)" {
		t.Fatalf("policies after migration %+v", p)
	}
}

func TestBootstrapRefsFollowed(t *testing.T) {
	root := t.TempDir()
	put := func(rel, body string) {
		p := filepath.Join(root, rel)
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	put("k8s/apps/schwab/timescaledb/templates/cluster.yaml", `
      postInitApplicationSQLRefs:
        configMapRefs:
          - name: extra-sql
            key: extra.sql
`)
	put("k8s/apps/schwab/timescaledb/templates/extra.yaml", "metadata:\n  name: extra-sql\ndata:\n  extra.sql: |\n    CREATE TABLE hidden_probe (x int);\n")
	r, err := Relations(root)
	if err != nil {
		t.Fatal(err)
	}
	if r["public.hidden_probe"] == "" {
		t.Fatalf("relations %v", r)
	}
	put("k8s/apps/schwab/timescaledb/templates/cluster.yaml", "          - name: missing-sql\n            key: x.sql\n")
	if _, err := Relations(root); err == nil {
		t.Fatal("an unresolvable reference passed")
	}
}

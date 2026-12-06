package source

import (
	"strings"
)

// SQL is where psql runs: the database pod and database, read-only.
type SQL struct {
	Namespace, Pod, Container, Database string
}

// sqlPrelude drops the exec'd superuser to the read-only predefined role and
// pins the search path, so no function an application role created in
// public can be picked up; TimescaleDB calls are schema-qualified and given
// exact argument types.
const sqlPrelude = "set role pg_read_all_data; set search_path = pg_catalog; "

// PGOptions makes every statement read-only with a 30 s timeout.
const PGOptions = "PGOPTIONS=-c default_transaction_read_only=on -c statement_timeout=30000"

// Query runs one SELECT read-only and returns its rows as one JSON array of
// objects, made by PostgreSQL itself (jsonb_agg), so no field is split or
// parsed by hand. guard, when given, is a statement run first in the same
// session that must print exactly 1 (see Guard).
func (f *Fetcher) Query(read string, db SQL, guard, query string) (*Doc, *Problem) {
	stmt := sqlPrelude
	if guard != "" {
		stmt += guard + "; "
	}
	stmt += "select coalesce(jsonb_agg(to_jsonb(t)), '[]'::jsonb) from (" + query + ") t"
	out, p := f.run(read, "-n", db.Namespace, "exec", db.Pod, "-c", db.Container, "--",
		"env", PGOptions, "psql", "-X", "-q", "-d", db.Database, "-At", "-v", "ON_ERROR_STOP=1", "-c", stmt)
	if p != nil {
		return nil, p
	}
	lines := strings.Split(strings.TrimRight(string(out), "\n"), "\n")
	if guard != "" {
		if len(lines) != 2 || lines[0] != "1" {
			f.logf("%s: guard output not the one row 1", read)
			return nil, f.failed(&Problem{Read: read, Kind: Guarded})
		}
		lines = lines[1:]
	}
	if len(lines) != 1 {
		f.logf("%s: %d output lines, want 1", read, len(lines))
		return nil, f.failed(&Problem{Read: read, Kind: NotJSON})
	}
	return f.decode(read, []byte(lines[0]))
}

// QuoteIdent quotes a schema.name for SQL.
func QuoteIdent(s string) string {
	parts := strings.Split(s, ".")
	for i, p := range parts {
		parts[i] = `"` + strings.ReplaceAll(p, `"`, `""`) + `"`
	}
	return strings.Join(parts, ".")
}

// Literal quotes a string for SQL.
func Literal(s string) string { return "'" + strings.ReplaceAll(s, "'", "''") + "'" }

// Guard is the statement that makes a scan of an application-owned table
// safe: it takes the ACCESS SHARE lock a SELECT takes anyway (so the
// relation cannot be swapped before the scan), then checks that it is a
// plain or partitioned table without row-level security, none of whose
// descendants (partitions, inherited tables, chunks) is foreign or has it, and, when given, that the time column has a
// built-in date or time type. Otherwise it fails before any row is read.
func Guard(target, timeCol string) string {
	lit := Literal(QuoteIdent(target))
	// Every descendant, through partitioning or plain inheritance (a
	// hypertable's chunks are inherited): a scan of the table reads them all.
	cond := "c.oid = " + lit + "::regclass and c.relkind in ('r', 'p') and not c.relrowsecurity and not exists " +
		"(with recursive t(relid) as (select " + lit + "::regclass::oid union select i.inhrelid from pg_catalog.pg_inherits i join t on i.inhparent = t.relid) " +
		"select 1 from t join pg_catalog.pg_class f on f.oid = t.relid where f.relkind = 'f' or f.relrowsecurity)"
	from := "pg_class c"
	if timeCol != "" {
		from += " join pg_attribute a on a.attrelid = c.oid"
		cond += " and a.attname = " + Literal(timeCol) + " and not a.attisdropped and a.atttypid in ('timestamptz'::regtype, 'timestamp'::regtype, 'date'::regtype)"
	}
	return "lock table " + QuoteIdent(target) + " in access share mode; select case when exists (select 1 from " + from + " where " + cond + ") then 1 " +
		"else (select " + Literal("guard: "+target+" is not a plain table with a built-in time column") + "::text)::int4 end"
}

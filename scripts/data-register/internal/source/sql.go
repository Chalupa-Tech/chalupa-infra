package source

import (
	"bytes"
	"encoding/json"
	"io"
	"regexp"
	"strings"
)

// SQL is where psql runs: the database pod and database, read-only.
type SQL struct {
	Namespace, Pod, Container, Database string
}

// sqlPrelude drops the exec'd superuser to the read-only predefined role and
// pins the search path, so no function an application role created in
// public can be picked up; TimescaleDB calls are schema-qualified and given
// exact argument types. Interval text is in one style whatever the server's
// default is.
const sqlPrelude = "set role pg_read_all_data; set search_path = pg_catalog; set intervalstyle = 'postgres'; "

// PGOptions makes every statement read-only with a 30 s timeout.
const PGOptions = "PGOPTIONS=-c default_transaction_read_only=on -c statement_timeout=30000"

// Guard names the table a scan reads and what must hold for it to be read
// (see Guard): its time column, and the oid the catalog read gave it, so a
// table replaced under the same name since then is not scanned as the one
// the catalog measured (e4#42).
type Guard struct {
	Target, TimeCol, OID string
}

// Query runs one SELECT read-only and returns its rows as one JSON array of
// objects, made by PostgreSQL itself (jsonb_agg), so no field is split or
// parsed by hand.
//
// The SELECT is bracketed (brief P8): the same session prints a token
// before and after it, and the three answers are read as a stream of JSON
// values, never split on lines (P10). The token is the server's start time
// (an in-place restart keeps the pod, O9a; Q5) and the database's oid, and
// for a guarded scan the target's oid and every descendant's (an ATTACH
// PARTITION does not wait for the scan's lock, Q4a; Q4b). Tokens that
// differ before and after, or from the first token this Fetcher saw, or a
// target oid other than the catalog's, make the read a Moved problem: the
// rows may describe two moments or two servers.
func (f *Fetcher) Query(read string, db SQL, g *Guard, query string) (*Doc, *Problem) {
	rows, p := f.bracketed(read, db, g, query)
	if p != nil {
		return nil, p
	}
	d, p := f.decode(read, rows)
	if p != nil {
		return nil, p
	}
	d.s.rows = true
	return d, nil
}

// Rows is Query for a caller that states each field's shape itself: it
// decodes the rows into dst, a pointer to a slice of structs, and refuses
// a field dst does not have. What is in a string is the caller's to check.
func (f *Fetcher) Rows(read string, db SQL, query string, dst any) *Problem {
	rows, p := f.bracketed(read, db, nil, query)
	if p != nil {
		return p
	}
	d := json.NewDecoder(bytes.NewReader(rows))
	d.DisallowUnknownFields()
	if err := d.Decode(dst); err != nil {
		f.logf("%s: the rows do not have the expected fields", read)
		return f.failed(&Problem{Read: read, Kind: Shape})
	}
	return nil
}

// bracketed runs the query between its two tokens and returns its rows.
func (f *Fetcher) bracketed(read string, db SQL, g *Guard, query string) (json.RawMessage, *Problem) {
	tok := sqlToken(g)
	stmt := sqlPrelude
	if g != nil {
		stmt += "lock table " + QuoteIdent(g.Target).quoted + " in access share mode; "
	}
	stmt += tok + "; select coalesce(jsonb_agg(to_jsonb(t)), '[]'::jsonb) from (" + query + ") t; " + tok
	out, p := f.run(read, "-n", db.Namespace, "exec", db.Pod, "-c", db.Container, "--",
		"env", PGOptions, "psql", "-X", "-q", "-d", db.Database, "-At", "-v", "ON_ERROR_STOP=1", "-c", stmt)
	if p != nil {
		return nil, p
	}
	vals, ok := jsonStream(out)
	if !ok || len(vals) != 3 {
		f.logf("%s: %d JSON values in the answer, want 3", read, len(vals))
		return nil, f.failed(&Problem{Read: read, Kind: NotJSON})
	}
	before, after := string(vals[0]), string(vals[2])
	if before != after {
		f.logf("%s: the server or the table changed during the read", read)
		return nil, f.failed(&Problem{Read: read, Kind: Moved})
	}
	td, tp := f.decode(read, vals[0])
	if tp != nil {
		return nil, tp
	}
	started, ok1 := td.str("started")
	dbOID, ok2 := td.str("db")
	if !ok1 || !ok2 || started == "" || dbOID == "" {
		return nil, f.failed(&Problem{Read: read, Kind: Shape})
	}
	server := started + "/" + dbOID
	switch {
	case f.server == "":
		f.server = server
	case f.server != server:
		f.logf("%s: another server process than the first read's", read)
		f.Moved = true
		return nil, f.failed(&Problem{Read: read, Kind: Moved})
	}
	if g != nil {
		// the guard answers true or raises: anything else (false, null,
		// absent) is not a guard that held (Codex review 345 #2)
		rel, _ := td.str("rel")
		held, ok := td.boolean("guard")
		if !ok || !held {
			f.logf("%s: the guard on %s did not hold", read, g.Target)
			return nil, f.failed(&Problem{Read: read, Kind: Shape})
		}
		if g.OID == "" || rel != g.OID {
			f.logf("%s: %s is not the relation the catalog read", read, g.Target)
			return nil, f.failed(&Problem{Read: read, Kind: Moved})
		}
	}
	return vals[1], nil
}

// jsonStream splits a body into its top-level JSON values, whatever
// whitespace or line endings separate them.
func jsonStream(b []byte) ([][]byte, bool) {
	dec := json.NewDecoder(bytes.NewReader(b))
	var out [][]byte
	for {
		var m json.RawMessage
		err := dec.Decode(&m)
		if err == io.EOF {
			return out, true
		}
		if err != nil {
			return out, false
		}
		out = append(out, m)
	}
}

// sqlToken is the statement that prints the bracket token; for a guarded
// scan it also runs the guard, which fails the statement (and so the whole
// session, ON_ERROR_STOP) when the target is not safe to scan.
func sqlToken(g *Guard) string {
	fields := `'started', to_char(pg_postmaster_start_time() at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'), ` +
		`'db', (select oid::text from pg_database where datname = current_database())`
	if g != nil {
		lit := Literal(QuoteIdent(g.Target).quoted)
		fields += `, 'rel', ` + lit + `::regclass::oid::text, 'parts', (with recursive t(relid) as (select ` + lit +
			`::regclass::oid union select i.inhrelid from pg_catalog.pg_inherits i join t on i.inhparent = t.relid) ` +
			`select jsonb_agg(relid::text order by relid) from t), 'guard', ` + guardCheck(g.Target, g.TimeCol, g.OID)
	}
	return "select jsonb_build_object(" + fields + ")"
}

// Ident is a quoted SQL identifier: the only text a query may hold that
// is not a constant (collect's static check), since quoting makes it a
// name and never a clause. It is made only by QuoteIdent: no conversion
// from a string makes one.
type Ident struct{ quoted string }

// String is the quoted name, for a query's text.
func (i Ident) String() string { return i.quoted }

// QuoteIdent quotes a schema.name for SQL.
func QuoteIdent(s string) Ident {
	parts := strings.Split(s, ".")
	for i, p := range parts {
		parts[i] = `"` + strings.ReplaceAll(p, `"`, `""`) + `"`
	}
	return Ident{strings.Join(parts, ".")}
}

// Literal quotes a string for SQL.
func Literal(s string) string { return "'" + strings.ReplaceAll(s, "'", "''") + "'" }

// guardCheck is the expression that makes a scan of an application-owned
// table safe: true when it is a plain or partitioned table without
// row-level security, none of whose descendants (partitions, inherited
// tables, chunks) is foreign or has it, and, when given, whose time column
// has a built-in date or time type; otherwise it raises an error before any
// row is read. Query takes the ACCESS SHARE lock a SELECT takes anyway
// first, so the relation cannot be dropped or swapped during the read.
//
// The oid the catalog read gave the target is part of the guard, so a
// table replaced under the same name raises the error before the scan,
// not after it (Codex review 345 #2). An oid that is not a number is no
// oid: the guard cannot hold.
var wholeNumber = regexp.MustCompile(`^[0-9]+$`)

func guardCheck(target, timeCol, oid string) string {
	lit := Literal(QuoteIdent(target).quoted)
	if !wholeNumber.MatchString(oid) {
		oid = "0"
	}
	// Every descendant, through partitioning or plain inheritance (a
	// hypertable's chunks are inherited): a scan of the table reads them all.
	cond := "c.oid = " + lit + "::regclass and c.oid = " + Literal(oid) + "::oid and c.relkind in ('r', 'p') and not c.relrowsecurity and not exists " +
		"(with recursive t(relid) as (select " + lit + "::regclass::oid union select i.inhrelid from pg_catalog.pg_inherits i join t on i.inhparent = t.relid) " +
		"select 1 from t join pg_catalog.pg_class f on f.oid = t.relid where f.relkind = 'f' or f.relrowsecurity)"
	from := "pg_class c"
	if timeCol != "" {
		from += " join pg_attribute a on a.attrelid = c.oid"
		cond += " and a.attname = " + Literal(timeCol) + " and not a.attisdropped and a.atttypid in ('timestamptz'::regtype, 'timestamp'::regtype, 'date'::regtype)"
	}
	return "(case when exists (select 1 from " + from + " where " + cond + ") then true " +
		"else (select " + Literal("guard: "+target+" is not a plain table with a built-in time column") + "::text)::bool end)"
}

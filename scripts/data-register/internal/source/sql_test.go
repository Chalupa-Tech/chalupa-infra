package source

import (
	"strings"
	"testing"
)

const tokA = `{"db": "16384", "started": "2026-12-01T00:00:00.000000Z", "rel": "1001", "parts": ["1001", "1002"], "guard": true}`

func sqlAnswer(before, rows, after string) []byte {
	return []byte(before + "\n" + rows + "\n" + after + "\n")
}

func query(t *testing.T, f *Fetcher, g *Guard) (*Doc, *Problem) {
	t.Helper()
	return f.Query("sql:t", SQL{Namespace: "db", Pod: "p", Container: "c", Database: "d"}, g, "select 1 as n")
}

// psql's answer is read as a stream of JSON values: line endings and line
// breaks inside a value are not framing (P10): e2#82, e2#84, e2#92.
func TestQueryReadsAJSONStream(t *testing.T) {
	g := &Guard{Target: "public.t", OID: "1001"}
	for name, body := range map[string][]byte{
		"lines":           sqlAnswer(tokA, `[{"n": 1}]`, tokA),
		"crlf":            []byte(strings.ReplaceAll(string(sqlAnswer(tokA, `[{"n": 1}]`, tokA)), "\n", "\r\n")),
		"multi-line JSON": sqlAnswer(strings.ReplaceAll(tokA, ", ", ",\n  "), "[\n  {\"n\": 1}\n]", strings.ReplaceAll(tokA, ", ", ",\n  ")),
	} {
		f := &Fetcher{R: on(&fakeRunner{body: body})}
		d, p := query(t, f, g)
		if p != nil {
			t.Errorf("%s: %v", name, p)
			continue
		}
		if rows := d.Elems(); len(rows) != 1 {
			t.Errorf("%s: rows %v", name, rows)
		}
	}
	f := &Fetcher{R: on(&fakeRunner{body: []byte(`[{"n": 1}]`)})}
	if _, p := query(t, f, nil); p == nil || p.Kind != NotJSON {
		t.Errorf("an answer without its bracket: %v", p)
	}
}

// A read whose bracket changed is no answer (P8): a partition attached
// between the two tokens (e4#10, e4#13), a table replaced since the
// catalog read (e4#42), a server restarted in place since the first read
// (e4#47).
func TestQueryBracket(t *testing.T) {
	g := &Guard{Target: "public.t", OID: "1001"}
	attached := strings.Replace(tokA, `"1002"]`, `"1002", "1003"]`, 1)
	f := &Fetcher{R: on(&fakeRunner{body: sqlAnswer(tokA, `[]`, attached)})}
	if _, p := query(t, f, g); p == nil || p.Kind != Moved {
		t.Errorf("a partition attached during the scan: %v", p)
	}
	// a detach (CONCURRENTLY takes no lock the scan's waits on) likewise
	detached := strings.Replace(tokA, `, "1002"]`, `]`, 1)
	f = &Fetcher{R: on(&fakeRunner{body: sqlAnswer(tokA, `[]`, detached)})}
	if _, p := query(t, f, g); p == nil || p.Kind != Moved {
		t.Errorf("a partition detached during the scan: %v", p)
	}
	f = &Fetcher{R: on(&fakeRunner{body: sqlAnswer(tokA, `[]`, tokA)})}
	if _, p := query(t, f, &Guard{Target: "public.t", OID: "999"}); p == nil || p.Kind != Moved {
		t.Errorf("a table replaced since the catalog read: %v", p)
	}
	r := &fakeRunner{body: sqlAnswer(tokA, `[]`, tokA)}
	f = &Fetcher{R: on(r)}
	if _, p := query(t, f, g); p != nil {
		t.Fatal(p)
	}
	restarted := strings.Replace(tokA, "2026-12-01T00:00:00", "2026-12-05T11:00:00", 1)
	r.body = sqlAnswer(restarted, `[]`, restarted)
	if _, p := query(t, f, g); p == nil || p.Kind != Moved || !f.Moved {
		t.Errorf("a server restarted in place between reads: %v moved=%v", p, f.Moved)
	}
}

// Codex review 345 #2: a guarded scan reads only behind a guard that held.
// The guard is true or it raises; a guard that answers false, null or
// nothing is no guard (the read is refused), and the oid the catalog read
// is checked inside the guard, before the rows, not only after them. Each
// statement runs read-only under a statement_timeout (345 #13).
func TestQueryGuardHolds(t *testing.T) {
	g := &Guard{Target: "public.t", OID: "1001"}
	for name, tok := range map[string]string{
		"false":  strings.Replace(tokA, `"guard": true`, `"guard": false`, 1),
		"null":   strings.Replace(tokA, `"guard": true`, `"guard": null`, 1),
		"absent": strings.Replace(tokA, `, "guard": true`, ``, 1),
		"text":   strings.Replace(tokA, `"guard": true`, `"guard": "true"`, 1),
	} {
		f := &Fetcher{R: on(&fakeRunner{body: sqlAnswer(tok, `[{"n": 1}]`, tok)})}
		if d, p := query(t, f, g); p == nil {
			t.Errorf("guard %s: read %v", name, d)
		}
	}
	r := &fakeRunner{body: sqlAnswer(tokA, `[]`, tokA)}
	if _, p := query(t, &Fetcher{R: on(r)}, g); p != nil {
		t.Fatal(p)
	}
	args := strings.Join(r.calls[0], " ")
	for _, want := range []string{"default_transaction_read_only=on", "statement_timeout=30000", "c.oid = '1001'::oid",
		"lock table \"public\".\"t\" in access share mode; select jsonb_build_object(", "::regclass::oid union select i.inhrelid from pg_catalog.pg_inherits i join t on i.inhparent = t.relid) select jsonb_agg(relid::text order by relid) from t), 'guard'"} {
		if !strings.Contains(args, want) {
			t.Errorf("the statement lacks %q: %s", want, args)
		}
	}
	// an oid that is not a number is no oid: the guard cannot hold
	if s := guardCheck("public.t", "", "1001 or true"); strings.Contains(s, "or true") || !strings.Contains(s, "c.oid = '0'::oid") {
		t.Errorf("a malformed oid in the guard: %s", s)
	}
}

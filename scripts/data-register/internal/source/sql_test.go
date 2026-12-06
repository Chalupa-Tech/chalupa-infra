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
		f := &Fetcher{R: &fakeRunner{body: body}}
		d, p := query(t, f, g)
		if p != nil {
			t.Errorf("%s: %v", name, p)
			continue
		}
		if rows := d.Elems(); len(rows) != 1 {
			t.Errorf("%s: rows %v", name, rows)
		}
	}
	f := &Fetcher{R: &fakeRunner{body: []byte(`[{"n": 1}]`)}}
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
	f := &Fetcher{R: &fakeRunner{body: sqlAnswer(tokA, `[]`, attached)}}
	if _, p := query(t, f, g); p == nil || p.Kind != Moved {
		t.Errorf("a partition attached during the scan: %v", p)
	}
	f = &Fetcher{R: &fakeRunner{body: sqlAnswer(tokA, `[]`, tokA)}}
	if _, p := query(t, f, &Guard{Target: "public.t", OID: "999"}); p == nil || p.Kind != Moved {
		t.Errorf("a table replaced since the catalog read: %v", p)
	}
	r := &fakeRunner{body: sqlAnswer(tokA, `[]`, tokA)}
	f = &Fetcher{R: r}
	if _, p := query(t, f, g); p != nil {
		t.Fatal(p)
	}
	restarted := strings.Replace(tokA, "2026-12-01T00:00:00", "2026-12-05T11:00:00", 1)
	r.body = sqlAnswer(restarted, `[]`, restarted)
	if _, p := query(t, f, g); p == nil || p.Kind != Moved || !f.Moved {
		t.Errorf("a server restarted in place between reads: %v moved=%v", p, f.Moved)
	}
}

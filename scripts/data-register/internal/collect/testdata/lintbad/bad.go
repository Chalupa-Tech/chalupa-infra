// Package lintbad is code the static check must refuse: each line marked
// want is reported with that rule, and nothing else is (lint_test.go,
// TestStaticCheckFlagsBadCode). It is the review's bypasses (Codex review
// 345 #14) written down: package initialisers, function values, dot
// imports, query text held in a variable, alternate spellings, a bound on
// another column. A raw read cannot be written here at all: source does
// not export one, so this package would not compile.
package lintbad

import (
	"fmt"
	"os/exec" // want import
	"strings"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/source"
	. "github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
	v "github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

var limit = v.Of(v.Count, 3)

// a package initialiser decides too
var atLimit = v.Bool(limit.F() > 2) // want lossy-flag

// a function value hides the constructor from a call-shape check
var flagOf = v.Bool // want func-value

func lossy(x v.Value) v.Value {
	return Bool(x.F() > 0) // want lossy-flag
}

func viaValue(x v.Value) v.Value {
	f := v.Of // want func-value
	return f(v.Count, x.F())
}

func compare(d *source.Doc) bool {
	return d.Enum("status.phase", "pod.phase").Text == "Running" // want text-compare
}

func identity(d *source.Doc, idx *source.Index, n *source.Doc) bool {
	ref, _ := d.Object()
	if ref.Name == "timescaledb-1" { // want text-compare
		return true
	}
	for _, k := range idx.Keys() {
		if k == "db.quotes" { // want text-compare
			return true
		}
	}
	ip, _ := source.NodeIP(n)
	return ip != "" // want text-compare
}

func noDefault(w v.Value) int {
	switch w.Text { // want text-compare switch-default
	case "a":
		return 1
	}
	return 0
}

func verdict(ok bool) v.Value {
	out := v.W("job.policy", "other")
	if ok {
		out = v.W("job.policy", "retention") // want verdict-default
	}
	return out
}

func counts(items []*source.Doc) v.Value {
	return v.Of(v.Count, float64(len(items))) // want len-count
}

func writes(items []*source.Doc) map[string]v.Value {
	out := map[string]v.Value{}
	for _, it := range items {
		out[it.Enum("type", "node.ready").Text] = it.Num("n", v.Count) // want map-write
	}
	return out
}

func rangeExpr(d *source.Doc, n v.Value) {
	for range pick(v.Bool(n.F() > 0), d.Items("items")) { // want lossy-flag
	}
}

func pick(_ v.Value, xs []*source.Doc) []*source.Doc { return xs }

const table = "public.quotes"

func queries(f *source.Fetcher, db source.SQL, col, other string) {
	f.Query("sql:a", db, nil, "select COALESCE(x, 0) from t") // want query-coalesce
	q := "select count(*) from t"
	f.Query("sql:b", db, nil, q)                                                                                                                                                           // want query-not-constant
	f.Query("sql:c", db, nil, fmt.Sprintf("select count(*) from %s where %s >= now() - interval '7 days'", table, source.QuoteIdent(col)))                                                 // want query-one-bound
	f.Query("sql:h", db, nil, fmt.Sprintf("select count(*) from t where x %s", q))                                                                                                         // want query-not-constant
	f.Query("sql:i", db, nil, "select count(*) from "+q)                                                                                                                                   // want query-not-constant
	f.Query("sql:d", db, nil, fmt.Sprintf(`select count(*) from %s where %s > now() - interval '7 days' and %s <= now()`, table, source.QuoteIdent(col), source.QuoteIdent(other)))        // want query-one-bound
	f.Query("sql:e", db, nil, fmt.Sprintf("select count(*) from %s where %[2]s > NOW() - '7 days'::INTERVAL and %[3]s <= now()", table, source.QuoteIdent(col), source.QuoteIdent(other))) // want query-one-bound
}

// The bypasses session 466's sweep of the check found: each spelling below
// reached a refused decision and was not reported.
func spelled(f *source.Fetcher, db source.SQL, d *source.Doc, items []*source.Doc, true bool, dst *[]string) v.Value {
	(f.Query)("sql:k", db, nil, "select coalesce(x, 0) from t") // want query-coalesce
	q := f.Query                                                // want func-value
	q("sql:l", db, nil, "select coalesce(x, 0) from t")
	(*source.Fetcher).Query(f, "sql:m", db, nil, "select coalesce(x, 0) from t") // want func-value
	f.Rows("sql:n", db, "select 1", dst)                                         // want raw-rows
	_ = v.Value{State: v.Measured, Kind: v.Count}                                // want value-literal
	x := v.Of(v.Count, (float64)((len)(items)))                                  // want len-count
	x.State = v.Measured                                                         // want value-literal
	if strings.HasPrefix(d.Enum("a", "pod.phase").Text, "Run") {                 // want text-compare
		return x
	}
	if s := d.Enum("a", "pod.phase").Text; len(s) > 3 { // want text-compare
		return x
	}
	if s := d.Enum("a", "pod.phase").Text; s < "S" { // want text-compare
		return x
	}
	if _, ok := strings.CutPrefix(d.Enum("a", "pod.phase").Text, "Run"); ok { // want text-compare
		return x
	}
	if strings.ContainsRune(d.Enum("a", "pod.phase").Text, 'R') { // want text-compare
		return x
	}
	f.Query("sql:a1", db, nil, "select greatest(sum(x), 0) from t") // want query-coalesce
	_ = exec.Command
	return (v.Bool)((true)) // want lossy-flag
}

func windows(f *source.Fetcher, db source.SQL) {
	f.Query("sql:o", db, nil, "select 1 from t where now() - interval '7 days' < a")                                              // want query-one-bound
	f.Query("sql:p", db, nil, "select 1 from t where a > now() - make_interval(days => 7) and a <= now()")                        // want query-one-bound
	f.Query("sql:q", db, nil, "select 1 from t where a > current_timestamp - interval '7 days'")                                  // want query-clock
	f.Query("sql:r", db, nil, "select 1 from t where a > now() - interval '7 days' -- and a <= now()\n")                          // want query-one-bound
	f.Query("sql:t", db, nil, "select 1 from t where a > now() - interval '7 days' and a <= now() + interval '1 day'")            // want query-one-bound
	f.Query("sql:u", db, nil, "select 1 from t where a > date_trunc('day', now()) - interval '7 days'")                           // want query-one-bound
	f.Query("sql:v", db, nil, "select (select 1 from t where a > now() - interval '7 days'), (select 1 from t where a <= now())") // want query-one-bound
	f.Query("sql:w", db, nil, "select 1 from t where urgent or a > now() - interval '7 days' and a <= now()")                     // want query-one-bound
	f.Query("sql:x", db, nil, "select 1 from t where not (a > now() - interval '7 days' and a <= now())")                         // want query-one-bound
	f.Query("sql:y", db, nil, `select 1 from t where "A" > now() - interval '7 days' and "a" <= now()`)                           // want query-one-bound
	f.Query("sql:b1", db, nil, "select 1 from t where (a > now() - interval '7 days' and a <= now()) is false")                   // want query-one-bound
	f.Query("sql:s", db, nil, "select 1 from t where a between 'yesterday' and 'today'")                                          // want query-clock
}

// good is what the check accepts: nothing here is reported.
func good(f *source.Fetcher, db source.SQL, col string, x v.Value) v.Value {
	c := source.QuoteIdent(col)
	f.Query("sql:f", db, nil, fmt.Sprintf("select count(*) from %s where %[2]s > now() - interval '7 days' and %[2]s <= now()", table, c))
	f.Query("sql:j", db, nil, "select count(*) from "+source.QuoteIdent(col).String()) // want query-not-constant
	f.Query("sql:g", db, nil, "select 1")
	f.Query("sql:z", db, nil, `select 1 from t where x.A > now() - interval '7 days' and x.a <= now() and "B" = 1`)
	return v.AtLeast(x, 1)
}

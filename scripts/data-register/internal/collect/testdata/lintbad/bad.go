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

// good is what the check accepts: nothing here is reported.
func good(f *source.Fetcher, db source.SQL, col string, x v.Value) v.Value {
	c := source.QuoteIdent(col)
	f.Query("sql:f", db, nil, fmt.Sprintf("select count(*) from %s where %[2]s > now() - interval '7 days' and %[2]s <= now()", table, c))
	f.Query("sql:j", db, nil, "select count(*) from "+string(source.QuoteIdent(col))) // want query-not-constant
	f.Query("sql:g", db, nil, "select 1")
	return v.AtLeast(x, 1)
}

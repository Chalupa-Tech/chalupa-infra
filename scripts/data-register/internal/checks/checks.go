// Package checks runs the database side of the model's data checks
// (chalupa-brain workstreams/data-estate/briefs/2026-12-model-data-readiness.md,
// section 4) and holds what they found for data-contracts/INVENTORY.md.
//
// One SELECT a check, on free tables only: what they find is committed to
// Git, and a licensed vendor's rows do not leave the database. None of
// them blocks anything. The checks that do, and the ones that need every
// price bar, run where the ranking rig reads (py-ranking-rig
// rig/validate.py).
package checks

import (
	"fmt"
	"io"
	"regexp"
	"time"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/source"
)

// Item is one thing a check names, a symbol or a date, and why.
type Item struct {
	Item   string `json:"item"`
	Reason string `json:"reason"`
}

// Row is what each check's SELECT returns, once: how many things it found,
// of how many it looked at, and the first Most of them.
type Row struct {
	Found int64  `json:"found"`
	Of    int64  `json:"of"`
	AsOf  string `json:"as_of"`
	Items []Item `json:"items"`
}

// Result is one check's row under its name; Failed says it was not read.
type Result struct {
	Name   string `json:"name"`
	Failed string `json:"failed,omitempty"`
	Row
}

// File is data-contracts/checks.json.
type File struct {
	RanAt   string   `json:"ran_at"`
	Results []Result `json:"results"`
}

// Most is how many items a check keeps. The count is always whole.
const Most = 100

// Check is one check: its name, what its count means, and its query.
type Check struct {
	Name, Title string
	Reasons     []string
	SQL         string
}

// What a check may say. A query's text is written to Git, so a string that
// is neither a symbol, a date nor one of the check's own reasons fails it.
var (
	reItem = regexp.MustCompile(`^([A-Z][A-Z0-9.$=+^#-]{0,15}|\d{4}-\d{2}-\d{2})$`)
	reDay  = regexp.MustCompile(`^\d{4}-\d{2}-\d{2}$`)
)

// Verify reports what is wrong with a result, or "".
func (c Check) Verify(r Row) string {
	if r.Found < 0 || r.Of < 0 || r.Found > r.Of {
		return "its count is not a count of what it looked at"
	}
	if r.Of == 0 {
		return "it looked at nothing"
	}
	if !reDay.MatchString(r.AsOf) {
		return "it has no date"
	}
	if int64(len(r.Items)) > r.Found || len(r.Items) > Most {
		return "it names more than it counted"
	}
	known := map[string]bool{}
	for _, x := range c.Reasons {
		known[x] = true
	}
	for _, i := range r.Items {
		if !reItem.MatchString(i.Item) || !known[i.Reason] {
			return "it names something that is not a symbol or a date with one of its reasons"
		}
	}
	return ""
}

// Run runs every check. A check that fails is recorded as failed and the
// others still run; the error is for a database that could not be used.
func Run(f *source.Fetcher, db source.SQL, at time.Time, log io.Writer) File {
	out := File{RanAt: at.UTC().Format(time.RFC3339)}
	for _, c := range All {
		res := Result{Name: c.Name}
		var rows []Row
		started := time.Now()
		if p := f.Rows("check:"+c.Name, db, c.SQL, &rows); p != nil {
			res.Failed = p.Words()
		} else if len(rows) != 1 {
			res.Failed = "its query did not return one row"
		} else if bad := c.Verify(rows[0]); bad != "" {
			res.Failed = bad
		} else {
			res.Row = rows[0]
		}
		if log != nil {
			fmt.Fprintf(log, "check %s: %d found of %d%s (%.1f s)\n", c.Name, res.Found, res.Of, map[bool]string{true: " FAILED: " + res.Failed}[res.Failed != ""], time.Since(started).Seconds())
		}
		out.Results = append(out.Results, res)
	}
	return out
}

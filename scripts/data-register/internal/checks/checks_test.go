package checks

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/contract"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/source"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/wanted"
)

// db answers each query with the rows `answer` gives for it, between the two tokens source.Query expects.
type db struct {
	asked  []string
	answer func(sql string) (string, error)
}

func (d *db) Kubectl(args ...string) ([]byte, error) {
	sql := args[len(args)-1]
	d.asked = append(d.asked, sql)
	rows, err := d.answer(sql)
	if err != nil {
		return nil, err
	}
	token := `{"started": "2026-12-01T00:00:00.000000Z", "db": "16384"}`
	return []byte(token + "\n" + rows + "\n" + token + "\n"), nil
}

func run(answer func(string) (string, error)) (File, *db) {
	d := &db{answer: answer}
	return Run(&source.Fetcher{R: source.Answering(d.Kubectl)}, source.SQL{Namespace: "n", Pod: "p", Container: "c", Database: "market"},
		time.Date(2026, 12, 19, 12, 0, 0, 0, time.UTC), nil), d
}

func one(items string, found, of string) string {
	return `[{"found": ` + found + `, "of": ` + of + `, "as_of": "2026-12-18", "items": [` + items + `]}]`
}

func TestRun(t *testing.T) {
	f, d := run(func(sql string) (string, error) {
		if strings.Contains(sql, "held as (select distinct symbol from public.finra_short_interest") {
			return "", errors.New("timeout")
		}
		return one("", "0", "10"), nil
	})
	if len(f.Results) != len(All) || len(d.asked) != len(All) {
		t.Fatalf("%d results of %d queries, want %d: one failure stopped the rest", len(f.Results), len(d.asked), len(All))
	}
	for _, r := range f.Results {
		if want := r.Name == "join-listing-finra"; (r.Failed != "") != want {
			t.Errorf("%s: failed %q", r.Name, r.Failed)
		}
	}
	for _, q := range d.asked {
		if !strings.Contains(q, "set role pg_read_all_data") {
			t.Fatalf("a query does not drop to the read-only role: %s", q)
		}
	}
}

// What a query returns is written to Git: only symbols, dates and the check's own reasons pass.
func TestOnlySymbolsDatesAndOwnReasons(t *testing.T) {
	c := All[0]
	ok := Row{Found: 2, Of: 9, AsOf: "2026-12-18", Items: []Item{{"BRK.B", noPrices}, {"AOMC", newListing}}}
	if bad := c.Verify(ok); bad != "" {
		t.Fatalf("a good row is refused: %s", bad)
	}
	for name, change := range map[string]func(*Row){
		"a sentence":              func(r *Row) { r.Items[0].Item = "password is x" },
		"lower case":              func(r *Row) { r.Items[0].Item = "hunter2" },
		"another check's reason":  func(r *Row) { r.Items[0].Reason = notListed },
		"a reason of its own":     func(r *Row) { r.Items[0].Reason = "because" },
		"more named than counted": func(r *Row) { r.Found = 1 },
		"more found than held":    func(r *Row) { r.Of = 1 },
		"no date":                 func(r *Row) { r.AsOf = "" },
		"a negative count":        func(r *Row) { r.Found, r.Items = -1, nil },
		"nothing looked at":       func(r *Row) { r.Found, r.Of, r.Items = 0, 0, nil },
	} {
		r := ok
		r.Items = append([]Item(nil), ok.Items...)
		change(&r)
		if c.Verify(r) == "" {
			t.Errorf("%s was taken", name)
		}
	}
	f, _ := run(func(string) (string, error) {
		return `[{"found": 1, "of": 1, "as_of": "2026-12-18", "items": [], "extra": "x"}]`, nil
	})
	if f.Results[0].Failed == "" {
		t.Error("a field nobody declared was taken")
	}
	f, _ = run(func(string) (string, error) { return `[]`, nil })
	if f.Results[0].Failed == "" {
		t.Error("no row was taken as an answer")
	}
}

func TestChecksAreWhole(t *testing.T) {
	seen := map[string]bool{}
	for _, c := range All {
		if seen[c.Name] || c.Title == "" || len(c.Reasons) == 0 {
			t.Errorf("%s: a repeated name, or no title or reason", c.Name)
		}
		seen[c.Name] = true
		for _, r := range c.Reasons {
			if !strings.Contains(c.SQL, source.Literal(r)) {
				t.Errorf("%s never says %q", c.Name, r)
			}
		}
		// The whole price history is never read here, and no licensed table is.
		if strings.Contains(c.SQL, "price_daily") || strings.Contains(strings.ToLower(c.SQL), "sharadar") {
			t.Errorf("%s reads a table it must not", c.Name)
		}
	}
}

func write(t *testing.T, root, rel, body string) {
	t.Helper()
	p := filepath.Join(root, rel)
	if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(p, []byte(body), 0o644); err != nil {
		t.Fatal(err)
	}
}

func TestPurposesAndLoad(t *testing.T) {
	root := t.TempDir()
	page := PagesDir + "/public.a.md"
	write(t, root, PagesDir+"/README.md", "# market\n\n## Description\n\nAn index left over from a run.\n")
	write(t, root, page, "# public.a\n\n## Description\n\nUsed for: the labels.  \nMore.\n")
	p, err := Purposes(root)
	if err != nil || p["public.a"] != "the labels." {
		t.Fatalf("%v %v", p, err)
	}
	for _, bad := range []string{"", "# public.a\n\n## Columns\n", "# public.a\n\n## Description\n\nThe labels.\n", "# public.a\n\n## Description\n\nUsed for: \n", "# public.b\n\n## Description\n\nUsed for: x.\n", "# public.a\n\n## Description\n\nUsed for: the\rlabels.\n"} {
		write(t, root, page, bad)
		if _, err := Purposes(root); err == nil {
			t.Errorf("taken: %s", bad)
		}
	}
	if err := os.Remove(filepath.Join(root, page)); err != nil {
		t.Fatal(err)
	}
	if _, err := Purposes(root); err == nil {
		t.Error("taken: no page at all")
	}
	if f, err := Load(root); err != nil || len(f.Results) != 0 {
		t.Fatalf("checks that never ran: %v %v", f, err)
	}
	for name, body := range map[string]string{
		"a check missing": `{"ran_at": "x", "results": []}`,
		"another field":   `{"ran_at": "x", "results": [], "note": "y"}`,
	} {
		write(t, root, Path, body)
		if _, err := Load(root); err == nil {
			t.Errorf("%s was taken", name)
		}
	}
}

func TestInventory(t *testing.T) {
	k := func(name, kind, status, purpose string) *contract.Contract {
		return &contract.Contract{Path: "data-contracts/timescaledb/" + name + ".yaml", ID: name, Name: name, Status: status,
			Description: map[string]string{"purpose": purpose},
			Custom:      []contract.Prop{{Property: "measure", Value: map[string]any{"kind": kind, "target": "public." + name}}}}
	}
	f, _ := run(func(sql string) (string, error) {
		if strings.Contains(sql, "l.symbol is null") && strings.Contains(sql, source.Literal(noPrices)) {
			return one(`{"item": "DDS", "reason": "`+noPrices+`"}, {"item": "AOMC", "reason": "`+newListing+`"}`, "150", "5407"), nil
		}
		return one("", "0", "10"), nil
	})
	f.Results[2] = Result{Name: f.Results[2].Name, Failed: "timed out"}
	entry := func(name, status string) *wanted.Entry {
		return &wanted.Entry{Name: name, Status: status, Description: map[string]string{"purpose": name + " is data.", "usage": "For a test."}}
	}
	out := Inventory(In{Checked: f, Wanted: []*wanted.Entry{entry("SEEN", wanted.StatusWanted), entry("PAID", wanted.StatusBought)}, Purposes: map[string]string{"public.price_daily": "the model's labels."},
		Contracts: []*contract.Contract{k("price_daily", "hypertable", "active", "x"), k("quotes", "table", "active", "Every quote | stored"),
			k("a_view", "view", "active", "x"), k("securities", "table", "proposed", "Our id")}})
	for _, want := range []string{
		"| [price_daily](timescaledb/price_daily.yaml) | the model's labels. |",
		`| [quotes](timescaledb/quotes.yaml) | Every quote \| stored |`,
		"## Built, not live yet\n\n| Table | Used for | Rows |\n|---|---|---:|\n| [securities]",
		"| 7. Common stocks without Schwab prices | 150 | 5407 | 2026-12-18 |",
		"## Bought, and not in a database this register reads\n\n| Rank | Dataset | Status | What it is, and what for |\n|---:|---|---|---|\n| 0 | PAID | bought | PAID is data. For a test. |\n\n## Wanted",
		"not read: timed out", "The first 2 of 150.", "- " + noPrices + " (1): DDS", "- " + newListing + " (1): AOMC",
	} {
		if !strings.Contains(out, want) {
			t.Errorf("the inventory lacks %q:\n%s", want, out)
		}
	}
	if strings.Contains(out, "a_view") {
		t.Error("a view is listed as a table held")
	}
}

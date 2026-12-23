package collect

import (
	"encoding/json"
	"io"
	"strings"
	"testing"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/contract"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/snapshot"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

// Of a table of personal financial data the snapshot says no row count, no
// daily rate and no row's time, wherever it would; of the others it does.
func TestPersonalTablesAreNotCounted(t *testing.T) {
	personal := func(c *Collector) {
		for _, k := range c.Contracts {
			if k.ID == "db.quotes" {
				k.Custom = append(k.Custom, contract.Prop{Property: "sensitivity", Value: "personal financial"})
			}
		}
	}
	plain, err := collector(&world{}).Collect()
	if err != nil {
		t.Fatal(err)
	}
	c := collector(&world{})
	personal(c)
	s, err := c.Collect()
	if err != nil {
		t.Fatal(err)
	}
	p, d := plain.Datasets["db.quotes"], s.Datasets["db.quotes"]
	if !p.Rows.Known() || !p.RowsPerDay.Known() || !p.Oldest.Known() || !p.Newest.Known() {
		t.Fatalf("the public table has no numbers to take out: %v %v %v %v", p.Rows, p.RowsPerDay, p.Oldest, p.Newest)
	}
	for what, v := range map[string]value.Value{"rows": d.Rows, "rows a day": d.RowsPerDay, "bytes a day": d.BytesPerDay, "oldest": d.Oldest, "newest": d.Newest, "last success": d.LastSuccess} {
		if v.State != value.Withheld || v.Why != value.Personal || v.Num != nil || v.Text != "" {
			t.Errorf("%s: %v", what, v)
		}
	}
	if !d.Bytes.Known() {
		t.Errorf("its size is not of the account: %v", d.Bytes)
	}
	kept, hidden := 0, 0
	for _, f := range d.Facts {
		for slot, v := range f.Args {
			switch {
			case policyFacts[f.Key], v.Kind == value.Flag, v.Kind == value.Name, v.Kind == value.Word, v.Kind == value.List:
				if v.Why == value.Personal {
					t.Errorf("%s %s: %v", f.Key, slot, v)
				}
				kept++
			case v.Known():
				t.Errorf("%s says %s of a personal table: %v", f.Key, slot, v)
			default:
				hidden++
			}
		}
	}
	if kept == 0 || hidden == 0 {
		t.Errorf("%d slots kept and %d hidden: the test reads nothing", kept, hidden)
	}
	found := false
	for i, r := range s.Relations {
		switch {
		case r.Name.Text == "public.quotes":
			found = true
			if r.Rows.State != value.Withheld || !plain.Relations[i].Rows.Known() {
				t.Errorf("the relation list counts its rows: %v, of a public table %v", r.Rows, plain.Relations[i].Rows)
			}
		case r.Rows.Why == value.Personal:
			t.Errorf("%s is not personal", r.Name.Text)
		}
	}
	if !found {
		t.Error("no relation public.quotes")
	}
	if Private(s, c.Contracts) != 0 {
		t.Error("a snapshot that was through it is changed again")
	}
	// it is written, sealed and read back as it is
	b, err := json.Marshal(s)
	if err != nil {
		t.Fatal(err)
	}
	var back snapshot.Snapshot
	if err := json.Unmarshal(b, &back); err != nil {
		t.Fatal(err)
	}
	if n := snapshot.Seal(&back, c.names.D, io.Discard); n != 0 {
		t.Errorf("sealed %d values", n)
	}
	if Private(&back, c.Contracts) != 0 {
		t.Error("the file read back is not as it was written")
	}
	// what check would find in a file that was not through it
	if Private(plain, c.Contracts) == 0 {
		t.Error("numbers of a personal table found clean")
	}
	if got := value.Format(d.Rows); !strings.Contains(got, "withheld") {
		t.Errorf("written %q", got)
	}
}

package source

import (
	"encoding/json"
	"fmt"
	"testing"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

func docOf(t *testing.T, f *Fetcher, body string) *Doc {
	t.Helper()
	d, p := f.decode("x", []byte(body))
	if p != nil {
		t.Fatal(p)
	}
	return d
}

// Phase 1ma, ranking: a stream list is whole only against the server's own
// totals.
func TestStreamsWhole(t *testing.T) {
	for _, c := range []struct {
		accounts, total, listed string
		want                    bool
	}{
		{"1", "2", `[{"name":"a"},{"name":"b"}]`, true},
		{"1", "3", `[{"name":"a"},{"name":"b"}]`, false},
		{"1", "0", "", true},
		{"1", "1", "", false},
		{"2", "3", `[{"name":"a"}]`, false}, // the other account is not described
		{"2", "1", `[{"name":"a"}]`, false},
		{"1", "2", `[{"name":"a"},{"name":"a"}]`, false},
		{"2", "0", `[{"name":"a"}]`, false},
		{"2", "3", "", false},
		{"2", "0", "", false},
	} {
		det := ""
		if c.listed != "" {
			det = `,"stream_detail":` + c.listed
		}
		d := docOf(t, &Fetcher{}, fmt.Sprintf(`{"accounts":%s,"streams":%s,"account_details":[{"name":"$G"%s}]}`, c.accounts, c.total, det))
		if got := streamsWhole(d); got != c.want {
			t.Errorf("%+v: %v", c, got)
		}
	}
	// several accounts, and their lists add up to the server's total or not
	for total, want := range map[string]bool{"3": true, "4": false} {
		d := docOf(t, &Fetcher{}, `{"accounts":2,"streams":`+total+`,"account_details":[{"name":"$G","stream_detail":[{"name":"a"},{"name":"b"}]},{"name":"X","stream_detail":[{"name":"a"}]}]}`)
		if got := streamsWhole(d); got != want {
			t.Errorf("two accounts, 3 streams listed of %s: %v", total, got)
		}
	}
	d := docOf(t, &Fetcher{}, `{"account_details":[{"name":"$G"}]}`)
	if streamsWhole(d) {
		t.Error("no totals: whole")
	}
}

// Phase 1ma, numeric: a number is what its text says, or it is not read.
func TestNumbersKeepTheirText(t *testing.T) {
	for text, want := range map[string]bool{"0.1": true, "604800.5": true, "300.000000": true, "604800.50000000000000001": false} {
		d := docOf(t, &Fetcher{}, `{"x":`+text+`}`)
		if v := d.Num("x", value.Seconds); v.Known() != want {
			t.Errorf("%s: %v", text, v)
		}
	}
	for text, want := range map[string]string{"604800000000000": "604800", "1500000000": "1.5", "0": "", "-1": "", "9007199254740993": "9007199.254740993", "9223372036854775807": ""} {
		v := docOf(t, &Fetcher{}, `{"x":`+text+`}`).Cap("x", value.Seconds, 1e9)
		b, _ := json.Marshal(v.F())
		if want != "" && string(b) != want || want == "" && v.Known() {
			t.Errorf("max_age %s ns: %v, want %q", text, v, want)
		}
	}
	if v := docOf(t, &Fetcher{}, `{"x":9007199254740993}`).Cap("x", value.Bytes, 1); v.Known() {
		t.Errorf("a byte cap the float rounds: %v", v)
	}
	for text, want := range map[string]bool{"0": true, "874366": true, "-1": false, "x": false, "5.5": false, "": false} {
		if v := docOf(t, &Fetcher{}, `{"x":"`+text+`"}`).NumText("x", value.Count); v.Known() != want {
			t.Errorf("the count %q: %v", text, v)
		}
	}
	d := docOf(t, &Fetcher{}, `{"x":"9007199254740993"}`)
	if v := d.NumText("x", value.Count); v.Known() || d.OK() {
		t.Errorf("a count the float rounds: %v, and the document reads well: %v", v, d.OK())
	}
}

// A generic ephemeral volume's claim is the pod's own, named after both.
func TestClaimsOfAPod(t *testing.T) {
	d := docOf(t, &Fetcher{}, `{"metadata":{"namespace":"n","name":"p"},"spec":{"volumes":[{"name":"a","persistentVolumeClaim":{"claimName":"c"}},{"name":"b","ephemeral":{}},{"name":"e","emptyDir":{}}]}}`)
	if got, ok := Claims(d); !ok || fmt.Sprint(got) != "[n/c n/p-b]" {
		t.Errorf("%v %v", got, ok)
	}
}

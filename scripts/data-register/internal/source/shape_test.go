package source

import (
	"testing"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

// Phase 1ma item 3: a column an SQL row does not have is a fault; one that
// is null is null. An object of another source may leave a field out.
func TestSQLColumnAbsentIsNotNull(t *testing.T) {
	f := &Fetcher{R: on(&fakeRunner{body: sqlAnswer(tokA, `[{"a": null}]`, tokA)})}
	d, p := query(t, f, nil)
	if p != nil {
		t.Fatal(p)
	}
	row, ok := d.One()
	if !ok {
		t.Fatal("no row")
	}
	if v := row.OptTime("a"); v.State != value.NotApplicable || !d.OK() {
		t.Errorf("a null column: %v ok=%v", v, d.OK())
	}
	if v := row.OptTime("b"); v.State != value.NotRead || d.OK() {
		t.Errorf("a column the row does not have: %v ok=%v", v, d.OK())
	}
	o := docOf(t, &Fetcher{}, `{"a": null}`)
	if v := o.OptTime("b"); v.State != value.NotApplicable || !o.OK() {
		t.Errorf("a field an object leaves out: %v", v)
	}
}

// A PersistentVolume names one source.
func TestOnHost(t *testing.T) {
	for body, want := range map[string]string{
		`{"spec":{"hostPath":{"path":"/x"}}}`: "true", `{"spec":{"local":{"path":"/x"}}}`: "true", `{"spec":{"csi":{"driver":"d"}}}`: "false",
		`{"spec":{}}`: "", `{"spec":{"csi":{"driver":"d"},"hostPath":{"path":"/x"}}}`: "", `{"spec":{"nfs":{}}}`: "",
	} {
		d := docOf(t, &Fetcher{}, body)
		v := OnHost(d)
		if (want == "") == v.Known() || v.Known() && v.True() != (want == "true") || d.OK() != (want != "") {
			t.Errorf("%s: %v ok=%v", body, v, d.OK())
		}
	}
	if _, _, l := CSIHandle(docOf(t, &Fetcher{}, `{"spec":{}}`)); l != value.Incomplete {
		t.Errorf("a volume with no source is not a volume that is not CSI: %v", l)
	}
}

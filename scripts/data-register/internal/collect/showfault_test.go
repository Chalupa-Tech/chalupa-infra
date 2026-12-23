package collect

import (
	"fmt"
	"os"
	"sort"
	"strings"
	"testing"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/source"
)

// TestShowFault prints what each generated fault whose key contains
// $GENKEY changes, leaf by leaf: the way to review a change to
// testdata/generator.json (GENKEY='jsz nats-0 | renamed' go test -run
// TestShowFault -v).
func TestShowFault(t *testing.T) {
	want := os.Getenv("GENKEY")
	if want == "" {
		t.Skip()
	}
	gs, hc := generate(t)
	healthy, _ := collector(&world{}).Collect()
	h := flatten(tree(healthy))
	for _, g := range gs {
		if !strings.Contains(g.key, want) {
			continue
		}
		body := g.body
		fw := &faulted{w: &world{}, target: g.call, fault: func([]byte) ([]byte, error) { return body, nil }}
		c := &Collector{R: source.Answering(fw.Kubectl), Cfg: DefaultConfig, Contracts: contracts(), Site: site(), Now: hc.Now}
		s, err := c.Collect()
		fmt.Println("==", g.key, err)
		if err != nil {
			continue
		}
		ch := changes(h, flatten(tree(s)))
		var ks []string
		for k := range ch {
			ks = append(ks, k)
		}
		sort.Strings(ks)
		for _, k := range ks {
			fmt.Printf("  %s\n     h=%s\n     f=%s\n", k, h[k], ch[k])
		}
	}
}

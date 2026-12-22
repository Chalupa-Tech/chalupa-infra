package collect

import (
	"encoding/json"
	"fmt"
	"regexp"
	"sort"
	"strings"
	"testing"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/source"
)

// sentinels is one planted secret in each shape a field can carry: free
// text, a lowercase identifier, a DNS name and a metric name. Each passes
// some name kind's shape check, so only the declaration and source checks
// stand between it and the snapshot.
var sentinels = []string{"ACCT-9999-SECRET", "acct9999secret", "acct-9999-secret.example", "acct_9999_secret"}

var sentinelRe = regexp.MustCompile(`(?i)acct.?9999.?secret`)

// nameKindsFromObjects are the name kinds whose text may be any string a
// source returns, each with the reason that text is not remote content:
// every one is the name of an object the operator created, read from the
// API server or the PostgreSQL catalog, and checked for shape.
var nameKindsFromObjects = map[string]string{
	"volume":        "namespace/name of a PersistentVolumeClaim in a namespace the register covers, from the API server",
	"namespace":     "a namespace, from the API server",
	"node":          "a node, from the API server",
	"storage-class": "a StorageClass, from the API server",
	"owner":         "kind/name of a pod's owner, from the API server",
	"workload":      "namespace/container, kept only when the API server lists that pod",
	"database":      "the database name, from configuration",
	"server":        "a NATS server name, matched against configuration",
}

// stringPatterns lists every key path whose value is a string.
func stringPatterns(v any, path string, out map[string]bool) {
	switch x := v.(type) {
	case map[string]any:
		for k, e := range x {
			p := k
			if path != "" {
				p = path + "." + k
			}
			stringPatterns(e, p, out)
		}
	case []any:
		for _, e := range x {
			stringPatterns(e, path+"[]", out)
		}
	case string:
		out[path] = true
	}
}

var labelValue = regexp.MustCompile(`="[^"]*"`)

func sentinelFaults(body []byte) []fault {
	var fs []fault
	prefix, docs := bodyParts(body)
	if _, ok := decodeAny(docs[0]); !ok {
		for _, s := range sentinels {
			s := s
			fs = append(fs, fault{"labels " + s, "", func([]byte) ([]byte, error) {
				return labelValue.ReplaceAll(body, []byte(`="`+s+`"`)), nil
			}})
		}
		return fs
	}
	all := map[string]bool{}
	for _, d := range docs {
		v, _ := decodeAny(d)
		stringPatterns(v, "", all)
	}
	ps := make([]string, 0, len(all))
	for p := range all {
		ps = append(ps, p)
	}
	sort.Strings(ps)
	for _, p := range ps {
		for _, s := range sentinels {
			p, s := p, s
			fs = append(fs, fault{p + " = " + s, "", func([]byte) ([]byte, error) {
				var parts []string
				for _, d := range docs {
					v, _ := decodeAny(d)
					b, _ := json.Marshal(edit(v, "", p, func(e any) (any, bool) {
						if _, isStr := e.(string); isStr {
							return s, true
						}
						return e, true
					}))
					parts = append(parts, string(b))
				}
				return append(append([]byte{}, prefix...), []byte(strings.Join(parts, "\n"))...), nil
			}})
		}
	}
	return fs
}

// leaks lists every place the sentinel survives that is not a checked
// name of a kind in nameKindsFromObjects.
func leaks(v any, path string, out *[]string) {
	switch x := v.(type) {
	case map[string]any:
		if isValue(x) {
			b, _ := json.Marshal(x)
			if !sentinelRe.Match(b) {
				return
			}
			if x["kind"] == "name" && x["state"] == "measured" && nameKindsFromObjects[fmt.Sprint(x["set"])] != "" {
				return
			}
			if x["kind"] == "list" {
				for i, it := range x["items"].([]any) {
					leaks(it, fmt.Sprintf("%s[%d]", path, i), out)
				}
				return
			}
			*out = append(*out, fmt.Sprintf("%s: %s", path, b))
			return
		}
		for k, e := range x {
			if sentinelRe.MatchString(k) {
				*out = append(*out, path+": a map key")
			}
			leaks(e, path+"/"+k, out)
		}
	case []any:
		for i, e := range x {
			leaks(e, fmt.Sprintf("%s[%d]", path, i), out)
		}
	case string:
		if sentinelRe.MatchString(x) {
			*out = append(*out, path+": "+x)
		}
	}
}

func TestSentinels(t *testing.T) {
	t.Parallel()
	hc := collector(&world{})
	if _, err := hc.Collect(); err != nil {
		t.Fatal(err)
	}
	runs, failures := 0, 0
	for i, call := range hc.Calls() {
		body, _ := (&world{}).answer(routeOf(call.Args))
		for _, ft := range sentinelFaults(body) {
			runs++
			c := &Collector{R: source.Answering((&faulted{w: &world{}, target: i, fault: ft.apply}).Kubectl), Cfg: DefaultConfig, Contracts: contracts(), Site: site(), Now: hc.Now}
			s, err := c.Collect()
			if err != nil {
				if sentinelRe.MatchString(err.Error()) {
					// the error is printed, not committed, but it is still the
					// collector repeating remote text
					t.Errorf("call %d %s, %s: the error repeats it: %v", i, call.Read, ft.name, err)
				}
				continue
			}
			var bad []string
			leaks(tree(s), "", &bad)
			if len(bad) > 0 {
				failures++
				if failures <= 30 {
					sort.Strings(bad)
					t.Errorf("call %d %s (%s), %s:\n  %s", i, call.Read, routeOf(call.Args), ft.name, strings.Join(bad, "\n  "))
				}
			}
		}
	}
	t.Logf("%d planted runs, %d leaked", runs, failures)
	if runs < 400 {
		t.Errorf("only %d planted runs", runs)
	}
}

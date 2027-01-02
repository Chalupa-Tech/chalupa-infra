package inventory

import (
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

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

func TestLoadCatalog(t *testing.T) {
	root := t.TempDir()
	write(t, root, CatalogFile+"/catalog.json", `{"source": "x", "timescaledb": "2.19.3",
	  "relations": [{"name": "public.quotes", "kind": "hypertable"}, {"name": "remote.ledger", "kind": "foreign"}],
	  "policies": [{"table": "public.quotes", "policy": "compression", "setting": "compress_after", "interval": "7 days", "scheduled": true},
	               {"table": "public.orders", "policy": "retention", "setting": "drop_created_before", "interval": "1 day", "scheduled": false}]}`)
	c, err := LoadCatalog(root)
	if err != nil {
		t.Fatal(err)
	}
	ps := c.DeclaredPolicies()
	if len(ps) != 2 || ps[0].Table != "public.orders" || !ps[0].Paused || ps[1].Paused || ps[1].Interval.Text != "7 days" {
		t.Fatalf("a paused policy is declared as paused: %+v", ps)
	}
	ps = ps[1:]
	if ps[0].Interval.State != value.Measured || ps[0].Setting != "compress_after" {
		t.Fatalf("interval or setting changed on the way in: %+v", ps[0])
	}
	rel := `{"name": "public.a", "kind": "table"}`
	pol := func(extra string) string {
		return `{"relations": [` + rel + `], "policies": [{"table": "public.a", "policy": "retention", "scheduled": true` + extra + `}]}`
	}
	good := t.TempDir()
	write(t, good, CatalogFile+"/catalog.json", pol(`, "setting": "drop_after", "interval": "1 day"`))
	if _, err := LoadCatalog(good); err != nil {
		t.Fatalf("the document the cases below change: %v", err)
	}
	for name, body := range map[string]string{
		"empty":         `{"relations": []}`,
		"unknown field": `{"relations": [` + rel + `], "extra": 1}`,
		"bad kind":      `{"relations": [{"name": "public.a", "kind": "sequence"}]}`,
		"bad policy":    `{"relations": [` + rel + `], "policies": [{"table": "public.a", "policy": "reorder", "setting": "drop_after", "interval": "1 day"}]}`,
		// e4#71: one complete document with unique keys, and the interval present
		"repeated key":          pol(`, "setting": "drop_after", "interval": "1 day", "interval": "2 days"`),
		"trailing document":     pol(`, "setting": "drop_after", "interval": "1 day"`) + ` {"relations": []}`,
		"missing interval":      pol(`, "setting": "drop_after"`),
		"an open retention":     pol(`, "setting": "drop_after", "interval": null`),
		"a missing setting":     pol(`, "setting": "drop_after", "interval": "not an interval: missing"`),
		"not PostgreSQL's text": pol(`, "setting": "drop_after", "interval": "24h"`),
		"relation twice":        `{"relations": [` + rel + `, ` + rel + `]}`,
		"policy twice":          `{"relations": [` + rel + `], "policies": [{"table": "public.a", "policy": "retention", "setting": "drop_after", "interval": "1 day", "scheduled": true}, {"table": "public.a", "policy": "retention", "setting": "drop_created_before", "interval": "2 days", "scheduled": true}]}`,
		// e4#61: the setting that defines the policy is named, and is one of its own
		"no setting":         pol(`, "interval": "1 day"`),
		"another's setting":  pol(`, "setting": "compress_after", "interval": "1 day"`),
		"repeated inner key": `{"relations": [{"name": "public.a", "name": "public.b", "kind": "table"}]}`,
		// phase 1ma, numeric: another spelling of an interval is not its text
		"another unit order":  pol(`, "setting": "drop_after", "interval": "2 days 1 mon"`),
		"a refresh end twice": `{"relations": [` + rel + `], "policies": [{"table": "public.a", "policy": "refresh", "setting": "end_offset", "interval": "1 day", "scheduled": true}, {"table": "public.a", "policy": "refresh", "setting": "end_offset", "interval": "2 days", "scheduled": true}]}`,
		// Codex review 369 #6: keys spelled exactly, the schedule stated
		"case-variant key":    pol(`, "setting": "drop_after", "interval": "1 day", "Interval": "2 days"`),
		"schedule not stated": `{"relations": [` + rel + `], "policies": [{"table": "public.a", "policy": "retention", "setting": "drop_after", "interval": "1 day"}]}`,
		"null schedule":       `{"relations": [` + rel + `], "policies": [{"table": "public.a", "policy": "retention", "setting": "drop_after", "interval": "1 day", "scheduled": null}]}`,
	} {
		write(t, root, CatalogFile+"/catalog.json", body)
		if _, err := LoadCatalog(root); err == nil {
			t.Errorf("%s: loaded", name)
		}
	}
	// The files are one catalog: what may not be there twice may not be in two of them.
	two := t.TempDir()
	write(t, two, CatalogFile+"/public.a.json", pol(`, "setting": "drop_after", "interval": "1 day"`))
	write(t, two, CatalogFile+"/public.b.json", `{"relations": [{"name": "public.b", "kind": "view"}]}`)
	if c, err := LoadCatalog(two); err != nil || len(c.Relations) != 2 || len(c.Policies) != 1 {
		t.Fatalf("two files: %+v, %v", c, err)
	}
	write(t, two, CatalogFile+"/public.c.json", `{"relations": [{"name": "public.b", "kind": "table"}]}`)
	if _, err := LoadCatalog(two); err == nil || !strings.Contains(err.Error(), "listed twice") {
		t.Errorf("one relation in two files: %v", err)
	}
	if err := os.Remove(filepath.Join(two, CatalogFile, "public.c.json")); err != nil {
		t.Fatal(err)
	}
	for _, body := range []string{"null", "{}"} {
		write(t, two, CatalogFile+"/public.c.json", body)
		if _, err := LoadCatalog(two); err == nil || !strings.Contains(err.Error(), "no relation in it") {
			t.Errorf("a file that holds %s was passed over: %v", body, err)
		}
	}
	if err := os.Remove(filepath.Join(two, CatalogFile, "public.c.json")); err != nil {
		t.Fatal(err)
	}
	write(t, two, CatalogFile+"/public.c.json.orig", `{}`)
	if _, err := LoadCatalog(two); err == nil || !strings.Contains(err.Error(), "not a file of the catalog") {
		t.Errorf("a file that is not read was passed over: %v", err)
	}
	if _, err := LoadCatalog(t.TempDir()); err == nil || !strings.Contains(err.Error(), "OUT=") {
		t.Errorf("a missing catalog must fail and say how to make it: %v", err)
	}
}

const ruleHead = "apiVersion: operator.victoriametrics.com/v1beta1\nkind: VMRule\nmetadata:\n  name: r\nspec:\n  groups:\n    - name: g\n      rules:\n"

func rules(exprs ...string) string {
	s := ruleHead
	for i, e := range exprs {
		s += "        - alert: A" + string(rune('a'+i)) + "\n          expr: |\n            " + e + "\n" +
			"          annotations:\n            summary: \"on {{ \"{{\" }} $labels.stream_name {{ \"}}\" }}\"\n"
	}
	return s
}

// obs is the application the rule fixtures deploy.
const obs = "k8s/platform/observability"

// ruleChart writes a repository whose one application is a chart at obs
// with the given templates and values.
func ruleChart(t *testing.T, root, values string, templates map[string]string) {
	t.Helper()
	if err := os.RemoveAll(filepath.Join(root, obs)); err != nil {
		t.Fatal(err)
	}
	deploys(t, root, "", obs)
	write(t, root, obs+"/Chart.yaml", "apiVersion: v2\nname: wrapper\nversion: 0.1.0\n")
	write(t, root, obs+"/values.yaml", values)
	for f, body := range templates {
		write(t, root, obs+"/templates/"+f, body)
	}
}

// deploys writes the bootstrap directory with one ApplicationSet that
// deploys the paths, and extra in its template's source.
func deploys(t *testing.T, root, extra string, paths ...string) {
	t.Helper()
	b := "apiVersion: argoproj.io/v1alpha1\nkind: ApplicationSet\nmetadata: {name: core-apps}\nspec:\n  generators:\n    - list:\n        elements:\n"
	for _, p := range paths {
		b += "          - {name: " + filepath.Base(p) + ", path: " + p + ", namespace: observability}\n"
	}
	b += "  template:\n    metadata: {name: '{{name}}'}\n    spec:\n      source:\n        repoURL: " + RepoURL + "\n        targetRevision: HEAD\n        path: '{{path}}'\n" + extra +
		"      destination: {server: " + ThisCluster + ", namespace: '{{namespace}}'}\n"
	write(t, root, BootstrapDir+"/core-apps-appset.yaml", b)
	write(t, root, KubeVersionFile, "k3s_version: \"v1.34.5+k3s1\"\n")
}

func oneRuleFile(t *testing.T, root, body string) {
	t.Helper()
	ruleChart(t, root, "", map[string]string{"alert-rules.yaml": body})
}

func TestStreams(t *testing.T) {
	root := t.TempDir()
	oneRuleFile(t, root, rules(`nats_stream_total_messages{stream_name="EVENTS"} > 0`))
	s, err := Streams(root)
	if err != nil || s["EVENTS"] != obs+"/templates/alert-rules.yaml" {
		t.Fatalf("%v %v", s, err)
	}
	oneRuleFile(t, root, rules(`up == 0`))
	if _, err := Streams(root); err == nil {
		t.Fatal("a chart naming no stream must fail")
	}
}

// A stream two rule files name is said to be in the first of them by name,
// whatever order they are read in; an object keeps its document's number.
func TestStreamInTwoFiles(t *testing.T) {
	root := t.TempDir()
	oneRuleFile(t, root, rules(`nats_stream_total_messages{stream_name="EVENTS"} > 0`))
	const a, z = "k8s/apps/a", "k8s/platform/z"
	deploys(t, root, "", obs, a, z)
	write(t, root, a+"/r.yaml", strings.Replace(strings.ReplaceAll(hiddenRule, "HIDDEN", "EVENTS"), "name: h", "name: a", 1))
	write(t, root, z+"/r.yaml", strings.Replace(strings.ReplaceAll(hiddenRule, "HIDDEN", "EVENTS"), "name: h", "name: z", 1))
	for i := 0; i < 20; i++ {
		if s, err := Streams(root); err != nil || s["EVENTS"] != a+"/r.yaml" {
			t.Fatalf("%v %v", s, err)
		}
	}
	// one object two applications render: which one is deployed is not known
	write(t, root, z+"/r.yaml", strings.Replace(hiddenRule, "name: h", "name: a", 1))
	if s, err := Streams(root); err == nil {
		t.Errorf("two applications' rules of one name: %v", s)
	}
	// and by the namespace they go to, stated or not
	seen := map[string]bool{}
	named := strings.Replace(hiddenRule, "name: h", "name: h\n  namespace: obs", 1)
	if _, err := renderedStreams("f", hiddenRule, "obs", seen); err != nil {
		t.Fatal(err)
	}
	if _, err := renderedStreams("g", named, "other", seen); err == nil {
		t.Error("a rule that states the namespace another goes to by default is another object")
	}
	if _, err := renderedStreams("h", hiddenRule, "other", seen); err != nil {
		t.Errorf("a rule of the name in another namespace: %v", err)
	}
	os, err := objects("f", "kind: A\n---\nkind: List\nitems: [{kind: B}]\n")
	if err != nil || len(os) != 2 || os[0].doc != 1 || os[1].doc != 2 {
		t.Errorf("%v %v", os, err)
	}
}

// Acceptance case 7: a stream named only in a regular-expression matcher is
// a stream the alert rules name; phase 1's pattern took only stream_name="X"
// and missed it. A matcher whose streams cannot be listed is an error.
func TestStreamsRegexMatcher(t *testing.T) {
	root := t.TempDir()
	oneRuleFile(t, root, rules(
		`nats_stream_total_messages{stream_name="EVENTS"} > 0`,
		`max by (stream_name) (nats_consumer_num_pending{stream_name=~"SCHWAB_MARKET|HIDDEN"}) > 10`,
		`absent(nats_stream_total_messages{stream_name!="OTHER"})`))
	s, err := Streams(root)
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{"EVENTS", "SCHWAB_MARKET", "HIDDEN", "OTHER"} {
		if s[want] == "" {
			t.Errorf("stream %s not found: %v", want, s)
		}
	}
	oneRuleFile(t, root, rules(`nats_stream_total_messages{stream_name=~"SCHWAB_.*"} > 0`))
	if _, err := Streams(root); err == nil || !strings.Contains(err.Error(), "cannot be listed") {
		t.Fatalf("an unlistable matcher must fail: %v", err)
	}
	oneRuleFile(t, root, rules(`nats_stream_total_messages{stream_name="A"`))
	if _, err := Streams(root); err == nil {
		t.Fatal("an expression that does not parse must fail")
	}
}

// e2#78: every YAML document of a rule file is read. Codex review 369 entry
// 10 #1 and its classes before it (e4#46, 369#5, 369e4#1, the entry 4
// sweep): the rules read are the ones Helm renders, so a rule Helm removes
// (a false conditional, one split across values or held in a comment, a
// trim that joins a rule into a block scalar) is not counted, and a rule
// Helm adds (a range, an include, a value in the expression) is. e2#79: a
// matcher's names come from the regular expression's parse tree, so a
// non-capturing group or a factored alternation is listed, and a repeat is
// not.
func TestStreamsReadWhatIsDeployed(t *testing.T) {
	root := t.TempDir()
	oneRuleFile(t, root, rules(`nats_stream_total_messages{stream_name="EVENTS"} > 0`)+"---\n"+
		strings.Replace(rules(`nats_stream_total_messages{stream_name="SECOND"} > 0`), "name: r", "name: second", 1))
	s, err := Streams(root)
	if err != nil || s["SECOND"] == "" {
		t.Fatalf("a second document's stream is not read: %v %v", s, err)
	}
	// two rules of one name are one object: which is deployed is not known
	oneRuleFile(t, root, rules(`nats_stream_total_messages{stream_name="EVENTS"} > 0`)+"---\n"+
		rules(`nats_stream_total_messages{stream_name="SECOND"} > 0`))
	if s, err := Streams(root); err == nil {
		t.Errorf("two rules of one name: %v", s)
	}
	head := ruleHead + "        - alert: A\n          expr: nats_stream_total_messages{stream_name=\"EVENTS\"} > 0\n"
	hidden := "        - alert: H\n          expr: nats_stream_total_messages{stream_name=\"HIDDEN\"} > 0\n"
	// what Helm renders, against the template text
	for name, c := range map[string]struct {
		values, body string
		in, out      []string
	}{
		"a false conditional": {"x: false\n", head + "{{- if .Values.x }}\n" + hidden + "{{- end }}\n", []string{"EVENTS"}, []string{"HIDDEN"}},
		"a conditional across two values": {"x: false\n", head + "          annotations:\n            a: \"{{ if .Values.x }}\"\n" + hidden + "            b: \"{{ end }}\"\n",
			[]string{"EVENTS"}, []string{"HIDDEN"}},
		"a conditional in comments":                 {"x: false\n", head + "        # {{ if .Values.x }}\n" + hidden + "        # {{ end }}\n", []string{"EVENTS"}, []string{"HIDDEN"}},
		"a trim joining a rule into a block scalar": {"", head + "          annotations:\n            d: |\n              {{`x` -}}\n        - {alert: H, expr: 'nats_stream_total_messages{stream_name=\"HIDDEN\"} > 0'}\n", []string{"EVENTS"}, []string{"HIDDEN"}},
		"a value in the expression": {"stream: SECOND\n", head + "        - alert: B\n          expr: nats_stream_total_messages{stream_name=\"{{ .Values.stream }}\"} > 0\n",
			[]string{"EVENTS", "SECOND"}, nil},
		"a range": {"streams: [R1, R2]\n", head + "{{- range .Values.streams }}\n        - alert: R{{ . }}\n          expr: nats_stream_total_messages{stream_name=\"{{ . }}\"} > 0\n{{- end }}\n",
			[]string{"EVENTS", "R1", "R2"}, nil},
		"an include": {"", "{{- define \"rule\" }}\n" + hidden + "{{- end }}\n" + head + "{{- include \"rule\" . }}\n", []string{"EVENTS", "HIDDEN"}, nil},
		// Codex review 466 #3: what Argo CD deploys from the render
		"a rule gated on the CRD's API": {"", head + "{{- if .Capabilities.APIVersions.Has \"operator.victoriametrics.com/v1beta1/VMRule\" }}\n" + hidden + "{{- end }}\n",
			[]string{"EVENTS", "HIDDEN"}, nil},
		"an object with items, not a List kind": {"", head + "---\napiVersion: v1\nkind: Things\nitems:\n  - apiVersion: operator.victoriametrics.com/v1beta1\n    kind: VMRule\n    metadata: {name: l}\n    spec:\n      groups:\n        - name: g\n          rules:\n            - {alert: H, expr: 'nats_stream_total_messages{stream_name=\"HIDDEN\"} > 0'}\n",
			[]string{"EVENTS", "HIDDEN"}, nil},
		"a rule gated on the cluster's version": {"", head + "{{- if semverCompare \">=1.34.0-0\" .Capabilities.KubeVersion.Version }}\n" + hidden + "{{- end }}\n",
			[]string{"EVENTS", "HIDDEN"}, nil},
		"a List of rules": {"", head + "---\napiVersion: v1\nkind: List\nitems:\n  - apiVersion: operator.victoriametrics.com/v1beta1\n    kind: VMRule\n    metadata: {name: l}\n    spec:\n      groups:\n        - name: g\n          rules:\n            - {alert: H, expr: 'nats_stream_total_messages{stream_name=\"HIDDEN\"} > 0'}\n",
			[]string{"EVENTS", "HIDDEN"}, nil},
	} {
		ruleChart(t, root, c.values, map[string]string{"alert-rules.yaml": c.body})
		s, err := Streams(root)
		if err != nil {
			t.Errorf("%s: %v", name, err)
			continue
		}
		for _, w := range c.in {
			if s[w] == "" {
				t.Errorf("%s: %s not read: %v", name, w, s)
			}
		}
		for _, w := range c.out {
			if s[w] != "" {
				t.Errorf("%s: %s read, and Helm does not render it: %v", name, w, s)
			}
		}
	}
	// every rendered file is read, and documents of other kinds are not rules
	ruleChart(t, root, "", map[string]string{
		"a.yaml": "kind: ConfigMap\napiVersion: v1\nmetadata:\n  name: c\n",
		"b.yaml": rules(`nats_stream_total_messages{stream_name="EVENTS"} > 0`),
		"c.yaml": strings.Replace(rules(`nats_stream_total_messages{stream_name="THIRD"} > 0`), "name: r", "name: third", 1),
	})
	if s, err := Streams(root); err != nil || s["THIRD"] == "" {
		t.Errorf("a second rule file is not read: %v %v", s, err)
	}
	for name, body := range map[string]string{
		"a rule without an expression":   head + "        - alert: B\n          for: 5m\n",
		"a VMRule of another API group":  strings.Replace(head, "operator.victoriametrics.com/v1beta1", "example.com/v1", 1),
		"a PrometheusRule":               strings.Replace(head, "kind: VMRule", "kind: PrometheusRule", 1),
		"a rule that is a Helm hook":     strings.Replace(head, "metadata:\n", "metadata:\n  annotations: {helm.sh/hook: test}\n", 1),
		"a rule that is an Argo CD hook": strings.Replace(head, "metadata:\n", "metadata:\n  annotations: {argocd.argoproj.io/hook: PreSync}\n", 1),
		"a template Helm cannot render":  head + "{{ include \"missing\" . }}\n",
		"rendered text that is not YAML": head + "        - alert: [\n",
	} {
		oneRuleFile(t, root, body)
		if _, err := Streams(root); err == nil {
			t.Errorf("%s: read as the rules deployed", name)
		}
	}
	// a rule file no application deploys is refused, not left out
	oneRuleFile(t, root, head)
	write(t, root, "k8s/apps/x/templates/rules.yaml", head)
	if _, err := Streams(root); err == nil || !strings.Contains(err.Error(), "no application") {
		t.Errorf("a rule file no application deploys: %v", err)
	}
	// in the chart's directory is not in what the chart deploys
	if err := os.RemoveAll(filepath.Join(root, "k8s/apps/x")); err != nil {
		t.Fatal(err)
	}
	for _, f := range []string{"/rules.yaml", "/files/rules.yaml"} {
		write(t, root, obs+f, head)
		if _, err := Streams(root); err == nil || !strings.Contains(err.Error(), "no application") {
			t.Errorf("%s in the chart's directory, which Helm does not render: %v", f, err)
		}
		if err := os.Remove(filepath.Join(root, obs+f)); err != nil {
			t.Fatal(err)
		}
	}
	for re, want := range map[string][]string{
		`(?:EVENTS|SCHWAB_MARKET)`:    {"EVENTS", "SCHWAB_MARKET"},
		`SCHWAB_(MARKET|TOKENS)`:      {"SCHWAB_MARKET", "SCHWAB_TOKENS"},
		`A|B`:                         {"A", "B"},
		`EVENTS`:                      {"EVENTS"},
		`(EVENTS|EVENTS)`:             {"EVENTS"},
		`SCHWAB_MARKET|SCHWAB_TOKENS`: {"SCHWAB_MARKET", "SCHWAB_TOKENS"},
		`SCHWAB_.*`:                   nil,
		`(?i)events`:                  nil,
		`EVENTS|.+`:                   nil,
		`S[A-Z][A-Z]`:                 nil, // 676 names
		`EVENTS?`:                     nil,
	} {
		got, ok := literalAlternation(re)
		if want == nil {
			if ok {
				t.Errorf("%s: listed as %v", re, got)
			}
			continue
		}
		if !ok || strings.Join(got, ",") != strings.Join(want, ",") {
			t.Errorf("%s: %v %v, want %v", re, got, ok, want)
		}
	}
}

func TestStreamsInTheRepository(t *testing.T) {
	s, err := Streams("../../../..")
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{"EVENTS", "SCHWAB_MARKET", "SCHWAB_TOKENS"} {
		if s[want] == "" {
			t.Errorf("stream %s not found in the alert rules: %v", want, s)
		}
	}
}

func TestLoadNames(t *testing.T) {
	n, err := LoadNames("../../../..")
	if err != nil {
		t.Fatal(err)
	}
	for _, k := range value.SiteKinds {
		if len(n[k]) == 0 {
			t.Errorf("no %s names", k)
		}
	}
	if !n[value.NVolume]["schwab-ddowell/timescaledb-1"] {
		t.Error("the database volume is not declared")
	}
}

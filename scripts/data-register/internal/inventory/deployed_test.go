package inventory

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"gopkg.in/yaml.v3"
)

// hiddenRule is a rule object of its own, not the one rules() makes
var hiddenRule = strings.Replace(ruleHead, "name: r\n", "name: h\n", 1) + "        - alert: H\n          expr: nats_stream_total_messages{stream_name=\"HIDDEN\"} > 0\n"

// Session 466's alert-coverage sweep: a rule is read wherever an
// application renders it, not in a list of charts kept by hand.
func TestStreamsReadEveryApplication(t *testing.T) {
	const other = "k8s/apps/other"
	chart := "apiVersion: v2\nname: other\nversion: 0.1.0\n"
	for name, c := range map[string]struct {
		files  map[string]string
		stream string // the stream read, or
		err    string // what the refusal says
	}{
		"a rule in another chart":           {map[string]string{"/Chart.yaml": chart, "/templates/r.yaml": hiddenRule}, "HIDDEN", ""},
		"a rule kind spelled by a template": {map[string]string{"/Chart.yaml": chart, "/templates/r.yaml": strings.Replace(hiddenRule, "kind: VMRule", "kind: {{ print \"VM\" \"Rule\" }}", 1)}, "HIDDEN", ""},
		"a rule in a plain directory":       {map[string]string{"/r.yaml": hiddenRule}, "HIDDEN", ""},
		"a rule gated on another chart's API": {map[string]string{"/Chart.yaml": chart,
			"/crds/c.yaml":      "apiVersion: apiextensions.k8s.io/v1\nkind: CustomResourceDefinition\nmetadata: {name: things.example.com}\nspec: {group: example.com, names: {kind: Thing}, versions: [{name: v1, served: true}]}\n",
			"/templates/r.yaml": "{{- if .Capabilities.APIVersions.Has \"example.com/v1/Thing\" }}\n" + hiddenRule + "{{- end }}\n"}, "HIDDEN", ""},
		"a dependency not vendored": {map[string]string{"/Chart.yaml": chart + "dependencies:\n  - {name: absent, version: 1.0.0, repository: https://example.com}\n", "/templates/r.yaml": "kind: A\n"},
			"", "absent 1.0.0 is not vendored"},
		"a dependency vendored at another version": {map[string]string{"/Chart.yaml": chart + "dependencies:\n  - {name: nats, version: 2.12.12, repository: https://example.com}\n", "/templates/r.yaml": "kind: A\n"},
			"", "nats 2.12.12 is not vendored"},
		"its own charts/ at another version": {map[string]string{"/Chart.yaml": chart + "dependencies:\n  - {name: sub, version: 2.0.0, repository: https://example.com}\n", "/templates/r.yaml": "kind: A\n",
			"/charts/sub/Chart.yaml": "apiVersion: v2\nname: sub\nversion: 1.0.0\n"}, "", "holds sub 1.0.0"},
		"a rule in its own subchart": {map[string]string{"/Chart.yaml": chart + "dependencies:\n  - {name: sub, version: 1.0.0, repository: https://example.com}\n", "/templates/r.yaml": "kind: A\n",
			"/charts/sub/Chart.yaml": "apiVersion: v2\nname: sub\nversion: 1.0.0\n", "/charts/sub/templates/r.yaml": hiddenRule}, "HIDDEN", ""},
		"a dependency of another repository": {map[string]string{"/Chart.yaml": chart + "dependencies:\n  - {name: nats, version: 2.12.11, repository: https://example.com}\n", "/templates/r.yaml": "kind: A\n"},
			"", "not \"https://example.com\""},
		"a source override":          {map[string]string{"/Chart.yaml": chart, "/templates/r.yaml": hiddenRule, "/.argocd-source.yaml": "helm: {}\n"}, "", "overrides how"},
		"an override for this one":   {map[string]string{"/Chart.yaml": chart, "/templates/r.yaml": hiddenRule, "/.argocd-source-other.yaml": "helm: {}\n"}, "", "overrides how"},
		"a Jsonnet file":             {map[string]string{"/a.yaml": "kind: A\n", "/r.jsonnet": "{}\n"}, "", "Jsonnet"},
		"a chart as a directory":     {map[string]string{"/Chart.yaml": chart, "/templates/r.yaml": hiddenRule}, "", "deployed as a directory"},
		"an empty directory setting": {map[string]string{"/Chart.yaml": chart, "/templates/r.yaml": hiddenRule}, "", "deployed as a directory"},
		"a file marked to leave out": {map[string]string{"/r.yaml": "# +argocd:skip-file-rendering\n" + hiddenRule}, "", "to leave out"},
		"a rule gated on a kind Kubernetes serves": {map[string]string{"/Chart.yaml": chart,
			"/templates/r.yaml": "{{- if .Capabilities.APIVersions.Has \"batch/v1/CronJob\" }}\n" + hiddenRule + "{{- end }}\n"}, "HIDDEN", ""},
		"a rule gated on a version not served": {map[string]string{"/Chart.yaml": chart,
			"/crds/c.yaml":      "apiVersion: apiextensions.k8s.io/v1\nkind: CustomResourceDefinition\nmetadata: {name: things.example.com}\nspec: {group: example.com, names: {kind: Thing}, versions: [{name: v1, served: false}]}\n",
			"/templates/r.yaml": "{{- if .Capabilities.APIVersions.Has \"example.com/v1/Thing\" }}\n" + hiddenRule + "{{- end }}\n"}, "", ""},
		"a kustomization": {map[string]string{"/kustomization.yaml": "resources: [r.yaml]\n"}, "", "a kustomization"},
	} {
		t.Run(name, func(t *testing.T) {
			root := t.TempDir()
			oneRuleFile(t, root, rules(`nats_stream_total_messages{stream_name="EVENTS"} > 0`))
			extra := map[string]string{
				"an empty directory setting": "        directory: {}\n"}[name]
			if name == "a chart as a directory" {
				extra = "        directory: {include: '*'}\n"
			}
			deploys(t, root, extra, obs, other)
			for f, body := range c.files {
				write(t, root, other+f, body)
			}
			s, err := Streams(root)
			if c.err != "" {
				if err == nil || !strings.Contains(err.Error(), c.err) {
					t.Fatalf("%v, want an error saying %q", err, c.err)
				}
				return
			}
			if c.stream == "" && s["HIDDEN"] != "" {
				t.Fatalf("%v, want EVENTS alone", s)
			}
			if err != nil || c.stream != "" && s[c.stream] == "" || s["EVENTS"] == "" {
				t.Fatalf("%v %v, want EVENTS and %s", s, err, c.stream)
			}
		})
	}
}

// An application declared in a form this does not render is refused: what
// it deploys would not be read.
func TestAppsRefusesWhatItDoesNotRead(t *testing.T) {
	good := func(t *testing.T) (string, string) {
		root := t.TempDir()
		deploys(t, root, "", obs)
		b, err := os.ReadFile(filepath.Join(root, BootstrapDir, "core-apps-appset.yaml"))
		if err != nil {
			t.Fatal(err)
		}
		return root, string(b)
	}
	root, _ := good(t)
	apps, err := Apps(root)
	if err != nil || len(apps) != 1 || apps[0] != (App{Name: "observability", Path: obs, Namespace: "observability"}) {
		t.Fatalf("%v %v", apps, err)
	}
	// a single Application is one too, or a bad one is refused
	const one = "apiVersion: argoproj.io/v1alpha1\nkind: Application\nmetadata: {name: one}\nspec:\n  source: {repoURL: " + RepoURL + ", targetRevision: HEAD, path: k8s/apps/one}\n  destination: {server: " + ThisCluster + ", namespace: one}\n"
	write(t, root, "k8s/apps/one/r.yaml", "kind: A\n")
	write(t, root, BootstrapDir+"/one.yaml", one)
	if apps, err := Apps(root); err != nil || len(apps) != 2 || apps[0].Name != "one" && apps[1].Name != "one" {
		t.Errorf("%v %v", apps, err)
	}
	const set = "---\napiVersion: argoproj.io/v1alpha1\nkind: ApplicationSet\nmetadata: {name: s}\nspec:\n  generators:\n    - list: {elements: [{n: NAME}]}\n  template:\n    metadata: {name: '{{n}}'}\n    spec:\n      source: {repoURL: " + RepoURL + ", targetRevision: HEAD, path: k8s/apps/one}\n      destination: {server: " + ThisCluster + ", namespace: one}\n"
	setA, setB := strings.Replace(set, "NAME", "sa", 1), strings.Replace(set, "NAME", "sb", 1)
	write(t, root, BootstrapDir+"/one.yaml", one+setA+strings.Replace(setB, "{name: s}", "{name: s2}", 1))
	if _, err := Apps(root); err != nil {
		t.Errorf("two sets: %v", err)
	}
	write(t, root, BootstrapDir+"/one.yaml", one+setA+strings.Replace(setA, "{name: s}", "{name: s2}", 1))
	if apps, err := Apps(root); err == nil {
		t.Errorf("two sets that make one application: %v", apps)
	}
	write(t, root, BootstrapDir+"/one.yaml", one+setA+setB)
	if apps, err := Apps(root); err == nil {
		t.Errorf("two sets of one name: %v", apps)
	}
	write(t, root, BootstrapDir+"/one.yaml", one+"---\n"+one)
	if apps, err := Apps(root); err == nil {
		t.Errorf("two applications of one name: %v", apps)
	}
	write(t, root, BootstrapDir+"/one.yaml", strings.Replace(one, "source: {repoURL: "+RepoURL+", targetRevision: HEAD, path: k8s/apps/one}", "source: []", 1))
	if apps, err := Apps(root); err == nil {
		t.Errorf("a source that is a list: %v", apps)
	}
	write(t, root, BootstrapDir+"/one.yaml", strings.Replace(one, "  source: {repoURL: "+RepoURL+", targetRevision: HEAD, path: k8s/apps/one}\n", "  source: 5\n", 1))
	if apps, err := Apps(root); err == nil {
		t.Errorf("a source that is a number: %v", apps)
	}
	// a file beside the ones the directory's own application takes
	root, _ = good(t)
	manager := "kind: Application\nmetadata: {name: manager}\nspec:\n  source: {repoURL: " + RepoURL + ", targetRevision: HEAD, path: " + BootstrapDir + ", directory: {include: '*-appset.yaml'}}\n  destination: {server: " + ThisCluster + ", namespace: argocd}\n"
	write(t, root, BootstrapDir+"/manager.yaml", manager)
	if apps, err := Apps(root); err != nil || len(apps) != 2 {
		t.Errorf("%v %v", apps, err)
	}
	write(t, root, BootstrapDir+"/manager.yaml", one+"---\n"+manager)
	if apps, err := Apps(root); err == nil {
		t.Errorf("another application beside the one applied by hand: %v", apps)
	}
	write(t, root, BootstrapDir+"/manager.yaml", manager)
	write(t, root, BootstrapDir+"/retired.yaml", one)
	if apps, err := Apps(root); err == nil {
		t.Errorf("a file no application deploys: %v", apps)
	}
	for name, c := range map[string][2]string{
		"Helm values":              {"        path: '{{path}}'\n", "        path: '{{path}}'\n        helm: {values: 'a: 1'}\n"},
		"a recursive directory":    {"        path: '{{path}}'\n", "        path: '{{path}}'\n        directory: {recurse: true}\n"},
		"several sources":          {"      source:\n", "      sources: [{path: a}]\n      source:\n"},
		"a generator not a list":   {"    - list:\n        elements:\n", "    - git: {}\n    - list:\n        elements:\n"},
		"a template patch":         {"  template:\n", "  templatePatch: 'x'\n  template:\n"},
		"a parameter not given":    {"'{{namespace}}'", "'{{ns}}'"},
		"another repository":       {"repoURL: " + RepoURL, "repoURL: https://example.com/r.git"},
		"another cluster":          {"server: " + ThisCluster, "server: https://example.com"},
		"a cluster by name":        {"server: " + ThisCluster, "name: other"},
		"a set's unknown field":    {"  template:\n", "  goTemplate: true\n  template:\n"},
		"a live path left alone":   {"  template:\n", "  ignoreApplicationDifferences: [{jsonPointers: [/spec/source/path]}]\n  template:\n"},
		"a live rule left alone":   {"      source:\n", "      ignoreDifferences: [{group: operator.victoriametrics.com, kind: VMRule, jsonPointers: [/spec/groups]}]\n      source:\n"},
		"any kind left alone":      {"      source:\n", "      ignoreDifferences: [{group: '*', kind: '*', jsonPointers: [/spec]}]\n      source:\n"},
		"elements as text":         {"        elements:\n", "        elementsYaml: '[]'\n        elements:\n"},
		"another revision":         {"targetRevision: HEAD", "targetRevision: v1"},
		"a path outside":           {"path: " + obs, "path: ../x"},
		"another kind":             {"kind: ApplicationSet", "kind: AppProject"},
		"a set that lists nothing": {"          - {name: observability, path: " + obs + ", namespace: observability}\n", ""},
	} {
		root, b := good(t)
		if strings.Count(b, c[0]) != 1 {
			t.Fatalf("%s: the edit does not match one place", name)
		}
		write(t, root, BootstrapDir+"/core-apps-appset.yaml", strings.Replace(b, c[0], c[1], 1))
		if a, err := Apps(root); err == nil {
			t.Errorf("%s: read as %v", name, a)
		}
	}
	// a list's own template may say how often a failed sync is tried again,
	// and restate what the set says: Argo CD lays it over the set's template
	const restated = "        template:\n          metadata: {}\n          spec:\n            project: default\n            destination: {server: " + ThisCluster + ", namespace: '{{namespace}}'}\n            syncPolicy: {automated: {prune: true}, syncOptions: [CreateNamespace=true], managedNamespaceMetadata: {labels: {a: 'on'}}, retry: {limit: 300}}\n"
	for name, c := range map[string]struct {
		edit [2]string
		read bool
	}{
		"a retry":             {read: true},
		"no sync policy":      {[2]string{"            syncPolicy: {automated: {prune: true}, syncOptions: [CreateNamespace=true], managedNamespaceMetadata: {labels: {a: 'on'}}, retry: {limit: 300}}\n", ""}, true},
		"a sync option":       {[2]string{"[CreateNamespace=true]", "[CreateNamespace=true, RespectIgnoreDifferences=true]"}, false},
		"namespace metadata":  {[2]string{"{a: 'on'}", "{a: 'on', b: c}"}, false},
		"a key unquoted":      {[2]string{"a: 'on'", "a: on"}, false},
		"an alias":            {[2]string{"prune: true", "prune: *x"}, false},
		"no pruning":          {[2]string{"prune: true", "prune: false"}, false},
		"a policy in part":    {[2]string{"automated: {prune: true}, ", ""}, false},
		"a policy as text":    {[2]string{"{automated: {prune: true}, syncOptions: [CreateNamespace=true], managedNamespaceMetadata: {labels: {a: 'on'}}, retry: {limit: 300}}", "none"}, false},
		"no project":          {[2]string{"            project: default\n", ""}, true},
		"another project":     {[2]string{"project: default", "project: other"}, false},
		"another namespace":   {[2]string{"'{{namespace}}'", "other"}, false},
		"another cluster":     {[2]string{"server: " + ThisCluster, "server: https://example.com"}, false},
		"a cluster by name":   {[2]string{"{server: ", "{name: other, server: "}, false},
		"a name":              {[2]string{"metadata: {}", "metadata: {name: other}"}, false},
		"a source":            {[2]string{"            project: default\n", "            project: default\n            source: {path: k8s/other}\n"}, false},
		"differences ignored": {[2]string{"            project: default\n", "            project: default\n            ignoreDifferences: [{kind: VMRule}]\n"}, false},
	} {
		root, b := good(t)
		if strings.Count(restated, c.edit[0]) != 1 && c.edit[0] != "" || strings.Count(b, "    - list:\n") != 1 || strings.Count(b, "      source:\n") != 1 {
			t.Fatalf("%s: the edit does not match one place", name)
		}
		b = strings.Replace(b, "      source:\n", "      project: default\n      syncPolicy: {automated: {prune: true}, syncOptions: [CreateNamespace=true], managedNamespaceMetadata: {labels: {a: 'on'}}, retry: {limit: 5}}\n      source:\n", 1)
		b = strings.Replace(b, "    - list:\n", "    - list:\n"+strings.Replace(restated, c.edit[0], c.edit[1], 1), 1)
		write(t, root, BootstrapDir+"/core-apps-appset.yaml", b)
		apps, err := Apps(root)
		if c.read && (err != nil || len(apps) != 1 || apps[0] != (App{Name: "observability", Path: obs, Namespace: "observability", Project: "default"})) {
			t.Errorf("a list's template with %s: %v %v", name, apps, err)
		}
		if !c.read && err == nil {
			t.Errorf("a list's template with %s: read as %v", name, apps)
		}
	}
	// a project says which kinds may be applied, and is not read here
	root, b := good(t)
	oneRuleFile(t, root, rules(`nats_stream_total_messages{stream_name="EVENTS"} > 0`))
	write(t, root, BootstrapDir+"/core-apps-appset.yaml", strings.Replace(b, "      source:\n", "      project: default\n      source:\n", 1))
	if s, err := Streams(root); err != nil || s["EVENTS"] == "" {
		t.Errorf("the default project: %v %v", s, err)
	}
	write(t, root, BootstrapDir+"/core-apps-appset.yaml", strings.Replace(b, "      source:\n", "      project: other\n      source:\n", 1))
	if s, err := Streams(root); err == nil {
		t.Errorf("a rule in another project: %v", s)
	}
}

// The vendored charts are the pins: one for each dependency a chart under
// k8s/ does not carry itself, at the version it pins, and none left over.
func TestVendoredCharts(t *testing.T) {
	const root = "../../../.."
	apps, err := Apps(root)
	if err != nil {
		t.Fatal(err)
	}
	want := map[string]bool{}
	for _, a := range apps {
		b, err := os.ReadFile(filepath.Join(root, a.Path, "Chart.yaml"))
		if os.IsNotExist(err) {
			continue
		}
		if err != nil {
			t.Fatal(err)
		}
		var c struct {
			Dependencies []struct{ Name, Version, Repository string }
		}
		if err := yaml.Unmarshal(b, &c); err != nil {
			t.Fatal(err)
		}
		for _, d := range c.Dependencies {
			f := d.Name + "-" + d.Version + ".tgz"
			if _, err := os.Stat(filepath.Join(root, a.Path, "charts", f)); err == nil {
				continue
			}
			want[f] = true
			if _, err := vendoredChart(d.Name, d.Version, d.Repository); err != nil {
				t.Errorf("%s: %s: %v", a.Path, f, err)
			}
		}
	}
	ents, err := vendored.ReadDir("charts")
	if err != nil {
		t.Fatal(err)
	}
	from, err := vendoredFrom()
	if err != nil {
		t.Fatal(err)
	}
	if len(from) != len(want) {
		t.Errorf("repositories.json names %d charts, and %d are pinned", len(from), len(want))
	}
	for _, e := range ents {
		if e.Name() == "repositories.json" {
			continue
		}
		if !want[e.Name()] {
			t.Errorf("charts/%s: no chart pins it; delete it", e.Name())
		}
	}
	// the dependency whose rules were read by nothing before
	all, err := Rendered(root)
	if err != nil {
		t.Fatal(err)
	}
	n := 0
	for _, files := range all {
		for f, text := range files {
			if !strings.Contains(f, "/charts/victoria-metrics-k8s-stack/") {
				continue
			}
			objs, err := objects(f, text)
			if err != nil {
				t.Fatal(err)
			}
			for _, o := range objs {
				if o.Kind == "VMRule" {
					n++
				}
			}
		}
	}
	if n < 10 {
		t.Errorf("%d VMRules rendered by victoria-metrics-k8s-stack, want its default rules", n)
	}
}

package inventory

import (
	"bytes"
	"embed"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"maps"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"slices"
	"strings"

	"gopkg.in/yaml.v3"
	"helm.sh/helm/v3/pkg/chart"
	"helm.sh/helm/v3/pkg/chart/loader"
	"helm.sh/helm/v3/pkg/chartutil"
	"helm.sh/helm/v3/pkg/engine"
	"k8s.io/client-go/kubernetes/scheme"
)

// What Argo CD deploys: every application the bootstrap directory declares,
// rendered as Argo CD renders it. Rules are read from the objects that come
// out, whichever chart or dependency they come from, so there is no list of
// charts that hold rules to keep (Codex review 466, alert-coverage sweep:
// the list was checked by searching files for a kind's name, and a
// dependency's rules were in no file here).

const (
	// BootstrapDir holds the Applications and ApplicationSets.
	BootstrapDir = "k8s/bootstrap"
	// KubeVersionFile holds k3s_version, the version of the cluster every
	// application is deployed to.
	KubeVersionFile = "ansible/inventory/group_vars/all/vars.yml"
	// RepoURL is this repository: an application of another, or of another
	// revision than the branch Argo CD follows, deploys files that are not
	// the ones here (Codex review 591 #3).
	RepoURL = "https://github.com/Chalupa-Tech/chalupa-infra.git"
	// ThisCluster is the cluster Argo CD runs in, as a destination names it
	ThisCluster = "https://kubernetes.default.svc"
)

// App is one application: the path it deploys, and the release name and
// namespace it renders that path with.
type App struct {
	Name, Path, Namespace string
	// Include is the file pattern a directory with no chart is limited to
	Include string
	// Directory: Argo CD applies its files as they are, a chart's too
	Directory bool
	// Project says which kinds Argo CD will apply for it
	Project string
}

// appSource is an application's source. Known fields only: a field this does
// not know (Helm values, a kustomize block) changes what is deployed.
type appSource struct {
	RepoURL        string `yaml:"repoURL"`
	TargetRevision string `yaml:"targetRevision"`
	Path           string `yaml:"path"`
	// {} is stated too, and makes a chart a plain directory
	Directory *struct {
		Include string `yaml:"include"`
	} `yaml:"directory"`
}

// appSpec is an application's spec. Known fields only, here and in the set
// around it: SyncPolicy says when and how it is applied, not what.
type appSpec struct {
	Project     string         `yaml:"project"`
	SyncPolicy  yaml.Node      `yaml:"syncPolicy"`
	Ignore      yaml.Node      `yaml:"ignoreDifferences"` // readSpec reads it
	Source      yaml.Node      `yaml:"source"`
	Sources     yaml.Node      `yaml:"sources"`
	Destination appDestination `yaml:"destination"`
}

type appDestination struct {
	Server    string `yaml:"server"`
	Name      string `yaml:"name"`
	Namespace string `yaml:"namespace"`
}

type bootstrapDoc struct {
	Kind     string `yaml:"kind"`
	Metadata struct {
		Name string `yaml:"name"`
	} `yaml:"metadata"`
	Spec yaml.Node `yaml:"spec"`
}

// listTemplate is a list's own template, which Argo CD lays over the set's.
// It has to state a project and a destination, so those are read, and a
// field this does not know (a name, a source) is refused.
type listTemplate struct {
	Metadata struct{} `yaml:"metadata"`
	Spec     struct {
		Project     string         `yaml:"project"`
		SyncPolicy  yaml.Node      `yaml:"syncPolicy"`
		Destination appDestination `yaml:"destination"`
	} `yaml:"spec"`
}

// onlyRetries: laid over s, the template changes how often a failed sync is
// tried again, and nothing else. What it leaves empty is the set's. A sync
// policy it states has to be the set's but for retry: the other fields can
// change what is live (RespectIgnoreDifferences, managedNamespaceMetadata;
// Codex review 598), and how Argo CD merges two of them is not read here.
func (t listTemplate) onlyRetries(s appSpec) bool {
	same := func(own, set string) bool { return own == "" || own == set }
	d := t.Spec.Destination
	if !same(t.Spec.Project, s.Project) || !same(d.Server, s.Destination.Server) ||
		!same(d.Name, s.Destination.Name) || !same(d.Namespace, s.Destination.Namespace) {
		return false
	}
	own, ok := withoutRetry(t.Spec.SyncPolicy)
	if !ok {
		return false
	}
	set, ok := withoutRetry(s.SyncPolicy)
	return ok && (t.Spec.SyncPolicy.IsZero() || slices.EqualFunc(own, set, sameText))
}

// withoutRetry is a sync policy's keys and values but for retry, and whether
// it is a map (one not given is an empty one).
func withoutRetry(n yaml.Node) ([]*yaml.Node, bool) {
	var out []*yaml.Node
	for i := 0; i+1 < len(n.Content); i += 2 {
		if n.Content[i].Value != "retry" {
			out = append(out, n.Content[i], n.Content[i+1])
		}
	}
	return out, n.IsZero() || n.Kind == yaml.MappingNode
}

// sameText: two nodes are written alike, comments aside. Their decoded values
// are not enough: Argo CD's decoder reads a key on as true and "on" as text,
// and this one reads both as text (Codex review 598).
func sameText(a, b *yaml.Node) bool {
	return a.Kind == b.Kind && a.Kind != yaml.AliasNode && a.Tag == b.Tag && a.Style == b.Style &&
		a.Value == b.Value && slices.EqualFunc(a.Content, b.Content, sameText)
}

type appSetSpec struct {
	Generators []map[string]yaml.Node `yaml:"generators"`
	// TemplatePatch can change any field of the template
	TemplatePatch string `yaml:"templatePatch"`
	// SyncPolicy and Strategy say when its applications are applied
	SyncPolicy yaml.Node `yaml:"syncPolicy"`
	Strategy   yaml.Node `yaml:"strategy"`
	// Ignore are the fields of a live application this set leaves alone
	Ignore []struct {
		JSONPointers []string `yaml:"jsonPointers"`
	} `yaml:"ignoreApplicationDifferences"`
	Template struct {
		Metadata struct {
			Name   string    `yaml:"name"`
			Labels yaml.Node `yaml:"labels"`
		} `yaml:"metadata"`
		Spec yaml.Node `yaml:"spec"`
	} `yaml:"template"`
}

// Apps reads the applications BootstrapDir declares. A form this does not
// read is an error, not an application left out.
func Apps(root string) ([]App, error) {
	files, err := yamlFiles(filepath.Join(root, BootstrapDir))
	if err != nil {
		return nil, err
	}
	var out []App
	declared := map[string]string{} // file -> the one application it declares, and nothing beside it
	docs := map[string]int{}        // file -> the documents in it
	objects := map[string]bool{}    // kind/name: the cluster holds one of each
	for _, f := range files {
		b, err := os.ReadFile(f)
		if err != nil {
			return nil, err
		}
		name := BootstrapDir + "/" + filepath.Base(f)
		dec := yaml.NewDecoder(bytes.NewReader(b))
		for {
			var d bootstrapDoc
			err := dec.Decode(&d)
			if err == io.EOF {
				break
			}
			if err != nil {
				return nil, fmt.Errorf("%s: %w", name, err)
			}
			if o := d.Kind + "/" + d.Metadata.Name; d.Kind != "" && objects[o] {
				return nil, fmt.Errorf("%s: a second %s named %s", name, d.Kind, d.Metadata.Name)
			} else {
				objects[o] = true
			}
			if d.Kind != "" {
				docs[f]++
			}
			var as []App
			switch d.Kind {
			case "":
				continue
			case "Application":
				var s appSpec
				if s, err = readSpec(&d.Spec); err == nil {
					var a App
					a, err = s.app(d.Metadata.Name, nil)
					as, declared[f] = []App{a}, a.Name
				}
			case "ApplicationSet":
				as, err = appSet(d.Spec)
			default:
				err = fmt.Errorf("a %s: what it deploys is not read", d.Kind)
			}
			if err != nil {
				return nil, fmt.Errorf("%s: %s: %w", name, d.Metadata.Name, err)
			}
			out = append(out, as...)
		}
	}
	if len(out) == 0 {
		return nil, errors.New(BootstrapDir + ": no application found")
	}
	// Argo CD holds one application of a name: of two declared, which one is
	// deployed is not known
	names := map[string]bool{}
	for _, a := range out {
		if names[a.Name] {
			return nil, fmt.Errorf("%s: two applications named %s", BootstrapDir, a.Name)
		}
		names[a.Name] = true
	}
	// The application that deploys this directory names the files of it that
	// are deployed: another file beside them is nobody's, but for the one
	// that declares that application, which is applied by hand.
	for _, a := range out {
		if a.Path != BootstrapDir || a.Include == "" {
			continue
		}
		for _, f := range files {
			ok, err := path.Match(a.Include, filepath.Base(f))
			if err != nil {
				return nil, fmt.Errorf("%s: include %q: %w", BootstrapDir, a.Include, err)
			}
			if !ok && (declared[f] != a.Name || docs[f] != 1) {
				return nil, fmt.Errorf("%s/%s: no application deploys it (%s takes %s)", BootstrapDir, filepath.Base(f), a.Name, a.Include)
			}
		}
	}
	return out, nil
}

func appSet(n yaml.Node) ([]App, error) {
	var s appSetSpec
	if err := strictly(&n, &s); err != nil {
		return nil, fmt.Errorf("a set this does not read: %w", err)
	}
	for _, i := range s.Ignore {
		for _, p := range i.JSONPointers {
			if !strings.HasPrefix(p, "/spec/syncPolicy/") {
				return nil, fmt.Errorf("it leaves %s of a live application alone: what that deploys is not here", p)
			}
		}
	}
	spec, err := readSpec(&s.Template.Spec)
	if err != nil {
		return nil, err
	}
	if s.TemplatePatch != "" {
		return nil, errors.New("a templatePatch: what it changes is not read")
	}
	var out []App
	for _, g := range s.Generators {
		l, ok := g["list"]
		if !ok || len(g) != 1 {
			return nil, fmt.Errorf("generators %v: only a list is read", slices.Sorted(maps.Keys(g)))
		}
		var list struct {
			Elements []map[string]string `yaml:"elements"`
			Template *listTemplate       `yaml:"template"`
		}
		if err := strictly(&l, &list); err != nil {
			return nil, fmt.Errorf("a list this does not read: %w", err)
		}
		if t := list.Template; t != nil && !t.onlyRetries(spec) {
			return nil, errors.New("a generator whose own template changes more than the retry: it is not read")
		}
		for _, e := range list.Elements {
			a, err := spec.app(s.Template.Metadata.Name, e)
			if err != nil {
				return nil, err
			}
			out = append(out, a)
		}
	}
	return out, nil
}

// strictly decodes a node into out, a field out does not know refused.
func strictly(n *yaml.Node, out any) error {
	b, err := yaml.Marshal(n)
	if err != nil {
		return err
	}
	dec := yaml.NewDecoder(bytes.NewReader(b))
	dec.KnownFields(true)
	return dec.Decode(out)
}

// readSpec is an application's spec, refused when it says something this
// does not read, or leaves a live rule as it is, whatever the file says.
func readSpec(n *yaml.Node) (appSpec, error) {
	var lax struct {
		Ignore []struct {
			Kind string `yaml:"kind"`
		} `yaml:"ignoreDifferences"`
	}
	if err := n.Decode(&lax); err != nil {
		return appSpec{}, err
	}
	for _, i := range lax.Ignore {
		if i.Kind == "" || strings.Contains(i.Kind, "*") || slices.Contains(ruleKinds, i.Kind) {
			return appSpec{}, fmt.Errorf("it ignores differences of kind %q: a live rule may not be the one here", i.Kind)
		}
	}
	var s appSpec
	if err := strictly(n, &s); err != nil {
		return appSpec{}, fmt.Errorf("a spec this does not read: %w", err)
	}
	return s, nil
}

// app is the application a spec declares, its {{parameters}} filled from e.
func (s appSpec) app(name string, e map[string]string) (App, error) {
	if !s.Sources.IsZero() {
		return App{}, errors.New("several sources: only one is read")
	}
	var src appSource
	if err := strictly(&s.Source, &src); err != nil {
		return App{}, fmt.Errorf("a source this does not render: %w", err)
	}
	if s.Destination.Server != ThisCluster || s.Destination.Name != "" {
		return App{}, fmt.Errorf("it deploys to %q %q, not to %s", s.Destination.Server, s.Destination.Name, ThisCluster)
	}
	if src.RepoURL != RepoURL || src.TargetRevision != "HEAD" && src.TargetRevision != "main" {
		return App{}, fmt.Errorf("it deploys %q at %q, not the main branch of %s: what it deploys is not here", src.RepoURL, src.TargetRevision, RepoURL)
	}
	a := App{Name: name, Path: src.Path, Namespace: s.Destination.Namespace, Directory: src.Directory != nil, Project: s.Project}
	if a.Directory {
		a.Include = src.Directory.Include
	}
	for _, f := range []*string{&a.Name, &a.Path, &a.Namespace} {
		*f = param.ReplaceAllStringFunc(*f, func(m string) string {
			if v, ok := e[param.FindStringSubmatch(m)[1]]; ok {
				return v
			}
			return m
		})
		if *f == "" || strings.Contains(*f, "{{") {
			return App{}, fmt.Errorf("a name, path or namespace is not known: %+v", a)
		}
	}
	if !filepath.IsLocal(a.Path) {
		return App{}, fmt.Errorf("path %s is outside the repository", a.Path)
	}
	a.Path = path.Clean(a.Path)
	return a, nil
}

var param = regexp.MustCompile(`\{\{\s*([A-Za-z0-9_]+)\s*\}\}`)

// yamlFiles are the manifests directly in dir, as Argo CD reads a directory
// that sets no recursion.
func yamlFiles(dir string) ([]string, error) {
	ents, err := os.ReadDir(dir)
	if err != nil {
		return nil, err
	}
	var out []string
	for _, e := range ents {
		if e.IsDir() {
			continue
		}
		switch filepath.Ext(e.Name()) {
		case ".yaml", ".yml", ".json":
			out = append(out, filepath.Join(dir, e.Name()))
		case ".jsonnet":
			return nil, fmt.Errorf("%s: Argo CD deploys what this Jsonnet file evaluates to, which is not read", filepath.Join(filepath.Base(dir), e.Name()))
		}
	}
	return out, nil
}

// vendored are the pinned dependencies of the charts under k8s/ that do not
// carry them in their own charts/: Argo CD fetches these when it renders,
// and a check that needs no network cannot. TestVendoredCharts keeps the
// files and the pins equal.
//
//go:embed charts/*.tgz charts/repositories.json
var vendored embed.FS

// loadChart loads the chart at rel with every dependency it pins: from its
// own charts/, else from vendored. One that is in neither, or is there at
// another version, is an error: its rules would not be read.
func loadChart(root, rel string) (*chart.Chart, error) {
	c, err := loader.LoadDir(filepath.Join(root, rel))
	if err != nil {
		return nil, fmt.Errorf("%s: %w", rel, err)
	}
	have := map[string]string{}
	for _, d := range c.Dependencies() {
		have[d.Name()] = d.Metadata.Version
	}
	for _, d := range c.Metadata.Dependencies {
		if v, ok := have[d.Name]; ok {
			if v != d.Version {
				return nil, fmt.Errorf("%s: charts/ holds %s %s, and Chart.yaml pins %s", rel, d.Name, v, d.Version)
			}
			continue
		}
		dc, err := vendoredChart(d.Name, d.Version, d.Repository)
		if err != nil && !errors.Is(err, fs.ErrNotExist) {
			return nil, fmt.Errorf("%s: the vendored chart of dependency %s %s cannot be used: %w", rel, d.Name, d.Version, err)
		}
		if err != nil {
			return nil, fmt.Errorf("%s: dependency %s %s is not vendored, so its rules cannot be read: helm pull %s --version %s --repo %s -d scripts/data-register/internal/inventory/charts, and add it to repositories.json there", rel, d.Name, d.Version, d.Name, d.Version, d.Repository)
		}
		c.AddDependency(dc)
		have[d.Name] = d.Version
	}
	return c, nil
}

// vendoredFrom is charts/repositories.json: each file and the repository it
// was pulled from. A chart of one name and version in another repository is
// another chart.
func vendoredFrom() (map[string]string, error) {
	b, err := vendored.ReadFile("charts/repositories.json")
	if err != nil {
		return nil, err
	}
	var from map[string]string
	return from, json.Unmarshal(b, &from)
}

func vendoredChart(name, version, repo string) (*chart.Chart, error) {
	file := name + "-" + version + ".tgz"
	b, err := vendored.ReadFile("charts/" + file)
	if err != nil {
		return nil, err
	}
	from, err := vendoredFrom()
	if err != nil {
		return nil, err
	}
	if strings.TrimSuffix(from[file], "/") != strings.TrimSuffix(repo, "/") {
		return nil, fmt.Errorf("charts/repositories.json says it is from %q, not %q", from[file], repo)
	}
	c, err := loader.LoadArchive(bytes.NewReader(b))
	if err != nil {
		return nil, err
	}
	if c.Name() != name || c.Metadata.Version != version {
		return nil, fmt.Errorf("it holds %s %s", c.Name(), c.Metadata.Version)
	}
	return c, nil
}

// capabilities is the cluster a chart is rendered for: its version, and the
// API versions it serves beyond Helm's defaults, which are those of the
// custom resources the applications install. Argo CD passes the
// destination's, so a template gated on one renders there (Codex review 466
// #3).
func capabilities(root string, apps []App) (*chartutil.Capabilities, error) {
	b, err := os.ReadFile(filepath.Join(root, KubeVersionFile))
	if err != nil {
		return nil, err
	}
	var vars struct {
		K3s string `yaml:"k3s_version"`
	}
	if err := yaml.Unmarshal(b, &vars); err != nil {
		return nil, fmt.Errorf("%s: %w", KubeVersionFile, err)
	}
	kv, err := chartutil.ParseKubeVersion(vars.K3s)
	if err != nil {
		return nil, fmt.Errorf("%s: k3s_version %q: %w", KubeVersionFile, vars.K3s, err)
	}
	caps := chartutil.DefaultCapabilities.Copy()
	caps.KubeVersion = *kv
	// Helm's defaults name each group and version; Argo CD also passes each
	// kind of them, which a template may ask for
	for k := range scheme.Scheme.AllKnownTypes() {
		caps.APIVersions = append(caps.APIVersions, k.GroupVersion().String()+"/"+k.Kind)
	}
	// the rule kinds' own APIs, whoever installs them
	caps.APIVersions = append(caps.APIVersions, vmruleAPI, vmruleAPI+"/VMRule", "monitoring.coreos.com/v1", "monitoring.coreos.com/v1/PrometheusRule")
	for _, a := range apps {
		files, err := renderApp(root, a, caps)
		if err != nil {
			return nil, err
		}
		for _, f := range slices.Sorted(maps.Keys(files)) {
			objs, err := objects(f, files[f])
			if err != nil {
				return nil, err
			}
			for _, o := range objs {
				if o.Kind != "CustomResourceDefinition" {
					continue
				}
				var crd struct {
					Spec struct {
						Group string `yaml:"group"`
						Names struct {
							Kind string `yaml:"kind"`
						} `yaml:"names"`
						Versions []struct {
							Name   string `yaml:"name"`
							Served bool   `yaml:"served"`
						} `yaml:"versions"`
					} `yaml:"spec"`
				}
				if err := o.node.Decode(&crd); err != nil {
					return nil, fmt.Errorf("%s: %w", f, err)
				}
				for _, v := range crd.Spec.Versions {
					if !v.Served {
						continue // the API server does not list it
					}
					gv := crd.Spec.Group + "/" + v.Name
					caps.APIVersions = append(caps.APIVersions, gv, gv+"/"+crd.Spec.Names.Kind)
				}
			}
		}
	}
	return caps, nil
}

// Rendered returns every manifest the applications deploy: rendered file
// (repository path) -> text, by application.
func Rendered(root string) (map[App]map[string]string, error) {
	apps, err := Apps(root)
	if err != nil {
		return nil, err
	}
	caps, err := capabilities(root, apps)
	if err != nil {
		return nil, err
	}
	out := map[App]map[string]string{}
	for _, a := range apps {
		files, err := renderApp(root, a, caps)
		if err != nil {
			return nil, err
		}
		out[a] = files
	}
	return out, nil
}

func isChart(root, rel string) bool {
	_, err := os.Stat(filepath.Join(root, rel, "Chart.yaml"))
	return err == nil
}

// renderApp renders one application: its chart c with Helm's own engine,
// its values.yaml and the application's release name and namespace; or, with
// no chart, the manifests in its directory.
func renderApp(root string, a App, caps *chartutil.Capabilities) (map[string]string, error) {
	// Argo CD merges these over the source the application declares
	for _, f := range []string{".argocd-source.yaml", ".argocd-source-" + a.Name + ".yaml"} {
		if _, err := os.Stat(filepath.Join(root, a.Path, f)); err == nil {
			return nil, fmt.Errorf("%s: %s overrides how Argo CD renders it, and is not read", a.Path, f)
		}
	}
	out := map[string]string{}
	if !isChart(root, a.Path) {
		for _, k := range []string{"kustomization.yaml", "kustomization.yml", "Kustomization"} {
			if _, err := os.Stat(filepath.Join(root, a.Path, k)); err == nil {
				return nil, fmt.Errorf("%s: a kustomization: what it deploys is not read", a.Path)
			}
		}
		files, err := yamlFiles(filepath.Join(root, a.Path))
		if err != nil {
			return nil, err
		}
		for _, f := range files {
			if a.Include != "" {
				ok, err := path.Match(a.Include, filepath.Base(f))
				if err != nil {
					return nil, fmt.Errorf("%s: include %q: %w", a.Path, a.Include, err)
				}
				if !ok {
					continue
				}
			}
			b, err := os.ReadFile(f)
			if err != nil {
				return nil, err
			}
			if strings.Contains(string(b), "+argocd:skip-file-rendering") {
				return nil, fmt.Errorf("%s: %s is marked for Argo CD to leave out", a.Path, filepath.Base(f))
			}
			out[a.Path+"/"+filepath.Base(f)] = string(b)
		}
		if len(out) == 0 {
			return nil, fmt.Errorf("%s: no manifest found", a.Path)
		}
		return out, nil
	}
	if a.Directory {
		return nil, fmt.Errorf("%s: a chart deployed as a directory: Argo CD does not render it", a.Path)
	}
	c, err := loadChart(root, a.Path)
	if err != nil {
		return nil, err
	}
	// a dependency's condition, tags, alias and imported values
	if err := chartutil.ProcessDependenciesWithMerge(c, map[string]interface{}{}); err != nil {
		return nil, fmt.Errorf("%s: %w", a.Path, err)
	}
	vals, err := chartutil.ToRenderValues(c, map[string]interface{}{}, chartutil.ReleaseOptions{
		Name: a.Name, Namespace: a.Namespace, Revision: 1, IsInstall: true,
	}, caps)
	if err != nil {
		return nil, fmt.Errorf("%s: %w", a.Path, err)
	}
	rendered, err := engine.Render(c, vals)
	if err != nil {
		return nil, fmt.Errorf("%s: helm cannot render it: %w", a.Path, err)
	}
	prefix := c.Name() + "/"
	for name, text := range rendered {
		if strings.HasSuffix(name, "NOTES.txt") || !strings.HasPrefix(name, prefix) {
			continue
		}
		out[a.Path+"/"+strings.TrimPrefix(name, prefix)] = text
	}
	for _, crd := range c.CRDObjects() {
		out[a.Path+"/"+strings.TrimPrefix(crd.Filename, prefix)] = string(crd.File.Data)
	}
	return out, nil
}

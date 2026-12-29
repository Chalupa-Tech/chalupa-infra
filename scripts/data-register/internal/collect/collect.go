// Package collect builds a snapshot from the cluster. It reads only through
// package source and holds what it reads only as value.Values and facts:
// the shared lists (streams, relations, jobs, volumes, nodes) once, then one
// recipe per contract's measure kind. Everything it runs is a read: kubectl
// get, the metrics and logs stores' Services through the API server, wget
// of a NATS server's monitoring port in its pod, and psql in a read-only
// transaction. Each is one a Claude session may make
// (k8s/platform/session-access), so a session can run a collection.
package collect

import (
	"errors"
	"fmt"
	"io"
	"sort"
	"strings"
	"time"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/contract"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/snapshot"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/source"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

// JSZServer is one NATS server's monitoring endpoint; Server is its name,
// which /varz must report and the stream's cluster.leader field names.
type JSZServer struct {
	Server string
	At     source.Monitor
}

// Config names where each store is reached.
type Config struct {
	DB        source.SQL
	DBCluster string
	// DBContainer is the PostgreSQL container in the primary pod.
	DBContainer string
	JSZ         []JSZServer // one per server: a stream with one replica is listed only where it lives
	// Scope is the namespaces the register covers: the tenant and the
	// platform stores it depends on. A volume elsewhere is not read.
	Scope []string
	// Lookback bounds instant queries: a series with no sample this recent
	// is not read. Twice the longest scrape interval (60 s) in the cluster.
	Lookback string
}

func natsServer(pod string) JSZServer {
	return JSZServer{pod, source.Monitor{Namespace: "nats", Pod: pod, Container: "nats", Port: 8222}}
}

var DefaultConfig = Config{
	DB:          source.SQL{Namespace: "schwab-ddowell", Container: "postgres", Database: "market"},
	DBCluster:   "timescaledb",
	DBContainer: "postgres",
	JSZ:         []JSZServer{natsServer("nats-0"), natsServer("nats-1"), natsServer("nats-2")},
	Lookback:    "120s",
	Scope:       snapshot.Scope,
}

// Collector reads the cluster once.
type Collector struct {
	R         source.Runner
	Cfg       Config
	Contracts []*contract.Contract
	// Catalog is the relations the repository's migrations declare
	// (data-contracts/schema-catalog.json).
	Catalog []string
	// Site is the cluster's own names data-contracts/names.json declares;
	// Collect refuses to run without it.
	Site map[value.NameKind]map[string]bool
	Now  func() time.Time
	Log  io.Writer

	src   *source.Fetcher
	names value.Names
	s     *snapshot.Snapshot
	inv   inventory
}

// Calls is every call the last Collect made, in order (for tests).
func (c *Collector) Calls() []source.Call { return c.src.Calls }

// reaches is the flag "a sample read as of so many days ago is the
// object's own": it was created longer ago than that and the time an
// instant query looks back for a sample, or the sample may be one its
// predecessor of the same name left.
func (c *Collector) reaches(created value.Value, days float64) value.Value {
	back, err := time.ParseDuration(c.src.Lookback)
	if err != nil {
		return value.Unread(value.Flag, value.Missing)
	}
	age, ok := c.ageDays(created)
	if !ok {
		return value.Unread(value.Flag, value.Missing)
	}
	return value.AtLeast(value.Of(value.Days, age), days+back.Hours()/24)
}

// begin sets up one collection: its instant, its reads and its lists.
func (c *Collector) begin() {
	// one instant for the whole collection: every metric is evaluated at it
	at := source.EvalAt(c.Now())
	c.src = &source.Fetcher{R: c.R, Log: c.Log, Lookback: c.Cfg.Lookback, At: at.Unix()}
	decl := Declared(c.Contracts, c.Catalog, c.Site)
	c.names = value.Names{D: decl}
	c.s = &snapshot.Snapshot{CollectedAt: at.UTC().Format(time.RFC3339), Datasets: map[string]*snapshot.Dataset{}}
	c.inv = inventory{}
}

// inScope reports whether the register covers a namespace.
func (c *Collector) inScope(ns string) bool {
	covered := map[string]bool{}
	for _, x := range c.Cfg.Scope {
		covered[x] = true
	}
	return covered[ns]
}

func (c *Collector) logf(f string, a ...any) {
	if c.Log != nil {
		fmt.Fprintf(c.Log, f+"\n", a...)
	}
}

// Declared is what the contracts, the schema catalog's relations and the
// declared site names declare: the names that must be declared to be
// written.
func Declared(cs []*contract.Contract, catalog []string, site map[value.NameKind]map[string]bool) *value.Declared {
	d := &value.Declared{Streams: map[string]bool{}, Consumers: map[string]map[string]bool{},
		Subjects: map[string]map[string]bool{}, Relations: map[string]bool{}, Site: site}
	for _, k := range cs {
		ms := k.Measure()
		if ms.Kind == "nats-stream" {
			d.Streams[ms.Target] = true
			subs, cons := k.StreamNames()
			d.Subjects[ms.Target], d.Consumers[ms.Target] = subs, cons
		}
		if SQLKinds[ms.Kind] {
			for _, r := range k.Relations() {
				d.Relations[r] = true
			}
		}
	}
	for _, r := range catalog {
		d.Relations[r] = true
	}
	return d
}

// SQLKinds are the measure kinds of database contracts.
var SQLKinds = map[string]bool{"table": true, "hypertable": true, "view": true, "cagg": true}

// fixedTargets are the stores whose recipes read a configured endpoint
// rather than the contract's target: the contract must name that one.
var fixedTargets = map[string]string{
	"victoriametrics": "observability/vmsingle-vmstack",
	"victorialogs":    "observability/victoria-logs-victoria-logs-single-server",
	"victoriatraces":  "observability/victoria-traces-vt-single-server",
}

// Collect reads everything. It returns an error, and no snapshot, when a
// list the coverage check compares contracts with could not be read whole,
// or when the database pod restarted or changed while it ran.
func (c *Collector) Collect() (*snapshot.Snapshot, error) {
	for _, k := range c.Contracts {
		ms := k.Measure()
		if want, ok := fixedTargets[ms.Kind]; ok && ms.Target != want {
			return nil, fmt.Errorf("%s: the %s recipe reads %s, the contract names %s; nothing written (change the collector's config with the contract)", k.ID, ms.Kind, want, ms.Target)
		}
		if _, ok := recipes[ms.Kind]; !ok {
			return nil, fmt.Errorf("%s: no recipe for measure kind %q; nothing written", k.ID, ms.Kind)
		}
		if k.Path != "" {
			if err := k.OnDisk(); err != nil {
				return nil, fmt.Errorf("read contract %s: %w", k.Path, err)
			}
		}
	}
	if c.Now == nil {
		c.Now = time.Now
	}
	if c.Site == nil {
		return nil, fmt.Errorf("no declared site names (data-contracts/names.json); nothing written")
	}
	c.begin()

	before, err := c.dbPod()
	if err != nil {
		return nil, err
	}
	c.Cfg.DB.Pod = before.pod

	// The stream and relation lists are what the coverage check compares
	// contracts with, so a partial read must not replace the snapshot.
	c.logf("streams")
	if err := c.readStreams(); err != nil {
		return nil, fmt.Errorf("streams: %v; nothing written", err)
	}
	c.logf("database catalog")
	if err := c.readCatalog(); err != nil {
		return nil, fmt.Errorf("database catalog: %v; nothing written", err)
	}
	if missing := c.missingContracted(); len(missing) > 0 {
		return nil, fmt.Errorf("contracted, and not live exactly once: %s; nothing written (if one was removed on purpose, remove its contract first)", strings.Join(missing, ", "))
	}
	c.logf("pods, volumes and nodes")
	// The pod list gives the workload allowlist for log labels and the
	// volume owners: without it the run fails rather than guess.
	if err := c.readPods(); err != nil {
		return nil, fmt.Errorf("pods: %v; nothing written", err)
	}
	// every PromQL answer comes through one Service, proven here and at the
	// end to lead to the pod that is the metrics store
	if pod, ok := c.storePod(vmStoreOf.claim); ok {
		at, p := c.src.EndpointOf("kube:metrics-endpoint", vmStoreOf.job, vmStoreOf.port, pod)
		if p != nil {
			return nil, fmt.Errorf("metrics store: %s; nothing written", p.Words())
		}
		c.inv.metrics = at
	}
	c.readVolumes()
	c.readNodes()
	c.readDatabase()

	for _, k := range c.Contracts {
		if k.Proposed() {
			c.logf("dataset %s: proposed, not measured", k.ID)
			continue
		}
		ms := k.Measure()
		c.logf("dataset %s (%s)", k.ID, ms.Kind)
		d := snapshot.NewDataset(ms.Selector())
		c.s.Datasets[k.ID] = d
		mark := c.src.Mark()
		recipes[ms.Kind].build(c, d, k)
		d.Problems = merge(d.Problems, c.src.ProblemsSince(mark))
	}

	// every PromQL answer came from the pod of one name: another pod of that
	// name is another store (Codex review 591/4 #2)
	if pod, ok := c.storePod(vmStoreOf.claim); ok {
		if !c.src.Same("kube:metrics-pod", pod).True() {
			return nil, fmt.Errorf("STOP: the metrics store's pod (kube:metrics-pod) is not known to be the one the collection began with; nothing written")
		}
		if !c.src.Held("kube:metrics-endpoint", c.inv.metrics).True() {
			return nil, fmt.Errorf("STOP: the metrics store's Service (kube:metrics-endpoint) is not known to have led to one pod throughout; nothing written")
		}
	}
	after, err := c.dbPod()
	if err != nil {
		return nil, err
	}
	if after.pod != before.pod || after.uid != before.uid || after.container != before.container {
		return nil, fmt.Errorf("STOP: the database primary or its container (kube:db-primary) changed during collection; nothing written")
	}
	if c.src.Moved {
		return nil, fmt.Errorf("STOP: the database server process changed during collection (its start time or database oid differs between reads); nothing written")
	}
	if !value.Agree(value.Count, after.restarts, before.restarts).Known() {
		return nil, fmt.Errorf("STOP: database pod %s restart count went from %s to %s during collection; nothing written", before.pod, value.Format(before.restarts), value.Format(after.restarts))
	}
	Private(c.s, c.Contracts)
	if n := snapshot.Seal(c.s, c.names.D, c.Log); n > 0 {
		c.logf("sealed %d values that failed the checks", n)
	}
	return c.s, nil
}

func merge(a, b []source.Problem) []source.Problem {
	seen := map[source.Problem]bool{}
	var out []source.Problem
	for _, p := range append(append([]source.Problem{}, a...), b...) {
		if !seen[p] {
			seen[p] = true
			out = append(out, p)
		}
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Read != out[j].Read {
			return out[i].Read < out[j].Read
		}
		return out[i].Kind < out[j].Kind
	})
	return out
}

// dbIdentity is what must not change while the collector reads: the
// primary pod (by uid, so a pod recreated under the same name is a change)
// and its PostgreSQL container (by container id and restart count). The
// SQL bracket (source.Query) also catches a restart in place.
type dbIdentity struct {
	pod, uid  string
	container source.Token
	restarts  value.Value
}

// dbPod finds the database primary and its PostgreSQL container, which must
// be reported once and ready.
func (c *Collector) dbPod() (dbIdentity, error) {
	var none dbIdentity
	d, p := c.src.KubeSelect("kube:db-primary", source.Pods, c.Cfg.DB.Namespace,
		map[string]string{"cnpg.io/cluster": c.Cfg.DBCluster, "cnpg.io/instanceRole": "primary"})
	if p != nil {
		return none, fmt.Errorf("find database pod (kube:db-primary): %s; nothing written", p.Words())
	}
	items := d.Items("items")
	if len(items) != 1 {
		return none, fmt.Errorf("find database pod (kube:db-primary): %d primaries; nothing written", len(items))
	}
	obj, ok := items[0].Object()
	if !ok || !(value.Names{}).N(value.NServer, obj.Name, "").Known() {
		return none, fmt.Errorf("find database pod (kube:db-primary): the primary's name is not a pod name; nothing written")
	}
	id := dbIdentity{pod: obj.Name, uid: obj.UID}
	cs := source.IndexBy(items[0].Items("status.containerStatuses"), d.OK(), source.ByField("name"))
	s, l := cs.Get(c.Cfg.DBContainer)
	if l != value.Found {
		return none, fmt.Errorf("find database pod (kube:db-primary): no single status for container %s; nothing written", c.Cfg.DBContainer)
	}
	id.restarts = s.Num("restartCount", value.Count)
	id.container, _ = s.Token("containerID")
	if !s.Flag("ready").True() {
		return none, fmt.Errorf("find database pod (kube:db-primary): container %s of %s is not ready; nothing written", c.Cfg.DBContainer, obj.Name)
	}
	if ps := d.Problems(); len(ps) > 0 || !id.restarts.Known() || id.container == (source.Token{}) {
		return none, fmt.Errorf("find database pod (kube:db-primary): its identity could not be read; nothing written")
	}
	return id, nil
}

// missingContracted lists contracted streams and relations the live lists
// lack, so a partial read cannot shrink the coverage baseline.
func (c *Collector) missingContracted() []string {
	var out []string
	seen := func(l value.Lookup) string {
		if l == value.Absent {
			return "not in"
		}
		return "more than once in"
	}
	for _, k := range c.Contracts {
		if k.Proposed() {
			continue
		}
		m := k.Measure()
		switch {
		case m.Kind == "nats-stream":
			if _, l := c.s.Stream(m.Target); l != value.Found {
				out = append(out, "stream "+m.Target+" ("+seen(l)+" jsz)")
			}
		case SQLKinds[m.Kind]:
			for _, r := range k.Relations() {
				if _, l := c.s.Relation(r); l != value.Found {
					out = append(out, "relation "+r+" ("+seen(l)+" sql:catalog)")
				}
			}
		}
	}
	sort.Strings(out)
	return out
}

// Primary is the market database's primary pod, found as Collect finds it,
// for a command that only runs queries (internal/checks).
// still is asked after the last read: it is an error when another pod or
// container is the primary by then.
func Primary(r source.Runner, cfg Config, log io.Writer) (db source.SQL, still func() error, err error) {
	c := &Collector{R: r, Cfg: cfg, Log: log, src: &source.Fetcher{R: r, Log: log}}
	id, err := c.dbPod()
	if err != nil {
		return source.SQL{}, nil, err
	}
	db = cfg.DB
	db.Pod = id.pod
	return db, func() error {
		after, err := c.dbPod()
		if err == nil && (after.pod != id.pod || after.uid != id.uid || after.container != id.container) {
			err = errors.New("the database primary or its container (kube:db-primary) changed during the reads; nothing written")
		}
		return err
	}, nil
}

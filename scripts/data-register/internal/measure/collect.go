package measure

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net/url"
	"os"
	"os/exec"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/contract"
)

// Runner runs kubectl. Tests substitute a fake.
type Runner interface {
	Kubectl(args ...string) ([]byte, error)
}

// Kubectl runs the real kubectl. What kubectl wrote to stderr, and what it
// wrote to stdout before it failed, go to Log (the collector's local log,
// never a committed file); the error it returns carries the exit status only.
type Kubectl struct {
	Log io.Writer
}

func (k Kubectl) Kubectl(args ...string) ([]byte, error) {
	cmd := exec.Command("kubectl", args...)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if err != nil {
		if k.Log != nil {
			fmt.Fprintf(k.Log, "kubectl %s: %v\n%s\n%s\n", strings.Join(args, " "), err, strings.TrimSpace(stderr.String()), strings.TrimSpace(string(out)))
		}
		return nil, fmt.Errorf("kubectl failed: %w", err)
	}
	return out, nil
}

// Config names where each store is reached.
type Config struct {
	DBNamespace string
	DBCluster   string
	DBName      string
	JSZPaths    []string // one per server; a stream with one replica is listed only where it lives
	VMBase      string
	VLBase      string
	VTBase      string
}

var DefaultConfig = Config{
	DBNamespace: "schwab-ddowell",
	DBCluster:   "timescaledb",
	DBName:      "market",
	JSZPaths: []string{
		"/api/v1/namespaces/nats/pods/nats-0:8222/proxy/jsz?acc=$G&streams=true&consumers=true&config=true",
		"/api/v1/namespaces/nats/pods/nats-1:8222/proxy/jsz?acc=$G&streams=true&consumers=true&config=true",
		"/api/v1/namespaces/nats/pods/nats-2:8222/proxy/jsz?acc=$G&streams=true&consumers=true&config=true",
	},
	VMBase: "/api/v1/namespaces/observability/services/vmsingle-vmstack:8428/proxy",
	VLBase: "/api/v1/namespaces/observability/services/victoria-logs-victoria-logs-single-server:9428/proxy",
	VTBase: "/api/v1/namespaces/observability/services/victoria-traces-vt-single-server:10428/proxy",
}

type Collector struct {
	R         Runner
	Cfg       Config
	Contracts []*contract.Contract
	Now       func() time.Time
	Log       io.Writer

	m       *Measured
	dbPod   string
	matByCA map[string]string // cagg schema.name -> materialization hypertable name
	compr   map[string]compression
	vols    map[string]*Volume // namespace/name
	// workloads holds namespace/container for every container the API
	// server lists; only these pairs are written from log labels.
	workloads map[string]bool
	// reviewed is the text of every contract file: a subject, filter or
	// consumer name is written only if it appears there whole.
	reviewed string
}

type compression struct {
	chunks, compressed int64
	before, after      int64
}

// kubectl runs one call. Whatever the runner says about a failure goes to
// the local log only; the error returned is made of fixed words, the verb and
// resource or path this collector built, and the exit status, so no remote
// text reaches a dataset's errors or a warning.
func (c *Collector) kubectl(args ...string) ([]byte, error) {
	out, err := c.R.Kubectl(args...)
	if err == nil {
		return out, nil
	}
	c.logf("%s: %v", describeCall(args), err)
	status := "no exit status"
	var ee *exec.ExitError
	if errors.As(err, &ee) {
		status = fmt.Sprintf("exit status %d", ee.ExitCode())
	}
	return nil, fmt.Errorf("kubectl %s failed (%s)", describeCall(args), status)
}

// describeCall names a call from the words the collector put in it: the verb
// and the resource, or the --raw path, or psql in the database pod.
func describeCall(args []string) string {
	for i, a := range args {
		switch a {
		case "--raw":
			if i+1 < len(args) {
				return "get --raw " + args[i+1]
			}
		case "exec":
			if i+1 < len(args) {
				return "exec psql in " + args[i+1]
			}
		case "get":
			for _, r := range args[i+1:] {
				if !strings.HasPrefix(r, "-") {
					return "get " + r
				}
			}
			return "get"
		}
	}
	return "call"
}

// decode reads a JSON response. A decode error can quote the response, so it
// goes to the local log and the error returned says only that the shape was
// not the expected one.
func (c *Collector) decode(out []byte, v any, what string) error {
	if err := json.Unmarshal(out, v); err != nil {
		c.logf("%s: %v", what, err)
		return fmt.Errorf("%s: response is not the expected JSON", what)
	}
	return nil
}

func (c *Collector) logf(f string, a ...any) {
	if c.Log != nil {
		fmt.Fprintf(c.Log, f+"\n", a...)
	}
}

func (c *Collector) warn(f string, a ...any) {
	if c.m == nil {
		c.logf("warning: "+f, a...)
		return
	}
	c.m.Warnings = append(c.m.Warnings, fmt.Sprintf(f, a...))
	c.logf("warning: "+f, a...)
}

// Collect reads everything. It returns an error, and no result, if the
// database pod restarted while it ran.
func (c *Collector) Collect() (*Measured, error) {
	var b strings.Builder
	for _, k := range c.Contracts {
		if k.Path != "" {
			t, err := os.ReadFile(k.Path)
			if err != nil {
				return nil, fmt.Errorf("read contract %s: %w", k.Path, err)
			}
			b.Write(t)
			b.WriteByte('\n')
		}
	}
	c.reviewed = b.String()
	if err := c.checkTargets(); err != nil {
		return nil, err
	}
	if c.Now == nil {
		c.Now = time.Now
	}
	c.m = &Measured{CollectedAt: c.Now().UTC().Format(time.RFC3339), Datasets: map[string]*Dataset{}}

	pod, before, err := c.findDBPod()
	if err != nil {
		return nil, err
	}
	c.dbPod = pod

	// The stream and relation lists are what the CI coverage check compares
	// contracts with, so a partial read must not replace the snapshot.
	c.logf("streams")
	if err := c.collectStreams(); err != nil {
		return nil, fmt.Errorf("streams: %w; nothing written", err)
	}
	if len(c.m.Streams) == 0 {
		return nil, fmt.Errorf("streams: /jsz listed none; nothing written")
	}
	c.logf("database catalog")
	if err := c.collectCatalog(); err != nil {
		return nil, fmt.Errorf("database catalog: %w; nothing written", err)
	}
	if len(c.m.Relations) == 0 {
		return nil, fmt.Errorf("database catalog: no relations; nothing written")
	}
	if missing := c.missingContracted(); len(missing) > 0 {
		return nil, fmt.Errorf("contracted but not seen live: %s; nothing written (if it was removed on purpose, remove its contract first)", strings.Join(missing, ", "))
	}
	c.logf("volumes and nodes")
	// The pod list feeds the workload allowlist for log labels and the
	// volume owners: without it the run fails rather than guess.
	owners, err := c.pvcOwners()
	if err != nil {
		return nil, fmt.Errorf("pods: %w; nothing written", err)
	}
	if err := c.collectVolumes(owners); err != nil {
		c.m.VolumesNotRead = true
		c.warn("volumes: not collected (%v)", err)
	}
	if err := c.collectNodes(); err != nil {
		c.m.NodesNotRead = true
		c.warn("nodes: not collected (%v)", err)
	}
	c.collectDatabase()

	for _, k := range c.Contracts {
		ms := k.Measure()
		c.logf("dataset %s (%s)", k.ID, ms.Kind)
		d := &Dataset{Selector: ms.Selector()}
		c.m.Datasets[k.ID] = d
		c.dataset(d, ms)
	}

	afterPod, after, err := c.findDBPod()
	if err != nil {
		return nil, err
	}
	if afterPod != pod {
		return nil, fmt.Errorf("STOP: the database primary changed from %s to %s during collection; nothing written", pod, afterPod)
	}
	if after > before {
		return nil, fmt.Errorf("STOP: database pod %s restart count rose from %d to %d during collection; nothing written", pod, before, after)
	}
	if n := SealLogged(c.m, AllowedFrom(c.Contracts), c.Log); n > 0 {
		c.logf("sealed %d values that failed the checks", n)
	}
	return c.m, nil
}

// missingContracted lists contracted streams and relations the live
// inventory lacks, so a partial read cannot shrink the coverage baseline.
func (c *Collector) missingContracted() []string {
	streams, rels := map[string]bool{}, map[string]bool{}
	for _, s := range c.m.Streams {
		streams[s.Name] = true
	}
	for _, r := range c.m.Relations {
		rels[r.Name] = true
	}
	var out []string
	for _, k := range c.Contracts {
		m := k.Measure()
		switch m.Kind {
		case "nats-stream":
			if !streams[m.Target] {
				out = append(out, "stream "+m.Target)
			}
		case "hypertable", "table", "cagg", "view":
			for _, r := range k.Relations() {
				if !rels[r] {
					out = append(out, "relation "+r)
				}
			}
		}
	}
	sort.Strings(out)
	return out
}

// fixedTargets are the stores whose collectors read a configured endpoint
// rather than the contract's target: the contract must name that one.
var fixedTargets = map[string]string{
	"victoriametrics": "observability/vmsingle-vmstack",
	"victorialogs":    "observability/victoria-logs-victoria-logs-single-server",
	"victoriatraces":  "observability/victoria-traces-vt-single-server",
}

func (c *Collector) checkTargets() error {
	for _, k := range c.Contracts {
		ms := k.Measure()
		if want, ok := fixedTargets[ms.Kind]; ok && ms.Target != want {
			return fmt.Errorf("%s: the %s collector reads %s, the contract names %s; nothing written (change the collector's config with the contract)", k.ID, ms.Kind, want, ms.Target)
		}
	}
	return nil
}

func (c *Collector) dataset(d *Dataset, ms contract.Measure) {
	fail := func(err error) {
		if err != nil {
			d.Errors = append(d.Errors, err.Error())
		}
	}
	switch ms.Kind {
	case "hypertable", "table":
		fail(c.relationDataset(d, ms))
	case "cagg":
		fail(c.caggDataset(d, ms))
	case "view":
		d.Details = append(d.Details, "a plain view stores nothing")
	case "nats-stream":
		fail(c.streamDataset(d, ms.Target))
	case "victoriametrics":
		fail(c.vmDataset(d))
	case "victorialogs":
		fail(c.vlDataset(d))
	case "victoriatraces":
		fail(c.vtDataset(d))
	case "pvc":
		fail(c.pvcDataset(d, ms.Target))
	case "cnpg-backup":
		fail(c.cnpgDataset(d, ms.Target))
	case "cronjob":
		fail(c.cronjobDataset(d, ms.Target))
	case "etcd-snapshots":
		fail(c.etcdDataset(d))
	default:
		fail(fmt.Errorf("unknown measure kind %q", ms.Kind))
	}
}

// ---- kubectl helpers

func (c *Collector) getJSON(v any, args ...string) error {
	out, err := c.kubectl(append(args, "-o", "json")...)
	if err != nil {
		return err
	}
	return c.decode(out, v, "kubectl "+describeCall(args))
}

func (c *Collector) raw(path string) ([]byte, error) {
	return c.kubectl("get", "--raw", path)
}

func (c *Collector) findDBPod() (string, int64, error) {
	var pods struct {
		Items []struct {
			Metadata struct{ Name string }
			Status   struct {
				ContainerStatuses []struct {
					Name         string
					RestartCount int64
				}
			}
		}
	}
	if err := c.getJSON(&pods, "-n", c.Cfg.DBNamespace, "get", "pods", "-l",
		"cnpg.io/cluster="+c.Cfg.DBCluster+",cnpg.io/instanceRole=primary"); err != nil {
		return "", 0, fmt.Errorf("find database pod: %w", err)
	}
	if len(pods.Items) != 1 {
		return "", 0, fmt.Errorf("find database pod: %d primaries", len(pods.Items))
	}
	p := pods.Items[0]
	if !dnsName(p.Metadata.Name) {
		return "", 0, fmt.Errorf("find database pod: the primary's name is not a pod name")
	}
	var n int64
	for _, s := range p.Status.ContainerStatuses {
		n += s.RestartCount
	}
	return p.Metadata.Name, n, nil
}

// sqlPrelude drops the exec'd superuser to the read-only predefined role and
// pins the search path, so no function an application role created in
// public can be picked up; TimescaleDB calls are schema-qualified and given
// exact argument types.
const sqlPrelude = "set role pg_read_all_data; set search_path = pg_catalog; "

// psql runs one statement read-only with a 30 s timeout; rows split on \x1f.
func (c *Collector) psql(sql string) ([][]string, error) {
	out, err := c.kubectl("-n", c.Cfg.DBNamespace, "exec", c.dbPod, "-c", "postgres", "--",
		"env", "PGOPTIONS=-c default_transaction_read_only=on -c statement_timeout=30000",
		"psql", "-X", "-q", "-d", c.Cfg.DBName, "-At", "-F", "\x1f", "-v", "ON_ERROR_STOP=1", "-c", sqlPrelude+sql)
	if err != nil {
		return nil, err
	}
	var rows [][]string
	for _, line := range strings.Split(strings.TrimRight(string(out), "\n"), "\n") {
		if line == "" {
			continue
		}
		rows = append(rows, strings.Split(line, "\x1f"))
	}
	return rows, nil
}

type sample struct {
	Labels map[string]string
	Value  float64
}

func (c *Collector) vmQuery(q string) ([]sample, error) {
	out, err := c.raw(c.Cfg.VMBase + "/api/v1/query?query=" + url.QueryEscape(q))
	if err != nil {
		return nil, err
	}
	var r struct {
		Status string
		Data   struct {
			Result []struct {
				Metric map[string]string
				Value  []any
			}
		}
	}
	if err := c.decode(out, &r, "query "+q); err != nil {
		return nil, err
	}
	if r.Status != "success" {
		return nil, fmt.Errorf("query %s: status is not success", q)
	}
	var s []sample
	dropped := 0
	for _, x := range r.Data.Result {
		if len(x.Value) != 2 {
			dropped++
			continue
		}
		str, ok := x.Value[1].(string)
		if !ok {
			dropped++
			continue
		}
		v, err := strconv.ParseFloat(str, 64)
		if err != nil || math.IsNaN(v) {
			dropped++
			continue
		}
		s = append(s, sample{x.Metric, v})
	}
	if dropped > 0 {
		c.logf("query %s: %d of %d samples dropped (bad shape, NaN or not a number)", q, dropped, len(r.Data.Result))
		if len(s) == 0 {
			return nil, fmt.Errorf("query %s: all %d samples unreadable", q, dropped)
		}
	}
	return s, nil
}

// vmScalar returns the single value of q, or nil if there is none.
func (c *Collector) vmScalar(q string) (*float64, error) {
	s, err := c.vmQuery(q)
	if err != nil || len(s) == 0 {
		return nil, err
	}
	return &s[0].Value, nil
}

func (c *Collector) vmBy(q, label string) map[string]float64 {
	s, err := c.vmQuery(q)
	if err != nil {
		c.warn("%s: %v", q, err)
		return nil
	}
	out := map[string]float64{}
	for _, x := range s {
		out[x.Labels[label]] = x.Value
	}
	return out
}

// ---- streams

type jszCluster struct {
	Leader   string
	Replicas []struct {
		Name    string
		Current bool
		Lag     int64
		Offline bool
	}
}

type jszStream struct {
	Name   string
	Config struct {
		Subjects    []string
		Retention   string
		MaxAge      int64 `json:"max_age"`
		MaxBytes    int64 `json:"max_bytes"`
		Discard     string
		NumReplicas int `json:"num_replicas"`
	}
	State struct {
		Messages int64
		Bytes    int64
		FirstTS  string `json:"first_ts"`
	}
	Cluster        jszCluster
	ConsumerDetail []struct {
		Name   string
		Paused bool
		Config struct {
			DurableName    string   `json:"durable_name"`
			FilterSubject  string   `json:"filter_subject"`
			FilterSubjects []string `json:"filter_subjects"`
		}
		NumPending    int64 `json:"num_pending"`
		NumAckPending int64 `json:"num_ack_pending"`
		Delivered     struct {
			LastActive string `json:"last_active"`
		}
		Cluster jszCluster
	} `json:"consumer_detail"`
}

type jsz struct {
	ServerID       string `json:"server_id"`
	AccountDetails []struct {
		StreamDetail []jszStream `json:"stream_detail"`
	} `json:"account_details"`
}

func (c *Collector) collectStreams() error {
	// Each server reports its own replica's state; a follower can lag. The
	// stream's state comes from its leader's report and each consumer's
	// from the consumer's leader.
	type seen struct {
		server string
		s      jszStream
	}
	by := map[string][]seen{}
	var order []string
	for _, path := range c.Cfg.JSZPaths {
		out, err := c.raw(path)
		if err != nil {
			return fmt.Errorf("%s: %w", path, err)
		}
		var j jsz
		if err := c.decode(out, &j, path); err != nil {
			return err
		}
		server := serverOf(path)
		if j.ServerID == "" {
			return fmt.Errorf("%s: /jsz response has no server_id", server)
		}
		if len(j.AccountDetails) == 0 {
			return fmt.Errorf("%s: /jsz response has no JetStream account details", server)
		}
		for _, a := range j.AccountDetails {
			for _, s := range a.StreamDetail {
				if by[s.Name] == nil {
					order = append(order, s.Name)
				}
				by[s.Name] = append(by[s.Name], seen{server, s})
			}
		}
	}
	for _, name := range order {
		reps := by[name]
		s, from := reps[0].s, ""
		for _, r := range reps {
			if r.s.Cluster.Leader != "" && r.s.Cluster.Leader == r.server {
				s, from = r.s, r.server
			}
		}
		st := Stream{
			Name: s.Name, Subjects: c.subjects(s.Config.Subjects),
			Retention: fixedWord(s.Config.Retention, "limits", "interest", "workqueue"),
			MaxAgeH:   float64(s.Config.MaxAge) / 3.6e12, MaxBytes: s.Config.MaxBytes,
			Discard: fixedWord(s.Config.Discard, "old", "new"), Replicas: s.Config.NumReplicas,
			Messages: s.State.Messages, Bytes: s.State.Bytes, FirstTime: readableTime(s.State.FirstTS),
			StateFrom: serverName(from),
		}
		if from == "" && s.Config.NumReplicas > 1 {
			st.StateFrom = "a replica (leader not read)"
		}
		if from != "" && len(s.Cluster.Replicas) > 0 {
			// The leader's report lists the followers; the leader is current.
			cur, tot := 1, 1+len(s.Cluster.Replicas)
			for _, r := range s.Cluster.Replicas {
				if r.Current && !r.Offline {
					cur++
				}
			}
			st.ReplicasCurrent, st.ReplicasTotal = &cur, &tot
		}
		for _, k := range s.ConsumerDetail {
			kk, kfrom := k, ""
			for _, r := range reps {
				for _, x := range r.s.ConsumerDetail {
					if x.Name == k.Name && x.Cluster.Leader != "" && x.Cluster.Leader == r.server {
						kk, kfrom = x, r.server
					}
				}
			}
			f := kk.Config.FilterSubjects
			if kk.Config.FilterSubject != "" {
				f = append([]string{kk.Config.FilterSubject}, f...)
			}
			cons := Consumer{Name: c.safe(kk.Name), Filters: c.subjects(f), Pending: kk.NumPending,
				AckPending: kk.NumAckPending, LastActive: readableTime(kk.Delivered.LastActive), StateFrom: serverName(kfrom),
				Durable: kk.Config.DurableName != "", Paused: kk.Paused}
			if kfrom == "" && s.Config.NumReplicas > 1 {
				cons.StateFrom = "a replica (leader not read)"
			}
			st.Consumers = append(st.Consumers, cons)
		}
		c.m.Streams = append(c.m.Streams, st)
	}
	sort.Slice(c.m.Streams, func(i, j int) bool { return c.m.Streams[i].Name < c.m.Streams[j].Name })
	return nil
}

// subjects writes a subject or filter only if a contract names it, else
// <unreviewed>: an identifier in a subject never reaches a committed file.
func (c *Collector) subjects(in []string) []string {
	out := make([]string, 0, len(in))
	for _, s := range in {
		out = append(out, c.safe(s))
	}
	return out
}

// safe returns s if it appears whole in a contract file, else <unreviewed>.
func (c *Collector) safe(s string) string {
	if tokenIn(c.reviewed, s) {
		return s
	}
	return "<unreviewed>"
}

// fixedWord is s if it is one of the words, else "(unrecognised)": a value
// read from a response is written only when it is a known enum member.
func fixedWord(s string, words ...string) string {
	for _, w := range words {
		if s == w {
			return s
		}
	}
	return unrecognised
}

// serverName is a NATS server name (a pod name) or empty.
func serverName(s string) string {
	if s == "" || dnsName(s) {
		return s
	}
	return "(unreviewed name 1)"
}

func nameByte(b byte) bool {
	return b == '.' || b == '-' || b == '_' || b == '*' || b == '>' || (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9')
}

var podInPath = regexp.MustCompile(`/pods/([^/:]+)`)

// serverOf names the NATS server a /jsz path reads: the pod, whose name is
// the server name in this chart.
func serverOf(path string) string {
	if m := podInPath.FindStringSubmatch(path); m != nil {
		return m[1]
	}
	return ""
}

func (c *Collector) streamDataset(d *Dataset, name string) error {
	var st *Stream
	for i := range c.m.Streams {
		if c.m.Streams[i].Name == name {
			st = &c.m.Streams[i]
		}
	}
	if st == nil {
		return fmt.Errorf("stream %s not in /jsz", name)
	}
	d.Rows, d.Bytes = ptr(st.Messages), ptr(st.Bytes)
	d.Oldest = st.FirstTime
	d.Details = append(d.Details, fmt.Sprintf("%s retention, max age %s, discard %s, %d replicas", st.Retention, maxAgeText(st.MaxAgeH), st.Discard, st.Replicas))
	if st.ReplicasCurrent != nil && st.ReplicasTotal != nil && *st.ReplicasCurrent < *st.ReplicasTotal {
		d.Details = append(d.Details, fmt.Sprintf("%d of %d replicas current", *st.ReplicasCurrent, *st.ReplicasTotal))
	}
	for _, k := range st.Consumers {
		kind := "ephemeral"
		if k.Durable {
			kind = "durable"
		}
		line := fmt.Sprintf("%s %s (%s): %d pending, %d awaiting ack, last active %s",
			kind, k.Name, strings.Join(k.Filters, ", "), k.Pending, k.AckPending, short(k.LastActive))
		if k.Paused {
			line += ", paused"
		}
		d.Details = append(d.Details, line)
	}
	msgs := c.scalarNote(d, "rows per day", fmt.Sprintf(`max(increase(nats_stream_last_seq{stream_name=%q}[1d]))`, name))
	if msgs != nil {
		d.RowsPerDay = msgs
		if st.Messages > 0 {
			d.BytesPerDay = fptr(*msgs * float64(st.Bytes) / float64(st.Messages))
		}
	}
	if st.MaxBytes <= 0 {
		d.Limit = "no byte limit"
		return nil
	}
	d.Limit = "stream max_bytes"
	d.LimitBytes = ptr(st.MaxBytes)
	used := float64(st.Bytes) / float64(st.MaxBytes)
	d.UsedFraction = &used
	ageH, ageOK := c.ageHours(st.FirstTime)
	switch {
	case used >= 0.98:
		d.AtLimit = true
		d.DaysToLimit = fptr(0)
		if ageOK {
			d.Details = append(d.Details, fmt.Sprintf("at its byte cap: holds %.0f h of %s; the oldest messages are discarded", ageH, configuredAge(st.MaxAgeH)))
		} else {
			d.Details = append(d.Details, "at its byte cap: the oldest messages are discarded")
		}
	case d.BytesPerDay != nil && *d.BytesPerDay > 0:
		// A max age of 0 is no age limit: only the byte cap binds.
		if st.MaxAgeH > 0 {
			if steady := *d.BytesPerDay * st.MaxAgeH / 24; steady < float64(st.MaxBytes) {
				d.Details = append(d.Details, fmt.Sprintf("at the current rate it settles near %s, %.0f%% of its cap, when max age binds", human(int64(steady)), 100*steady/float64(st.MaxBytes)))
				break
			}
		}
		d.DaysToLimit = fptr(float64(st.MaxBytes-st.Bytes) / *d.BytesPerDay)
	}
	return nil
}

func maxAgeText(h float64) string {
	if h <= 0 {
		return "unlimited"
	}
	return fmt.Sprintf("%.0f h", h)
}

func configuredAge(h float64) string {
	if h <= 0 {
		return "unlimited max age"
	}
	return fmt.Sprintf("the configured %.0f h", h)
}

// ageHours is the age of an RFC 3339 timestamp; ok is false when it does
// not parse.
func (c *Collector) ageHours(ts string) (float64, bool) {
	t, err := time.Parse(time.RFC3339Nano, ts)
	if err != nil {
		return 0, false
	}
	return c.Now().Sub(t).Hours(), true
}

// scalarNote reads one VictoriaMetrics value for a dataset. On an error or no
// sample it adds "<what>: not read" to the dataset and returns nil.
func (c *Collector) scalarNote(d *Dataset, what, q string) *float64 {
	v, err := c.vmScalar(q)
	if err != nil || v == nil {
		d.Details = append(d.Details, what+": not read")
		return nil
	}
	return v
}

// ---- database

func (c *Collector) collectCatalog() error {
	rows, err := c.psql(`
with ht as (select format('%I.%I', hypertable_schema, hypertable_name)::regclass as oid from timescaledb_information.hypertables),
ca as (select view_schema, view_name, format('%I.%I', materialization_hypertable_schema, materialization_hypertable_name)::regclass as mat
       from timescaledb_information.continuous_aggregates)
select n.nspname || '.' || c.relname,
       case when c.oid in (select oid from ht) then 'hypertable'
            when ca.mat is not null then 'cagg'
            when c.relkind = 'v' then 'view'
            when c.relkind = 'm' then 'matview'
            when c.relkind = 'f' then 'foreign'
            else 'table' end,
       case when c.oid in (select oid from ht) then public.hypertable_size(c.oid::regclass)
            when ca.mat is not null then public.hypertable_size(ca.mat)
            else pg_total_relation_size(c.oid) end,
       case when c.oid in (select oid from ht) then public.approximate_row_count(c.oid::regclass)
            when c.relkind in ('r', 'p') then c.reltuples::bigint end,
       c.relrowsecurity
from pg_class c
join pg_namespace n on n.oid = c.relnamespace
left join ca on ca.view_schema = n.nspname and ca.view_name = c.relname
where c.relkind in ('r', 'v', 'm', 'p', 'f')
  and n.nspname not in ('information_schema', 'timescaledb_information', 'timescaledb_experimental')
  and n.nspname !~ '^(pg_|_timescaledb_)'
order by 1`)
	if err != nil {
		return err
	}
	for _, r := range rows {
		if len(r) != 5 {
			return fmt.Errorf("catalog row with %d fields, want 5", len(r))
		}
		bytes, err := atoi(r[2])
		if err != nil {
			return fmt.Errorf("catalog row for %s: size: %w", c.safe(r[0]), err)
		}
		rel := Relation{Name: r[0], Kind: fixedWord(r[1], "hypertable", "table", "cagg", "view", "matview"), Bytes: bytes, RowSecurity: r[4] == "t"}
		if r[3] != "" {
			n, err := atoi(r[3])
			if err != nil {
				return fmt.Errorf("catalog row for %s: row count: %w", c.safe(r[0]), err)
			}
			if n < 0 {
				// reltuples is -1 on a table that was never analyzed: unknown, not 0.
				rel.RowsBasis = "not analyzed"
			} else {
				rel.Rows, rel.RowsBasis = ptr(n), "estimate"
			}
		}
		c.m.Relations = append(c.m.Relations, rel)
	}

	rows, err = c.psql(`
select j.job_id, j.proc_name, coalesce(j.hypertable_schema || '.' || j.hypertable_name, ''), j.schedule_interval::text,
       coalesce(j.config::text, ''), coalesce(to_char(s.last_successful_finish at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'), ''),
       coalesce(s.last_run_status, ''), coalesce(s.total_failures, 0), j.proc_schema,
       j.scheduled, coalesce(s.next_start = 'infinity'::timestamptz, false)
from timescaledb_information.jobs j left join timescaledb_information.job_stats s using (job_id)
order by 1`)
	if err != nil {
		return err
	}
	for _, r := range rows {
		if len(r) != 11 {
			return fmt.Errorf("job row with %d fields, want 11", len(r))
		}
		cfg := ""
		if builtinPolicy[r[1]] && r[8] == "_timescaledb_functions" {
			// A custom job's config is free-form and could hold anything;
			// only TimescaleDB's own policies keep theirs.
			cfg = policySettings(r[4])
		}
		id, err := atoi(r[0])
		if err != nil {
			return fmt.Errorf("job row: id: %w", err)
		}
		failures, err := atoi(r[7])
		if err != nil {
			return fmt.Errorf("job %d: total failures: %w", id, err)
		}
		c.m.Jobs = append(c.m.Jobs, Job{ID: int(id), Proc: jobProc(r[1]), Hypertable: r[2], Schedule: intervalText(r[3]),
			Config: cfg, LastSuccess: readableTime(r[5]), LastStatus: fixedWord(r[6], "", "Success", "Failed", "Started", "Scheduled"),
			TotalFailures: failures, Paused: paused(r[9], r[10])})
	}

	c.matByCA = map[string]string{}
	rows, err = c.psql(`select view_schema || '.' || view_name, materialization_hypertable_schema || '.' || materialization_hypertable_name from timescaledb_information.continuous_aggregates`)
	if err != nil {
		return err
	}
	for _, r := range rows {
		if len(r) != 2 {
			return fmt.Errorf("continuous aggregate row with %d fields, want 2", len(r))
		}
		c.matByCA[r[0]] = r[1]
	}

	c.compr = map[string]compression{}
	rows, err = c.psql(`
select format('%s.%s', h.hypertable_schema, h.hypertable_name), coalesce(s.total_chunks, 0), coalesce(s.number_compressed_chunks, 0),
       coalesce(s.before_compression_total_bytes, 0), coalesce(s.after_compression_total_bytes, 0)
from timescaledb_information.hypertables h,
     lateral public.hypertable_compression_stats(format('%I.%I', h.hypertable_schema, h.hypertable_name)::regclass) s`)
	if err != nil {
		return err
	}
	for _, r := range rows {
		if len(r) != 5 {
			return fmt.Errorf("compression row with %d fields, want 5", len(r))
		}
		var n [4]int64
		for i := range n {
			v, err := atoi(r[i+1])
			if err != nil {
				return fmt.Errorf("compression row: field %d: %w", i+2, err)
			}
			n[i] = v
		}
		c.compr[r[0]] = compression{n[0], n[1], n[2], n[3]}
	}
	return nil
}

func (c *Collector) relation(name string) *Relation {
	for i := range c.m.Relations {
		if c.m.Relations[i].Name == name {
			return &c.m.Relations[i]
		}
	}
	return nil
}

func quoteIdent(s string) string {
	parts := strings.Split(s, ".")
	for i, p := range parts {
		parts[i] = `"` + strings.ReplaceAll(p, `"`, `""`) + `"`
	}
	return strings.Join(parts, ".")
}

// psqlScan runs a query that reads an application-owned table's rows. In
// the same transaction it first takes the ACCESS SHARE lock a SELECT takes
// anyway (so the relation cannot be swapped before the scan), then checks
// that it is a plain table without row-level security and, when given, that
// the time column has a built-in date or time type; otherwise the statement
// fails before any row is read.
func (c *Collector) psqlScan(target, timeCol, sql string) ([][]string, error) {
	lit := strings.ReplaceAll(quoteIdent(target), "'", "''")
	cond := fmt.Sprintf("c.oid = '%s'::regclass and c.relkind in ('r', 'p') and not c.relrowsecurity and not exists (select 1 from pg_catalog.pg_partition_tree(c.oid) t join pg_catalog.pg_class f on f.oid = t.relid where f.relkind = 'f')", lit)
	from := "pg_class c"
	if timeCol != "" {
		from += " join pg_attribute a on a.attrelid = c.oid"
		cond += fmt.Sprintf(" and a.attname = '%s' and not a.attisdropped and a.atttypid in ('timestamptz'::regtype, 'timestamp'::regtype, 'date'::regtype)",
			strings.ReplaceAll(timeCol, "'", "''"))
	}
	guard := fmt.Sprintf("lock table %s in access share mode; select case when exists (select 1 from %s where %s) then 1 "+
		"else (select 'guard: %s is not a plain table with a built-in time column'::text)::int4 end; ",
		quoteIdent(target), from, cond, strings.ReplaceAll(target, "'", "''"))
	rows, err := c.psql(guard + sql)
	if err != nil {
		return nil, err
	}
	if len(rows) == 0 || len(rows[0]) != 1 || rows[0][0] != "1" {
		return nil, fmt.Errorf("%s: guard row missing", target)
	}
	return rows[1:], nil
}

func (c *Collector) relationDataset(d *Dataset, ms contract.Measure) error {
	rel := c.relation(ms.Target)
	if rel == nil {
		return fmt.Errorf("%s not in the database catalog", ms.Target)
	}
	if rel.Kind != "table" && rel.Kind != "hypertable" {
		// Only plain tables and hypertables are selected from: a view's
		// query, or a policy on a row-secured table, could call code an
		// application role wrote, and the exec'd session is a superuser's.
		return fmt.Errorf("%s is a %s in the catalog, not a table: not selected from", ms.Target, rel.Kind)
	}
	d.Bytes, d.Rows = ptr(rel.Bytes), rel.Rows
	d.Limit = "database volume (shared)"
	if rel.RowSecurity {
		// The read-only role cannot bypass row-level security: a count
		// would be a false zero.
		d.Rows = nil
		d.Details = append(d.Details, "row-level security: rows and times not visible to the collector's read-only role")
		return nil
	}
	if rel.Bytes < 64<<20 {
		// Statistics are unreliable on a table never analyzed; small ones are counted.
		rows, err := c.psqlScan(ms.Target, "", "select count(*) from "+quoteIdent(ms.Target))
		if err != nil {
			return err
		}
		if len(rows) != 1 || len(rows[0]) != 1 {
			return fmt.Errorf("%s: row count query returned an unexpected shape", ms.Target)
		}
		n, err := atoi(rows[0][0])
		if err != nil {
			return fmt.Errorf("%s: row count: %w", ms.Target, err)
		}
		d.Rows = ptr(n)
	} else if rel.RowsBasis == "not analyzed" {
		d.Rows = nil
		d.Details = append(d.Details, "row count: not analyzed")
	} else if d.Rows == nil {
		d.Details = append(d.Details, "row count: not read")
	} else {
		d.Details = append(d.Details, "rows: estimate")
	}
	if cs, ok := c.compr[ms.Target]; ok {
		switch {
		case cs.compressed > 0 && cs.chunks > 0:
			s := fmt.Sprintf("%d of %d chunks compressed", cs.compressed, cs.chunks)
			if cs.after > 0 {
				s += fmt.Sprintf(", %s to %s (%.1fx)", human(cs.before), human(cs.after), float64(cs.before)/float64(cs.after))
			}
			d.Compression = s
		default:
			// The stats function returns a row only when compression is on.
			d.Compression = "enabled, no chunks compressed yet"
		}
	} else if rel.Kind == "hypertable" {
		d.Compression = "not enabled"
	}
	for _, j := range c.m.Jobs {
		if j.Hypertable == ms.Target {
			d.Jobs = append(d.Jobs, jobText(j))
		}
	}
	if ms.TimeColumn == "" {
		return nil
	}
	t, col := quoteIdent(ms.Target), quoteIdent(ms.TimeColumn)
	rows, err := c.psqlScan(ms.Target, ms.TimeColumn, fmt.Sprintf(`select (select count(*) from %s where %s > now() - interval '7 days'),
  (select to_char(min(%s) at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"') from %s),
  (select to_char(max(%s) at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"') from %s)`, t, col, col, t, col, t))
	if err != nil {
		return err
	}
	if len(rows) != 1 || len(rows[0]) != 3 {
		return fmt.Errorf("%s: time-range query returned an unexpected shape", ms.Target)
	}
	last7, err := atoi(rows[0][0])
	if err != nil {
		return fmt.Errorf("%s: rows in 7 days: %w", ms.Target, err)
	}
	perDay := float64(last7) / 7
	d.RowsPerDay = &perDay
	d.Oldest, d.Newest = readableTime(rows[0][1]), readableTime(rows[0][2])
	if d.Rows != nil && *d.Rows > 0 {
		d.BytesPerDay = fptr(perDay * float64(rel.Bytes) / float64(*d.Rows))
	}
	if t, err := time.Parse(time.RFC3339, d.Newest); err == nil && t.After(c.Now().Add(time.Hour)) {
		d.Details = append(d.Details, "newest "+ms.TimeColumn+" is in the future")
	}
	return nil
}

func (c *Collector) caggDataset(d *Dataset, ms contract.Measure) error {
	rel := c.relation(ms.Target)
	if rel == nil {
		return fmt.Errorf("%s not in the database catalog", ms.Target)
	}
	d.Bytes = ptr(rel.Bytes)
	d.Limit = "database volume (shared)"
	mat := c.matByCA[ms.Target]
	if mat == "" {
		return fmt.Errorf("%s: no materialization hypertable found for the continuous aggregate", ms.Target)
	}
	for _, j := range c.m.Jobs {
		if j.Hypertable == mat {
			d.Jobs = append(d.Jobs, jobText(j))
		}
	}
	return nil
}

// policySettings keeps only the named policy settings, and only when each is
// a plain string or number: a job's config is caller-supplied JSON.
func policySettings(raw string) string {
	var in map[string]any
	if json.Unmarshal([]byte(raw), &in) != nil {
		return ""
	}
	out := map[string]any{}
	for _, k := range []string{"drop_after", "compress_after", "compress_created_before", "start_offset", "end_offset", "max_runtime"} {
		switch v := in[k].(type) {
		case string:
			// A policy setting is a PostgreSQL interval: anything else
			// in this field is not written.
			if len(v) <= 40 && reInterval.MatchString(v) {
				out[k] = v
			}
		case float64:
			out[k] = v
		}
	}
	if len(out) == 0 {
		return ""
	}
	b, _ := json.Marshal(out)
	return string(b)
}

// jobProc is a TimescaleDB procedure name, else "(unrecognised)": a custom
// job's procedure is the application's own name.
func jobProc(s string) string {
	if procSet()[s] || reDBName.MatchString(s) {
		return s
	}
	return unrecognised
}

var builtinPolicy = map[string]bool{"policy_retention": true, "policy_compression": true,
	"policy_refresh_continuous_aggregate": true, "policy_job_stat_history_retention": true}

func paused(scheduled, never string) string {
	switch {
	case scheduled != "t":
		return "not scheduled"
	case never == "t":
		return "next start infinity"
	}
	return ""
}

func jobText(j Job) string {
	s := fmt.Sprintf("%s every %s", j.Proc, j.Schedule)
	if j.Paused != "" {
		s = "PAUSED (" + j.Paused + ") " + s
	}
	if j.Config != "" && j.Proc != "policy_refresh_continuous_aggregate" {
		s += " " + j.Config
	}
	s += fmt.Sprintf(": last success %s, %d failures", orDash(j.LastSuccess), j.TotalFailures)
	if j.LastStatus != "" && j.LastStatus != "Success" {
		// The status is free text from the database; only TimescaleDB's own
		// words are written.
		switch j.LastStatus {
		case "Failed", "Started", "Scheduled":
			s += ", last run " + j.LastStatus
		default:
			s += ", last run status unrecognised"
		}
	}
	return s
}

func (c *Collector) collectDatabase() {
	vol := c.Cfg.DBNamespace + "/" + c.dbPod
	sz, err := c.vmScalar(fmt.Sprintf(`max(cnpg_pg_database_size_bytes{datname=%q,namespace=%q})`, c.Cfg.DBName, c.Cfg.DBNamespace))
	if err != nil {
		c.warn("database size: query failed")
	}
	if err != nil || sz == nil {
		// Not read is said, never a zero size.
		c.m.Database = &Database{Name: c.Cfg.DBName, Volume: vol, NotRead: true}
		return
	}
	db := &Database{Name: c.Cfg.DBName, Bytes: int64(*sz), Volume: vol}
	old, err := c.vmScalar(fmt.Sprintf(`max(cnpg_pg_database_size_bytes{datname=%q,namespace=%q} offset 7d)`, c.Cfg.DBName, c.Cfg.DBNamespace))
	if err != nil {
		c.warn("database growth: query failed")
	}
	if old != nil {
		db.Growth7d = ptr(int64(*sz - *old))
	}
	if v := c.vols[db.Volume]; v != nil {
		db.DaysToFull = v.DaysToFull
	}
	c.m.Database = db
}

// ---- volumes and nodes

func (c *Collector) collectVolumes(owners map[string]string) error {
	var pvcs struct {
		Items []struct {
			Metadata struct {
				Namespace, Name   string
				CreationTimestamp string `json:"creationTimestamp"`
			}
			Spec struct {
				StorageClassName string `json:"storageClassName"`
			}
			Status struct {
				Capacity map[string]string
				Phase    string
			}
		}
	}
	if err := c.getJSON(&pvcs, "get", "pvc", "-A"); err != nil {
		return err
	}
	lh := c.longhornVolumes()
	key := func(s sample) string { return s.Labels["namespace"] + "/" + s.Labels["persistentvolumeclaim"] }
	byKey := func(q string) map[string]float64 {
		s, err := c.vmQuery(q)
		if err != nil {
			c.warn("%s: %v", q, err)
			return nil
		}
		m := map[string]float64{}
		for _, x := range s {
			m[key(x)] = x.Value
		}
		return m
	}
	const u = `max by (namespace, persistentvolumeclaim) (kubelet_volume_stats_used_bytes{job="kubelet"}%s)`
	now, d7, d30 := byKey(fmt.Sprintf(u, "")), byKey(fmt.Sprintf(u, " offset 7d")), byKey(fmt.Sprintf(u, " offset 30d"))

	c.vols = map[string]*Volume{}
	for _, p := range pvcs.Items {
		k := p.Metadata.Namespace + "/" + p.Metadata.Name
		v := &Volume{Namespace: p.Metadata.Namespace, Name: p.Metadata.Name, StorageClass: p.Spec.StorageClassName,
			Created: readableTime(p.Metadata.CreationTimestamp), Owner: owners[k]}
		if n, ok := quantity(p.Status.Capacity["storage"]); ok {
			v.Capacity = n
		} else {
			v.CapacityUnknown = true
			v.Note = "capacity: unreadable"
		}
		_, hasUsed := now[k]
		if v.StorageClass == "local-path" {
			// A local-path volume is a host directory: the kubelet reports
			// the node's whole filesystem for it, not the volume.
			hasUsed = false
			v.Note = joinNote(v.Note, "local-path: the kubelet reports the node filesystem, so used is not measured")
		}
		if x := now[k]; hasUsed {
			v.Used = ptr(int64(x))
			if y, ok := d7[k]; ok {
				v.Growth7d = ptr(int64(x - y))
			}
			if y, ok := d30[k]; ok {
				v.Growth30d = ptr(int64(x - y))
			}
			if v.Growth7d != nil && *v.Growth7d > 0 && v.Capacity > 0 && !v.CapacityUnknown {
				v.DaysToFull = fptr(float64(v.Capacity-*v.Used) / (float64(*v.Growth7d) / 7))
				if h, ok := c.ageHours(v.Created); ok && h/24 < 30 {
					v.Note = joinNote(v.Note, fmt.Sprintf("created %.0f days ago: a store with an age-based retention may still be filling, so the projection is an upper bound on risk", h/24))
				}
			}
		}
		if v.Used == nil || v.Growth7d == nil {
			v.Note = joinNote(v.Note, "days to full: unknown (no usage data)")
		}
		if l, ok := lh[k]; ok {
			v.LonghornBytes, v.Replicas = l.actual, l.replicas
			v.HealthyReplicas, v.Robustness, v.State = l.healthy, l.robustness, l.state
		}
		if p := p.Status.Phase; p != "Bound" {
			switch p {
			case "Pending", "Lost":
			default:
				p = "unknown"
			}
			v.Note = joinNote(v.Note, "PVC phase "+p)
		}
		c.m.Volumes = append(c.m.Volumes, *v)
		c.vols[k] = &c.m.Volumes[len(c.m.Volumes)-1]
	}
	sort.Slice(c.m.Volumes, func(i, j int) bool {
		a, b := c.m.Volumes[i], c.m.Volumes[j]
		return a.Namespace+"/"+a.Name < b.Namespace+"/"+b.Name
	})
	c.vols = map[string]*Volume{}
	for i := range c.m.Volumes {
		v := &c.m.Volumes[i]
		c.vols[v.Namespace+"/"+v.Name] = v
	}
	return nil
}

// pvcOwners lists the pods once: it returns each claim's owner and sets the
// workload allowlist. A failed list is an error, never an empty map.
func (c *Collector) pvcOwners() (map[string]string, error) {
	var pods struct {
		Items []struct {
			Metadata struct {
				Namespace, Name string
				OwnerReferences []struct{ Kind, Name string } `json:"ownerReferences"`
			}
			Status struct{ Phase string }
			Spec   struct {
				Containers     []struct{ Name string }
				InitContainers []struct{ Name string } `json:"initContainers"`
				Volumes        []struct {
					PersistentVolumeClaim *struct {
						ClaimName string `json:"claimName"`
					} `json:"persistentVolumeClaim"`
				}
			}
		}
	}
	out := map[string]string{}
	if err := c.getJSON(&pods, "get", "pods", "-A"); err != nil {
		return nil, err
	}
	c.workloads = map[string]bool{}
	for _, p := range pods.Items {
		if p.Status.Phase != "Running" && p.Status.Phase != "Pending" {
			continue // Succeeded and Failed pods hold no volume and run nothing
		}
		for _, k := range append(p.Spec.Containers, p.Spec.InitContainers...) {
			if dnsName(p.Metadata.Namespace) && dnsName(k.Name) {
				c.workloads[p.Metadata.Namespace+"/"+k.Name] = true
			}
		}
		owner := "Pod/" + p.Metadata.Name
		if len(p.Metadata.OwnerReferences) > 0 {
			o := p.Metadata.OwnerReferences[0]
			owner = o.Kind + "/" + o.Name
			if o.Kind == "ReplicaSet" {
				if i := strings.LastIndex(o.Name, "-"); i > 0 {
					owner = "Deployment/" + o.Name[:i]
				}
			}
		}
		for _, v := range p.Spec.Volumes {
			if v.PersistentVolumeClaim != nil {
				out[p.Metadata.Namespace+"/"+v.PersistentVolumeClaim.ClaimName] = owner
			}
		}
	}
	return out, nil
}

type lhVol struct {
	actual     *int64
	replicas   *int
	healthy    *int
	robustness string
	state      string
	attached   bool
}

// joinNote appends a second note to a first.
func joinNote(a, b string) string {
	if a == "" {
		return b
	}
	return a + "; " + b
}

// enum returns s if it is one of the fixed words, else "unknown": a value
// read from the cluster is written only when it is a known enum member.
func enum(s string, words ...string) string {
	for _, w := range words {
		if s == w {
			return s
		}
	}
	return "unknown"
}

func (c *Collector) longhornVolumes() map[string]lhVol {
	var vols struct {
		Items []struct {
			Metadata struct{ Name string }
			Spec     struct {
				NumberOfReplicas int `json:"numberOfReplicas"`
			}
			Status struct {
				ActualSize       int64  `json:"actualSize"`
				Robustness       string `json:"robustness"`
				State            string `json:"state"`
				KubernetesStatus struct {
					Namespace string
					PVCName   string `json:"pvcName"`
				} `json:"kubernetesStatus"`
			}
		}
	}
	out := map[string]lhVol{}
	if err := c.getJSON(&vols, "-n", "longhorn-system", "get", "volumes.longhorn.io"); err != nil {
		c.warn("longhorn volumes: %v", err)
		return out
	}
	// One list for every volume's replicas, grouped by the volume they carry.
	var reps struct {
		Items []struct {
			Metadata struct{ Labels map[string]string }
			Spec     struct {
				FailedAt string `json:"failedAt"`
			}
			Status struct {
				CurrentState string `json:"currentState"`
			}
		}
	}
	healthy, haveReps := map[string]int{}, true
	if err := c.getJSON(&reps, "-n", "longhorn-system", "get", "replicas.longhorn.io"); err != nil {
		c.warn("longhorn replicas: %v", err)
		haveReps = false
	}
	for _, r := range reps.Items {
		if r.Status.CurrentState == "running" && r.Spec.FailedAt == "" {
			healthy[r.Metadata.Labels["longhornvolume"]]++
		}
	}
	for _, v := range vols.Items {
		ks := v.Status.KubernetesStatus
		if ks.PVCName == "" {
			continue
		}
		r := v.Spec.NumberOfReplicas
		lv := lhVol{actual: ptr(v.Status.ActualSize), replicas: &r,
			robustness: enum(v.Status.Robustness, "healthy", "degraded", "faulted"),
			state:      enum(v.Status.State, "attached", "detached", "attaching", "detaching", "creating", "deleting"),
			attached:   v.Status.State == "attached"}
		if haveReps {
			lv.healthy = ptr(healthy[v.Metadata.Name])
		}
		key := ks.Namespace + "/" + ks.PVCName
		if old, dup := out[key]; dup && old.attached && !lv.attached {
			continue // two volumes claim one PVC: the attached one is the live one
		}
		out[key] = lv
	}
	return out
}

func (c *Collector) collectNodes() error {
	var nodes struct {
		Items []struct {
			Metadata struct{ Name string }
			Status   struct {
				Conditions []struct{ Type, Status string }
				Addresses  []struct{ Type, Address string }
				Images     []struct {
					SizeBytes int64 `json:"sizeBytes"`
				}
			}
		}
	}
	if err := c.getJSON(&nodes, "get", "nodes"); err != nil {
		return err
	}
	ipOf := func(inst string) string { h, _, _ := strings.Cut(inst, ":"); return h }
	size := map[string]float64{}
	avail := map[string]float64{}
	if s, err := c.vmQuery(`max by (instance) (node_filesystem_size_bytes{mountpoint="/"})`); err == nil {
		for _, x := range s {
			size[ipOf(x.Labels["instance"])] = x.Value
		}
	}
	if s, err := c.vmQuery(`max by (instance) (node_filesystem_avail_bytes{mountpoint="/"})`); err == nil {
		for _, x := range s {
			avail[ipOf(x.Labels["instance"])] = x.Value
		}
	}
	lcap := c.vmBy(`sum by (node) (longhorn_disk_capacity_bytes)`, "node")
	luse := c.vmBy(`sum by (node) (longhorn_disk_usage_bytes)`, "node")
	for _, n := range nodes.Items {
		nd := Node{Name: n.Metadata.Name, ImageCount: len(n.Status.Images)}
		for _, im := range n.Status.Images {
			nd.ImageBytes += im.SizeBytes
		}
		for _, cd := range n.Status.Conditions {
			if cd.Type != "Ready" {
				continue
			}
			switch cd.Status {
			case "True":
			case "False":
				nd.Note = "not Ready"
			default:
				nd.Note = "Ready condition unknown (node not reporting)"
			}
		}
		for _, a := range n.Status.Addresses {
			if a.Type != "InternalIP" {
				continue
			}
			if v, ok := size[a.Address]; ok {
				nd.RootSize = ptr(int64(v))
			}
			if v, ok := avail[a.Address]; ok {
				nd.RootAvail = ptr(int64(v))
			}
		}
		if nd.RootSize == nil || nd.RootAvail == nil {
			nd.NotRead = append(nd.NotRead, "root filesystem")
		}
		if len(lcap) == 0 || len(luse) == 0 {
			nd.NotRead = append(nd.NotRead, "longhorn disks")
		}
		if v, ok := lcap[n.Metadata.Name]; ok {
			nd.LonghornCap = ptr(int64(v))
		}
		if v, ok := luse[n.Metadata.Name]; ok {
			nd.LonghornUsage = ptr(int64(v))
		}
		c.m.Nodes = append(c.m.Nodes, nd)
	}
	sort.Slice(c.m.Nodes, func(i, j int) bool { return c.m.Nodes[i].Name < c.m.Nodes[j].Name })
	return nil
}

func (c *Collector) pvcDataset(d *Dataset, target string) error {
	missingUsed, missingCap, n := 0, 0, 0
	for _, t := range strings.Split(target, ",") {
		t = strings.TrimSpace(t)
		v := c.vols[t]
		if v == nil {
			return fmt.Errorf("volume %s not found", t)
		}
		c.addVolume(d, v)
		n++
		if v.Used == nil {
			missingUsed++
		}
		if v.CapacityUnknown {
			missingCap++
		}
	}
	if missingUsed > 0 {
		// A partial sum would read as the whole.
		d.Bytes, d.UsedFraction = nil, nil
		d.Details = append(d.Details, fmt.Sprintf("used: not read for %d of %d volumes", missingUsed, n))
	}
	if missingCap > 0 {
		d.LimitBytes, d.UsedFraction = nil, nil
		d.Details = append(d.Details, fmt.Sprintf("capacity: unreadable for %d of %d volumes", missingCap, n))
	}
	return nil
}

func (c *Collector) addVolume(d *Dataset, v *Volume) {
	if v.Used != nil {
		d.Bytes = ptr(deref(d.Bytes) + *v.Used)
	}
	if !v.CapacityUnknown {
		d.LimitBytes = ptr(deref(d.LimitBytes) + v.Capacity)
	}
	d.Limit = "volume capacity"
	if d.Bytes != nil && d.LimitBytes != nil && *d.LimitBytes > 0 {
		f := float64(*d.Bytes) / float64(*d.LimitBytes)
		d.UsedFraction = &f
	}
	if v.DaysToFull != nil && (d.DaysToLimit == nil || *v.DaysToFull < *d.DaysToLimit) {
		d.DaysToLimit = v.DaysToFull
	}
	g := "unknown"
	if v.Growth7d != nil {
		g = human(*v.Growth7d)
	}
	capText := "capacity unreadable"
	if !v.CapacityUnknown {
		capText = human(v.Capacity)
	}
	det := fmt.Sprintf("volume %s/%s: %s used of %s, growth 7 days %s", v.Namespace, v.Name, humanP(v.Used), capText, g)
	if v.Note != "" {
		det += "; " + v.Note
	}
	d.Details = append(d.Details, det)
}

// ---- observability stores

// storeVolume adds the store's volume as its limit, keeping the size the
// store itself reports.
func (c *Collector) storeVolume(d *Dataset, key string) {
	v := c.vols[key]
	if v == nil {
		d.Errors = append(d.Errors, fmt.Sprintf("volume %s not found", key))
		return
	}
	own := d.Bytes
	c.addVolume(d, v)
	d.Bytes = own
	// The store's own size is not added to the volume's: the fraction
	// is the volume's alone.
	d.UsedFraction = nil
	if v.Used != nil && v.Capacity > 0 && !v.CapacityUnknown {
		d.UsedFraction = fptr(float64(*v.Used) / float64(v.Capacity))
	}
}

func (c *Collector) vmDataset(d *Dataset) error {
	sz, err := c.vmScalar(`sum(vm_data_size_bytes{job="vmsingle-vmstack"})`)
	if err != nil {
		return err
	}
	if sz != nil {
		d.Bytes = ptr(int64(*sz))
	} else {
		d.Errors = append(d.Errors, "vm_data_size_bytes: not read")
	}
	d.RowsPerDay = c.scalarNote(d, "rows per day", `sum(increase(vm_rows_added_to_storage_total{job="vmsingle-vmstack"}[1d]))`)
	c.storeVolume(d, "observability/vmsingle-vmstack")
	if v := c.vols["observability/vmsingle-vmstack"]; v != nil && v.Used != nil && v.Capacity > 0 {
		d.UsedFraction = fptr(float64(*v.Used) / float64(v.Capacity))
	}
	if f, err := c.vmQuery(`flag{name="retentionPeriod",job="vmsingle-vmstack"}`); err == nil && len(f) > 0 {
		d.Details = append(d.Details, "retentionPeriod flag "+durationFlag(f[0].Labels["value"]))
	} else {
		d.Details = append(d.Details, "retentionPeriod flag: not read")
	}
	out, err := c.raw(c.Cfg.VMBase + "/api/v1/status/tsdb?topN=10")
	if err != nil {
		return err
	}
	var t struct {
		Status string
		Data   *struct {
			TotalSeries             *int64 `json:"totalSeries"`
			SeriesCountByMetricName []struct {
				Name  string
				Value int64
			} `json:"seriesCountByMetricName"`
		}
	}
	if err := c.decode(out, &t, "tsdb status"); err != nil {
		return err
	}
	if t.Status != "success" || t.Data == nil || t.Data.TotalSeries == nil {
		return fmt.Errorf("tsdb status response: status is not success, or no data object or totalSeries")
	}
	d.Rows = t.Data.TotalSeries
	d.Details = append(d.Details, fmt.Sprintf("%d active series today (rows column)", *t.Data.TotalSeries))
	// Metric names are chosen by exporters: they go to the local log only.
	for i, x := range t.Data.SeriesCountByMetricName {
		if i == 10 {
			break
		}
		if i == 0 {
			d.Details = append(d.Details, fmt.Sprintf("the largest metric name holds %d series (names in the collector's local log only)", x.Value))
		}
		c.logf("tsdb top metric %d: %s %d", i+1, metricName(x.Name), x.Value)
	}
	return nil
}

func (c *Collector) vlDataset(d *Dataset) error {
	if c.workloads == nil {
		return fmt.Errorf("the workload allowlist is not loaded (pod list not read)")
	}
	sz, err := c.vmScalar(`sum(vl_data_size_bytes)`)
	if err != nil {
		return err
	}
	if sz != nil {
		d.Bytes = ptr(int64(*sz))
	} else {
		d.Errors = append(d.Errors, "vl_data_size_bytes: not read")
	}
	d.RowsPerDay = c.scalarNote(d, "rows per day", `sum(increase(vl_rows_ingested_total[1d]))`)
	if b := c.scalarNote(d, "ingest per day", `sum(increase(vl_bytes_ingested_total[1d]))`); b != nil {
		d.Details = append(d.Details, fmt.Sprintf("ingest %s a day before compression", human(int64(*b))))
	}
	if b, err := c.vmScalar(`sum(increase(vl_rows_dropped_total[1d]))`); err != nil {
		d.Details = append(d.Details, "rows dropped: not read")
	} else if b == nil {
		d.Details = append(d.Details, "rows dropped: not exposed")
	} else {
		d.Details = append(d.Details, fmt.Sprintf("%.0f rows dropped in the last day", *b))
	}
	if t := c.scalarNote(d, "oldest", `min(vl_storage_log_min_timestamp_seconds)`); t != nil && *t > 0 {
		d.Oldest = time.Unix(int64(*t), 0).UTC().Format(time.RFC3339)
	}
	if f, err := c.vmQuery(`flag{name="retentionPeriod",job="victoria-logs-victoria-logs-single-server"}`); err == nil && len(f) > 0 {
		d.Details = append(d.Details, "retentionPeriod flag "+durationFlag(f[0].Labels["value"]))
	} else {
		d.Details = append(d.Details, "retentionPeriod flag: not read")
	}
	c.storeVolume(d, "observability/server-volume-victoria-logs-victoria-logs-single-server-0")
	// Grouped by workload, not by the raw stream: a producer can put
	// anything in a stream label, and this text is committed.
	q := `_time:1d | stats by (namespace, container) count() rows | sort by (rows desc) | limit 10`
	out, err := c.raw(c.Cfg.VLBase + "/select/logsql/query?query=" + url.QueryEscape(q))
	if err != nil {
		return err
	}
	var top []string
	other := int64(0)
	body := strings.TrimSpace(string(out))
	parsed, unparsed := 0, 0
	for _, line := range strings.Split(body, "\n") {
		if body == "" {
			break
		}
		var r map[string]string
		if json.Unmarshal([]byte(line), &r) != nil {
			unparsed++
			continue
		}
		n, err := strconv.ParseInt(r["rows"], 10, 64)
		if err != nil {
			unparsed++
			continue
		}
		parsed++
		w := r["namespace"] + "/" + r["container"]
		if !c.workloads[w] {
			other += n // a pair the API server does not list is not written
			continue
		}
		top = append(top, fmt.Sprintf("%s %d", w, n))
	}
	if other > 0 {
		top = append(top, fmt.Sprintf("(not a running workload) %d", other))
	}
	switch {
	case body == "":
		d.Details = append(d.Details, "most lines in the last day by namespace and container: not read (empty response)")
	case parsed == 0:
		return fmt.Errorf("log query: no line of %d could be read", unparsed)
	default:
		d.Details = append(d.Details, "most lines in the last day by namespace and container: "+strings.Join(top, "; "))
	}
	if unparsed > 0 {
		return fmt.Errorf("log query: %d lines could not be read", unparsed)
	}
	return nil
}

func (c *Collector) vtDataset(d *Dataset) error {
	out, err := c.raw(c.Cfg.VTBase + "/metrics")
	if err != nil {
		return err
	}
	bad := 0
	lines := 0
	sum := func(prefix string, filter func(string) bool) (float64, bool) {
		var s float64
		found := false
		for _, line := range strings.Split(string(out), "\n") {
			if !strings.HasPrefix(line, prefix) || (filter != nil && !filter(line)) {
				continue
			}
			f := strings.Fields(line)
			if v, err := strconv.ParseFloat(f[len(f)-1], 64); err == nil {
				s += v
				found = true
			} else {
				bad++
			}
		}
		return s, found
	}
	for _, line := range strings.Split(string(out), "\n") {
		if rest, ok := strings.CutPrefix(line, "process_start_time_seconds"); ok && (rest == "" || rest[0] == ' ' || rest[0] == '{') {
			lines++
		}
	}
	if lines != 1 {
		return fmt.Errorf("metrics: want one process_start_time_seconds line, found %d", lines)
	}
	if v, ok := sum("vt_data_size_bytes", nil); ok {
		d.Bytes = ptr(int64(v))
	} else {
		d.Errors = append(d.Errors, "vt_data_size_bytes: not read")
	}
	start, okStart := sum("process_start_time_seconds", nil)
	if !okStart {
		return fmt.Errorf("metrics: process_start_time_seconds has no readable value")
	}
	upDays := c.Now().Sub(time.Unix(int64(start), 0)).Hours() / 24
	otlp := func(l string) bool { return strings.Contains(l, "opentelemetry") }
	if upDays > 0 {
		if v, ok := sum("vt_rows_ingested_total", otlp); ok {
			d.RowsPerDay = fptr(v / upDays)
		} else {
			d.Details = append(d.Details, "rows per day: not read")
		}
		if v, ok := sum("vt_bytes_ingested_total", otlp); ok {
			d.Details = append(d.Details, fmt.Sprintf("ingest %s a day before compression", human(int64(v/upDays))))
		} else {
			d.Details = append(d.Details, "ingest per day: not read")
		}
		d.Details = append(d.Details, fmt.Sprintf("not scraped by VictoriaMetrics: rates are means over the %.1f days since the process started", upDays))
	} else {
		d.Details = append(d.Details, "rows per day: not read (process start time is not in the past)")
	}
	if v, ok := sum("vt_rows_dropped_total", nil); ok {
		d.Details = append(d.Details, fmt.Sprintf("%.0f rows dropped since start", v))
	} else {
		d.Details = append(d.Details, "rows dropped: not exposed")
	}
	if bad > 0 {
		d.Errors = append(d.Errors, fmt.Sprintf("metrics: %d lines with an unreadable value", bad))
	}
	c.storeVolume(d, "observability/server-volume-victoria-traces-vt-single-server-0")
	// The store's own caps bind before the volume's: report against them.
	flags := map[string]string{}
	for _, line := range strings.Split(string(out), "\n") {
		if m := flagLine.FindStringSubmatch(line); m != nil {
			flags[m[1]] = m[2]
		}
	}
	if v, ok := flags["retentionPeriod"]; ok {
		d.Details = append(d.Details, "retentionPeriod flag "+durationFlag(v))
	} else {
		d.Details = append(d.Details, "retentionPeriod flag: not read")
	}
	capB, ok := quantity(strings.TrimSuffix(flags["retention.maxDiskSpaceUsageBytes"], "B"))
	switch {
	case !ok:
		d.Details = append(d.Details, "retention.maxDiskSpaceUsageBytes flag: not read")
	case capB == 0:
		d.Details = append(d.Details, "retention.maxDiskSpaceUsageBytes flag: not set")
	default:
		d.Limit = "the store's disk cap (-retention.maxDiskSpaceUsageBytes)"
		d.LimitBytes = ptr(capB)
		d.UsedFraction = nil
		if d.Bytes != nil {
			d.UsedFraction = fptr(float64(*d.Bytes) / float64(capB))
		}
		// The volume's growth does not project the store's own size.
		d.DaysToLimit = nil
		d.Details = append(d.Details, "days to the disk cap: not projected (the store's own growth is not measured)")
	}
	return nil
}

// flagLine reads a VictoriaMetrics-family flag metric from /metrics text.
var flagLine = regexp.MustCompile(`^flag\{name="([A-Za-z.]+)", value="([^"]*)"`)

// durationFlag passes a retention duration flag only in its documented
// shape: a number with an optional unit.
func durationFlag(v string) string {
	if regexp.MustCompile(`^[0-9]+(\.[0-9]+)?[hdwy]?$`).MatchString(v) {
		return v
	}
	return "(unrecognised value)"
}

// ---- backups

func (c *Collector) cnpgDataset(d *Dataset, target string) error {
	ns, cluster, _ := strings.Cut(target, "/")
	var bs struct {
		Items []struct {
			Spec struct {
				Cluster struct{ Name string }
			}
			Status struct {
				Phase     string
				StoppedAt string `json:"stoppedAt"`
			}
		}
	}
	if err := c.getJSON(&bs, "-n", ns, "get", "backups.postgresql.cnpg.io"); err != nil {
		return err
	}
	n, failed := 0, 0
	unread := false
	for _, b := range bs.Items {
		if b.Spec.Cluster.Name != cluster {
			continue
		}
		n++
		if b.Status.Phase == "completed" {
			if t := readableTime(b.Status.StoppedAt); t == unreadable {
				unread = true
			} else if t > d.LastSuccess {
				d.LastSuccess = t
			}
		} else if b.Status.Phase == "failed" {
			failed++
		}
	}
	d.Rows = ptr(int64(n))
	if unread {
		d.Errors = append(d.Errors, "a completed backup has an unreadable time")
	}
	d.Details = append(d.Details, fmt.Sprintf("%d Backup objects, %d failed", n, failed))
	if d.LastSuccess == "" {
		d.Details = append(d.Details, "last success: never")
	}
	var cl struct {
		Status struct {
			FirstRecoverabilityPoint string `json:"firstRecoverabilityPoint"`
			LastSuccessfulBackup     string `json:"lastSuccessfulBackup"`
			LastFailedBackup         string `json:"lastFailedBackup"`
			Conditions               []struct{ Type, Status string }
		}
	}
	if err := c.getJSON(&cl, "-n", ns, "get", "clusters.postgresql.cnpg.io", cluster); err != nil {
		return err
	}
	d.Oldest = readableTime(cl.Status.FirstRecoverabilityPoint)
	if cl.Status.LastFailedBackup != "" {
		d.Details = append(d.Details, "last failed backup "+readableTime(cl.Status.LastFailedBackup))
	}
	archiving := false
	for _, cd := range cl.Status.Conditions {
		if cd.Type == "ContinuousArchiving" && cd.Status == "True" {
			archiving = true
		}
	}
	if !archiving {
		d.Details = append(d.Details, "continuous archiving: not working (point-in-time recovery unavailable)")
	}
	var sbs struct {
		Items []struct {
			Spec struct {
				Cluster struct{ Name string }
				Suspend bool
			}
		}
	}
	if err := c.getJSON(&sbs, "-n", ns, "get", "scheduledbackups.postgresql.cnpg.io"); err != nil {
		c.warn("scheduled backups: %v", err)
		return nil
	}
	for _, sb := range sbs.Items {
		if sb.Spec.Cluster.Name == cluster && sb.Spec.Suspend {
			d.Details = append(d.Details, "a scheduled backup is suspended")
			break
		}
	}
	return nil
}

func (c *Collector) cronjobDataset(d *Dataset, target string) error {
	ns, name, _ := strings.Cut(target, "/")
	var cj struct {
		Spec struct {
			Schedule string
			Suspend  bool
		}
		Status struct {
			LastScheduleTime   string `json:"lastScheduleTime"`
			LastSuccessfulTime string `json:"lastSuccessfulTime"`
		}
	}
	if err := c.getJSON(&cj, "-n", ns, "get", "cronjob", name); err != nil {
		return err
	}
	d.LastSuccess = readableTime(cj.Status.LastSuccessfulTime)
	if d.LastSuccess == unreadable {
		d.LastSuccess = ""
		d.Errors = append(d.Errors, "the last successful time is unreadable")
	} else if d.LastSuccess == "" {
		d.Details = append(d.Details, "last success: never")
	}
	s := fmt.Sprintf("schedule %q, last scheduled %s", cronText(cj.Spec.Schedule), orDash(readableTime(cj.Status.LastScheduleTime)))
	if cj.Spec.Suspend {
		s += ", SUSPENDED"
	}
	d.Details = append(d.Details, s)
	var jobs struct {
		Items []struct {
			Metadata struct {
				CreationTimestamp string                        `json:"creationTimestamp"`
				OwnerReferences   []struct{ Kind, Name string } `json:"ownerReferences"`
			}
			Status struct {
				Active     int
				Conditions []struct{ Type, Status string }
			}
		}
	}
	if err := c.getJSON(&jobs, "-n", ns, "get", "jobs"); err != nil {
		c.warn("jobs in %s: %v", ns, err)
		return nil
	}
	newest := -1
	for i, j := range jobs.Items {
		owned := false
		for _, o := range j.Metadata.OwnerReferences {
			if o.Kind == "CronJob" && o.Name == name {
				owned = true
			}
		}
		if owned && (newest < 0 || j.Metadata.CreationTimestamp > jobs.Items[newest].Metadata.CreationTimestamp) {
			newest = i
		}
	}
	if newest >= 0 {
		j := jobs.Items[newest]
		for _, cd := range j.Status.Conditions {
			if cd.Type == "Failed" && cd.Status == "True" {
				d.Details = append(d.Details, "latest run failed")
				return nil
			}
		}
		if j.Status.Active > 0 {
			d.Details = append(d.Details, "latest run in progress")
		}
	}
	return nil
}

// cronText is a cron expression in its documented shape, else "(unrecognised)".
func cronText(s string) string {
	if len(s) > 100 || !reCron.MatchString(s) {
		return unrecognised
	}
	return s
}

func (c *Collector) etcdDataset(d *Dataset) error {
	var fs struct {
		Items []struct {
			Spec struct {
				Location string
				NodeName string `json:"nodeName"`
			}
			Status struct {
				Size         string
				CreationTime string `json:"creationTime"`
				ReadyToUse   *bool  `json:"readyToUse"`
			}
		}
	}
	if err := c.getJSON(&fs, "get", "etcdsnapshotfiles.k3s.cattle.io"); err != nil {
		return err
	}
	type agg struct {
		n     int
		bytes int64
	}
	by := map[string]*agg{}
	var total, ready int64
	notReady, badSize, badTime := 0, 0, 0
	for _, f := range fs.Items {
		if f.Status.ReadyToUse == nil || !*f.Status.ReadyToUse {
			notReady++ // a failed or unfinished snapshot is no recovery point
			continue
		}
		ready++
		kind := "local"
		if strings.HasPrefix(f.Spec.Location, "s3://") {
			kind = "s3"
		}
		if by[kind] == nil {
			by[kind] = &agg{}
		}
		sz, ok := quantity(f.Status.Size)
		by[kind].n++
		if !ok {
			badSize++
		}
		by[kind].bytes += sz
		total += sz
		if t := readableTime(f.Status.CreationTime); t == unreadable {
			badTime++
		} else if t > d.LastSuccess {
			d.LastSuccess = t
		}
	}
	d.Rows, d.Bytes = ptr(ready), ptr(total)
	if badTime > 0 {
		d.Errors = append(d.Errors, fmt.Sprintf("time: unreadable for %d of %d snapshots", badTime, ready))
	}
	if badSize > 0 {
		d.Bytes = nil
		d.Details = append(d.Details, fmt.Sprintf("size: unreadable for %d of %d snapshots", badSize, ready))
	}
	if d.LastSuccess == "" {
		d.Details = append(d.Details, "last success: never")
	}
	for _, k := range []string{"local", "s3"} {
		if a := by[k]; a != nil {
			if badSize > 0 {
				d.Details = append(d.Details, fmt.Sprintf("%s: %d ready snapshots", k, a.n))
				continue
			}
			d.Details = append(d.Details, fmt.Sprintf("%s: %d ready snapshots, %s", k, a.n, human(a.bytes)))
		}
	}
	if notReady > 0 {
		d.Details = append(d.Details, fmt.Sprintf("%d snapshot records not ready to use (failed or unfinished), not counted", notReady))
	}
	return nil
}

// ---- small helpers

func ptr[T any](v T) *T       { return &v }
func fptr(v float64) *float64 { return &v }
func deref(p *int64) int64 {
	if p == nil {
		return 0
	}
	return *p
}

// atoi parses a whole number from a query result; an empty or malformed
// value is an error, never 0.
func atoi(s string) (int64, error) {
	n, err := strconv.ParseInt(strings.TrimSpace(s), 10, 64)
	if err != nil {
		return 0, fmt.Errorf("not a whole number")
	}
	return n, nil
}
func orDash(s string) string {
	if s == "" {
		return "-"
	}
	return s
}
func short(ts string) string {
	if len(ts) > 19 {
		return ts[:19] + "Z"
	}
	return orDash(ts)
}

func humanP(p *int64) string {
	if p == nil {
		return "unknown"
	}
	return human(*p)
}

// human formats bytes in binary units.
func human(b int64) string {
	neg := b < 0
	f := math.Abs(float64(b))
	units := []string{"B", "KiB", "MiB", "GiB", "TiB"}
	i := 0
	for f >= 1024 && i < len(units)-1 {
		f /= 1024
		i++
	}
	s := fmt.Sprintf("%.0f %s", f, units[i])
	if f < 10 && i > 0 {
		s = fmt.Sprintf("%.1f %s", f, units[i])
	}
	if neg {
		s = "-" + s
	}
	return s
}

// Human is exported for the report.
func Human(b int64) string { return human(b) }

// quantity parses a Kubernetes quantity: a plain or decimal number with an
// optional k, M, G, T, P, E or Ki, Mi, Gi, Ti, Pi, Ei suffix. ok is false for
// anything else, so a capacity is unknown rather than 0.
func quantity(s string) (int64, bool) {
	s = strings.TrimSpace(s)
	mult := map[string]float64{
		"Ki": 1 << 10, "Mi": 1 << 20, "Gi": 1 << 30, "Ti": 1 << 40, "Pi": 1 << 50, "Ei": 1 << 60,
		"k": 1e3, "M": 1e6, "G": 1e9, "T": 1e12, "P": 1e15, "E": 1e18,
	}
	num, m := s, 1.0
	for _, suf := range []string{"Ki", "Mi", "Gi", "Ti", "Pi", "Ei", "k", "M", "G", "T", "P", "E"} {
		if strings.HasSuffix(s, suf) {
			num, m = strings.TrimSuffix(s, suf), mult[suf]
			break
		}
	}
	v, err := strconv.ParseFloat(num, 64)
	if err != nil || math.IsNaN(v) || math.IsInf(v, 0) || v < 0 || v*m >= math.MaxInt64 {
		return 0, false
	}
	return int64(v * m), true
}

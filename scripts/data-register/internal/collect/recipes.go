package collect

import (
	"fmt"
	"net/url"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/contract"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/snapshot"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/source"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

// A recipe turns one contract's measure into a dataset: the reads it makes
// go through c.src, and every problem of every read it makes is gathered
// for the dataset by Collect, not by the recipe. A new dataset of an
// existing kind needs a contract and no code.
type recipe struct {
	build func(c *Collector, d *snapshot.Dataset, k *contract.Contract)
}

var recipes = map[string]recipe{
	"hypertable":      {(*Collector).table},
	"table":           {(*Collector).table},
	"cagg":            {(*Collector).cagg},
	"view":            {(*Collector).view},
	"nats-stream":     {(*Collector).natsStream},
	"victoriametrics": {(*Collector).victoriaMetrics},
	"victorialogs":    {(*Collector).victoriaLogs},
	"victoriatraces":  {(*Collector).victoriaTraces},
	"pvc":             {(*Collector).pvc},
	"cnpg-backup":     {(*Collector).cnpgBackup},
	"cronjob":         {(*Collector).cronJob},
	"etcd-snapshots":  {(*Collector).etcdSnapshots},
}

// Kinds lists the measure kinds with a recipe.
func Kinds() map[string]bool {
	out := map[string]bool{}
	for k := range recipes {
		out[k] = true
	}
	return out
}

func problem(d *snapshot.Dataset, read string, kind source.ProblemKind) {
	d.Problems = merge(d.Problems, []source.Problem{{Read: read, Kind: kind}})
}

// atCap is the fraction at which a store is at its cap: a stream that
// discards old messages sits just under 100%.
const atCap = 0.98

// limit sets a dataset's limit from its size and the limit alone; the
// projection is separate, so a store already over its cap is at its cap
// whatever its growth.
func limit(kind string, size, max, daysTo value.Value) *snapshot.Limit {
	l := &snapshot.Limit{Kind: value.W("limit", kind), Bytes: max, DaysTo: daysTo}
	l.Used = value.Div(value.Fraction, size, max)
	l.AtCap = value.NA(value.Flag, "")
	if l.Used.Known() {
		l.AtCap = value.Bool(l.Used.F() >= atCap)
		if l.AtCap.True() {
			l.DaysTo = value.Of(value.Days, 0)
		}
	}
	return l
}

// ---- database tables

func (c *Collector) relationFor(d *snapshot.Dataset, ms contract.Measure, kinds ...string) *snapshot.Relation {
	rel := c.s.Relation(ms.Target)
	if rel == nil {
		problem(d, "catalog", source.Missing)
		return nil
	}
	for _, k := range kinds {
		if rel.Kind.Text == k {
			return rel
		}
	}
	// The contract's kind must be the catalog's: a hypertable measured as
	// a view would pass with nothing read.
	problem(d, "catalog", source.Mismatch)
	return nil
}

func (c *Collector) table(d *snapshot.Dataset, k *contract.Contract) {
	ms := k.Measure()
	rel := c.relationFor(d, ms, ms.Kind)
	if rel == nil {
		return
	}
	d.Bytes, d.Rows = rel.Bytes, rel.Rows
	d.Limit = &snapshot.Limit{Kind: value.W("limit", "database-volume"), Bytes: value.NA(value.Bytes, ""),
		Used: value.NA(value.Fraction, ""), DaysTo: value.NA(value.Days, ""), AtCap: value.NA(value.Flag, "")}
	c.jobFacts(d, ms.Target)
	c.compressionFacts(d, ms.Target, ms.Kind)
	if rel.RowSecurity.True() {
		// The read-only role cannot bypass row-level security: a count
		// would be a false zero.
		d.Rows = value.Unread(value.Count, value.RowSecurity)
		d.RowsPerDay, d.BytesPerDay = value.Unread(value.PerDay, value.RowSecurity), value.Unread(value.BytesDay, value.RowSecurity)
		d.Facts = append(d.Facts, value.F("rows.row-security"))
		return
	}
	if rel.Bytes.Known() && rel.Bytes.F() < 64<<20 {
		// Statistics are unreliable on a small table; small ones are counted.
		res, _ := c.src.Query("sql:count", c.Cfg.DB, source.Guard(ms.Target, ""), "select count(*) as n from "+source.QuoteIdent(ms.Target))
		d.Rows = value.Unread(value.Count, value.ReadFailed)
		if res != nil {
			if rows := res.Elems(); len(rows) == 1 {
				d.Rows = rows[0].Num("n", value.Count)
			}
		}
	}
	if ms.TimeColumn == "" {
		d.RowsPerDay, d.BytesPerDay = value.NA(value.PerDay, ""), value.NA(value.BytesDay, "")
		return
	}
	t, col := source.QuoteIdent(ms.Target), source.QuoteIdent(ms.TimeColumn)
	ts := func(e string) string {
		return fmt.Sprintf(`to_char(%s at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')`, e)
	}
	res, _ := c.src.Query("sql:time-range", c.Cfg.DB, source.Guard(ms.Target, ms.TimeColumn),
		fmt.Sprintf(`select (select count(*) from %s where %s > now() - interval '7 days') as last7,
  (select %s from %s) as oldest, (select %s from %s) as newest`,
			t, col, ts("min("+col+")"), t, ts("max("+col+")"), t))
	d.RowsPerDay = value.Unread(value.PerDay, value.ReadFailed)
	d.BytesPerDay = value.Unread(value.BytesDay, value.ReadFailed)
	if res == nil {
		d.Oldest, d.Newest = value.Unread(value.Time, value.ReadFailed), value.Unread(value.Time, value.ReadFailed)
		return
	}
	rows := res.Elems()
	if len(rows) != 1 {
		problem(d, "sql:time-range", source.Shape)
		return
	}
	last7 := rows[0].Num("last7", value.Count)
	d.Oldest, d.Newest = rows[0].OptTime("oldest"), rows[0].OptTime("newest")
	// Rows a day over the last 7 days, or over the table's age when it is
	// younger than that.
	window := 7.0
	if age, ok := c.ageDays(d.Oldest); ok && age < 7 {
		window = age
	}
	if window > 0 {
		d.RowsPerDay = value.Scale(value.PerDay, last7, 1/window)
		if window < 7 {
			d.RowsPerDay = value.As(d.RowsPerDay, value.Estimate, value.Young)
		}
		d.Facts = append(d.Facts, value.F("rows.window", "days", value.Of(value.Days, window)))
	} else {
		d.RowsPerDay = value.NA(value.PerDay, value.Empty)
	}
	if nt, ok := d.Newest.Time(); ok && nt.After(c.Now().Add(time.Hour)) {
		d.Facts = append(d.Facts, value.F("time.future"))
	}
	// Bytes a day: what a day costs once compressed when chunks are
	// compressed, else rows a day at the table's current bytes per row.
	if sp, ok := c.inv.chunks[ms.Target]; ok && sp.days.Known() && sp.days.F() > 0 {
		d.BytesPerDay = value.As(value.Div(value.BytesDay, sp.bytes, sp.days), value.Estimate, value.ChunkSpan)
		d.Facts = append(d.Facts, value.F("bytes-day.chunks", "bytes", sp.bytes, "days", sp.days))
	} else {
		d.BytesPerDay = value.As(value.Mul(value.BytesDay, d.RowsPerDay, value.Div(value.Bytes, rel.Bytes, d.Rows)), value.Estimate, value.PerRow)
	}
}

func (c *Collector) compressionFacts(d *snapshot.Dataset, target, kind string) {
	cs, ok := c.inv.compr[target]
	switch {
	case ok && cs.compressed.Known() && cs.compressed.F() > 0:
		d.Facts = append(d.Facts, value.F("compression.chunks", "compressed", cs.compressed, "chunks", cs.chunks, "before", cs.before, "after", cs.after))
	case ok:
		d.Facts = append(d.Facts, value.F("compression.none-yet"))
	case kind == "hypertable":
		d.Facts = append(d.Facts, value.F("compression.off"))
	}
}

func (c *Collector) jobFacts(d *snapshot.Dataset, hypertable string) {
	for _, j := range c.s.Jobs {
		if j.Hypertable.Text != hypertable || !j.Hypertable.Known() {
			continue
		}
		d.Facts = append(d.Facts, value.F("job", "policy", j.Policy, "proc", j.Proc, "every", j.Every,
			"lastSuccess", j.LastSuccess, "failures", j.TotalFailures))
		for _, k := range value.Words["job.setting"] {
			if v, ok := j.Settings[k]; ok {
				d.Facts = append(d.Facts, value.F("job.setting", "policy", j.Policy, "setting", value.W("job.setting", k), "interval", v))
			}
		}
		if j.LastStatus.Known() && j.LastStatus.Text != "Success" {
			d.Facts = append(d.Facts, value.F("job.last-run", "policy", j.Policy, "status", j.LastStatus))
		}
		if j.Paused.State != value.NotApplicable {
			d.Facts = append(d.Facts, value.F("job.paused", "policy", j.Policy, "why", j.Paused))
		}
	}
}

func (c *Collector) cagg(d *snapshot.Dataset, k *contract.Contract) {
	ms := k.Measure()
	rel := c.relationFor(d, ms, "cagg")
	if rel == nil {
		return
	}
	d.Bytes = rel.Bytes
	d.Rows, d.RowsPerDay, d.BytesPerDay = value.NA(value.Count, value.NotExposed), value.NA(value.PerDay, value.NotExposed), value.NA(value.BytesDay, value.NotExposed)
	d.Limit = &snapshot.Limit{Kind: value.W("limit", "database-volume"), Bytes: value.NA(value.Bytes, ""),
		Used: value.NA(value.Fraction, ""), DaysTo: value.NA(value.Days, ""), AtCap: value.NA(value.Flag, "")}
	mat := c.inv.matByCA[ms.Target]
	if mat == "" {
		problem(d, "sql:caggs", source.Missing)
		return
	}
	c.jobFacts(d, mat)
}

func (c *Collector) view(d *snapshot.Dataset, k *contract.Contract) {
	if c.relationFor(d, k.Measure(), "view") == nil {
		return
	}
	d.Rows, d.RowsPerDay = value.NA(value.Count, ""), value.NA(value.PerDay, "")
	d.Bytes, d.BytesPerDay = value.NA(value.Bytes, ""), value.NA(value.BytesDay, "")
	d.Facts = append(d.Facts, value.F("view.stores-nothing"))
}

// ---- streams

func (c *Collector) natsStream(d *snapshot.Dataset, k *contract.Contract) {
	name := k.Measure().Target
	st := c.s.Stream(name)
	if st == nil {
		problem(d, "jsz", source.Missing)
		return
	}
	d.Rows, d.Bytes, d.Oldest = st.Messages, st.Bytes, st.FirstTime
	if st.Messages.Known() && st.Messages.F() == 0 {
		d.Oldest = value.NA(value.Time, value.Empty)
	}
	d.Facts = append(d.Facts, value.F("stream.config", "retention", st.Retention, "maxAge", st.MaxAge, "discard", st.Discard, "replicas", st.Replicas),
		value.F("stream.subjects", "subjects", st.Subjects))
	if st.Leader.Known() {
		d.Facts = append(d.Facts, value.F("stream.leader", "server", st.Leader))
	} else if st.Messages.State == value.Provisional {
		d.Facts = append(d.Facts, value.F("stream.follower"))
	}
	if st.ReplicasCurrent.Known() && st.ReplicasCurrent.F() < st.ReplicasTotal.F() {
		d.Facts = append(d.Facts, value.F("stream.replicas", "current", st.ReplicasCurrent, "total", st.ReplicasTotal))
	}
	for _, cn := range st.Consumers {
		d.Facts = append(d.Facts, value.F("consumer", "kind", cn.Kind, "consumer", cn.Name, "filters", cn.Filters,
			"pending", cn.Pending, "ackPending", cn.AckPending, "lastActive", cn.LastActive))
		if cn.Paused.True() {
			d.Facts = append(d.Facts, value.F("consumer.paused", "consumer", cn.Name))
		}
	}
	v, _ := c.src.PromQL("promql:stream-rate", c.Cfg.VMBase, fmt.Sprintf(`max(increase(nats_stream_last_seq{stream_name=%q}[1d]))`, name))
	d.RowsPerDay = v.Scalar(value.PerDay)
	d.BytesPerDay = value.As(value.Mul(value.BytesDay, d.RowsPerDay, value.Div(value.Bytes, st.Bytes, st.Messages)), value.Estimate, value.PerRow)
	if !st.MaxBytes.Known() {
		return // no byte limit
	}
	d.Limit = limit("stream-max-bytes", st.Bytes, st.MaxBytes, value.NA(value.Days, value.NoGrowth))
	switch {
	case d.Limit.AtCap.True():
		held := value.Unread(value.Seconds, value.Missing)
		if age, ok := c.ageDays(st.FirstTime); ok {
			held = value.Of(value.Seconds, age*86400)
		}
		d.Facts = append(d.Facts, value.F("stream.at-cap", "held", held, "maxAge", st.MaxAge))
	case d.BytesPerDay.Known() && d.BytesPerDay.F() > 0:
		// A max age of 0 is no age limit: only the byte cap binds.
		if st.MaxAge.Known() {
			steady := value.Scale(value.Bytes, d.BytesPerDay, st.MaxAge.F()/86400)
			if steady.F() < st.MaxBytes.F() {
				d.Facts = append(d.Facts, value.F("stream.settles", "bytes", steady, "fraction", value.Div(value.Fraction, steady, st.MaxBytes)))
				return
			}
		}
		d.Limit.DaysTo = value.Div(value.Days, value.Minus(value.Bytes, st.MaxBytes, st.Bytes), d.BytesPerDay)
	case !d.BytesPerDay.Known():
		d.Limit.DaysTo = value.Unread(value.Days, value.Partial)
	}
}

// ---- volumes

func (c *Collector) volumeFacts(d *snapshot.Dataset, v *snapshot.Volume) {
	d.Facts = append(d.Facts, value.F("volume", "volume", v.Name, "used", v.Used, "capacity", v.Capacity, "growth", v.Growth7d))
	if v.Nominal.True() {
		d.Facts = append(d.Facts, value.F("volume.nominal", "volume", v.Name))
	}
	if v.Phase.Known() && v.Phase.Text != "Bound" || v.Phase.State == value.Withheld {
		d.Facts = append(d.Facts, value.F("volume.phase", "volume", v.Name, "phase", v.Phase))
	}
	if v.Replicas.Known() {
		d.Facts = append(d.Facts, value.F("volume.replicas", "volume", v.Name, "configured", v.Replicas, "healthy", v.Healthy,
			"rebuilding", v.Rebuilding, "robustness", v.Robustness))
	}
	if age, ok := c.ageDays(v.Created); ok && age < 30 && v.DaysToFull.Known() {
		d.Facts = append(d.Facts, value.F("volume.young", "volume", v.Name, "days", value.Of(value.Days, age)))
	}
}

func (c *Collector) pvc(d *snapshot.Dataset, k *contract.Contract) {
	d.Problems = merge(d.Problems, c.inv.volProblems)
	if !c.inv.volumes {
		problem(d, "kube:pvcs", source.Inventory)
		return
	}
	var used, caps, days []value.Value
	nominal := false
	for _, t := range strings.Split(k.Measure().Target, ",") {
		v := c.s.Volume(strings.TrimSpace(t))
		if v == nil {
			problem(d, "kube:pvcs", source.Missing)
			continue
		}
		used, caps, days = append(used, v.Used), append(caps, v.Capacity), append(days, v.DaysToFull)
		nominal = nominal || v.Nominal.True()
		c.volumeFacts(d, v)
	}
	d.Rows, d.RowsPerDay, d.BytesPerDay = value.NA(value.Count, ""), value.NA(value.PerDay, ""), value.NA(value.BytesDay, "")
	d.Bytes = value.Sum(value.Bytes, used...)
	kind := "volume-capacity"
	if nominal {
		kind = "volume-nominal"
	}
	d.Limit = limit(kind, d.Bytes, value.Sum(value.Bytes, caps...), value.Min(value.Days, days...))
}

// storeVolume makes a store's own volume its limit; the dataset's size is
// the store's own, the fraction used is the volume's.
func (c *Collector) storeVolume(d *snapshot.Dataset, key string) {
	d.Problems = merge(d.Problems, c.inv.volProblems)
	if !c.inv.volumes {
		problem(d, "kube:pvcs", source.Inventory)
		return
	}
	v := c.s.Volume(key)
	if v == nil {
		problem(d, "kube:pvcs", source.Missing)
		return
	}
	c.volumeFacts(d, v)
	kind := "volume-capacity"
	if v.Nominal.True() {
		kind = "volume-nominal"
	}
	d.Limit = limit(kind, v.Used, v.Capacity, v.DaysToFull)
}

// ---- observability stores

func (c *Collector) scalar(read, q string, k value.Kind) value.Value {
	v, _ := c.src.PromQL(read, c.Cfg.VMBase, q)
	return v.Scalar(k)
}

func (c *Collector) flag(d *snapshot.Dataset, job string) {
	v, _ := c.src.PromQL("promql:retention-flag", c.Cfg.VMBase, fmt.Sprintf(`flag{name="retentionPeriod",job=%q}`, job))
	f := value.UnreadWord("duration-flag", value.NoSample)
	if v != nil && len(v.Samples) == 1 {
		if s, ok := v.Label(0, "value"); ok {
			f = value.W("duration-flag", s)
		} else {
			f = value.UnreadWord("duration-flag", value.Missing)
		}
	} else if v != nil && len(v.Samples) > 1 {
		problem(d, "promql:retention-flag", source.Ambiguous)
	}
	d.Facts = append(d.Facts, value.F("store.retention-flag", "flag", f))
}

func (c *Collector) victoriaMetrics(d *snapshot.Dataset, k *contract.Contract) {
	d.Bytes = c.scalar("promql:vm-size", `sum(vm_data_size_bytes{job="vmsingle-vmstack"})`, value.Bytes)
	d.RowsPerDay = c.scalar("promql:vm-rows", `sum(increase(vm_rows_added_to_storage_total{job="vmsingle-vmstack"}[1d]))`, value.PerDay)
	d.BytesPerDay = value.NA(value.BytesDay, value.NotExposed)
	c.flag(d, "vmsingle-vmstack")
	c.storeVolume(d, "observability/vmsingle-vmstack")
	// The series count over the last whole UTC day: today's is still filling.
	day := c.Now().UTC().AddDate(0, 0, -1).Format("2006-01-02")
	t, p := c.src.RawJSON("vm-tsdb", c.Cfg.VMBase+"/api/v1/status/tsdb?topN=10&date="+day)
	d.Rows = value.Unread(value.Count, value.ReadFailed)
	if p != nil {
		return
	}
	if st, ok := t.Str("status"); ok && st != "success" {
		problem(d, "vm-tsdb", source.Status)
		return
	}
	d.Rows = t.Num("data.totalSeries", value.Count)
	d.Facts = append(d.Facts, value.F("vm.series"))
	// Metric names are chosen by exporters: they go to the local log only.
	for i, x := range t.Items("data.seriesCountByMetricName") {
		n := x.Num("value", value.Count)
		if i == 0 {
			d.Facts = append(d.Facts, value.F("vm.largest-metric", "series", n))
		}
		if name, ok := x.Str("name"); ok {
			c.logf("tsdb top metric %d: %q %s", i+1, name, value.Format(n))
		}
	}
}

func (c *Collector) victoriaLogs(d *snapshot.Dataset, k *contract.Contract) {
	d.Bytes = c.scalar("promql:vl-size", `sum(vl_data_size_bytes)`, value.Bytes)
	d.RowsPerDay = c.scalar("promql:vl-rows", `sum(increase(vl_rows_ingested_total[1d]))`, value.PerDay)
	d.BytesPerDay = value.NA(value.BytesDay, value.NotExposed)
	d.Rows = value.NA(value.Count, value.NotExposed)
	d.Facts = append(d.Facts, value.F("store.ingest", "bytes", c.scalar("promql:vl-ingest", `sum(increase(vl_bytes_ingested_total[1d]))`, value.BytesDay)),
		value.F("store.dropped", "rows", c.scalar("promql:vl-dropped", `sum(increase(vl_rows_dropped_total[1d]))`, value.Count)))
	if t := c.scalar("promql:vl-oldest", `min(vl_storage_log_min_timestamp_seconds)`, value.Seconds); t.Known() && t.F() > 0 {
		d.Oldest = value.At(time.Unix(int64(t.F()), 0))
	} else {
		d.Oldest = value.Unread(value.Time, t.Why)
	}
	c.flag(d, "victoria-logs-victoria-logs-single-server")
	c.storeVolume(d, "observability/server-volume-victoria-logs-victoria-logs-single-server-0")
	// Grouped by workload, not by stream: a producer can put anything in a
	// stream label, and only namespace/container pairs the API server lists
	// as running are written.
	q := `_time:1d | stats by (namespace, container) count() rows | sort by (rows desc) | limit 10`
	lines, p := c.src.Lines("logsql:top-workloads", c.Cfg.VLBase+"/select/logsql/query?query="+url.QueryEscape(q))
	if p != nil {
		return
	}
	if len(lines) == 0 && d.RowsPerDay.Known() && d.RowsPerDay.F() > 0 {
		// the store took rows today, so a day with no workload is a bad answer
		problem(d, "logsql:top-workloads", source.Empty)
		return
	}
	var other []value.Value
	for _, l := range lines {
		ns, _ := l.Str("namespace")
		ct, _ := l.Str("container")
		rs, ok := l.Str("rows")
		n := value.Unread(value.Count, value.Missing)
		if ok {
			if x, err := strconv.ParseInt(rs, 10, 64); err == nil && x >= 0 {
				n = value.Of(value.Count, float64(x))
			} else {
				problem(d, "logsql:top-workloads", source.Shape)
			}
		}
		w := c.names.N(value.NWorkload, ns+"/"+ct, "")
		if w.State != value.Measured {
			other = append(other, n)
			continue
		}
		d.Facts = append(d.Facts, value.F("log.workload", "workload", w, "lines", n))
	}
	if len(other) > 0 {
		d.Facts = append(d.Facts, value.F("log.other", "lines", value.Sum(value.Count, other...)))
	}
}

func (c *Collector) victoriaTraces(d *snapshot.Dataset, k *contract.Contract) {
	fs, p := c.src.Text("vt-metrics", c.Cfg.VTBase+"/metrics")
	d.Rows = value.NA(value.Count, value.NotExposed)
	d.BytesPerDay = value.NA(value.BytesDay, value.NotExposed)
	if p != nil {
		return
	}
	d.Bytes = fs.Sum("vt_data_size_bytes", nil, value.Bytes)
	if fs.Count("process_start_time_seconds", nil) != 1 {
		problem(d, "vt-metrics", source.Ambiguous)
		return
	}
	start := fs.Sum("process_start_time_seconds", nil, value.Seconds)
	upDays := c.Now().Sub(time.Unix(int64(start.F()), 0)).Hours() / 24
	otlp := map[string]string{"type~": "opentelemetry"}
	if start.Known() && upDays > 0 {
		up := value.Of(value.Days, upDays)
		d.RowsPerDay = value.As(value.Div(value.PerDay, fs.Sum("vt_rows_ingested_total", otlp, value.Count), up), value.Estimate, value.SinceStart)
		d.Facts = append(d.Facts,
			value.F("store.ingest", "bytes", value.As(value.Div(value.BytesDay, fs.Sum("vt_bytes_ingested_total", otlp, value.Bytes), up), value.Estimate, value.SinceStart)),
			value.F("store.since-start", "days", up))
	} else {
		d.RowsPerDay = value.Unread(value.PerDay, value.Missing)
	}
	d.Facts = append(d.Facts, value.F("store.dropped-start", "rows", fs.Sum("vt_rows_dropped_total", nil, value.Count)))
	ret := value.UnreadWord("duration-flag", value.NotExposed)
	if s, ok := fs.Label("flag", map[string]string{"name": "retentionPeriod"}, "value"); ok {
		ret = value.W("duration-flag", s)
	}
	d.Facts = append(d.Facts, value.F("store.retention-flag", "flag", ret))
	c.storeVolume(d, "observability/server-volume-victoria-traces-vt-single-server-0")
	// The store's own disk cap binds before the volume's: report against it.
	s, ok := fs.Label("flag", map[string]string{"name": "retention.maxDiskSpaceUsageBytes"}, "value")
	capB, okQ := source.ParseQuantity(strings.TrimSuffix(s, "B"))
	switch {
	case !ok || !okQ:
		problem(d, "vt-metrics", source.Shape)
	case capB == 0:
		d.Facts = append(d.Facts, value.F("store.cap-unset"))
	default:
		d.Limit = limit("store-disk-cap", d.Bytes, value.Of(value.Bytes, float64(capB)), value.NA(value.Days, value.NotExposed))
		if !d.Limit.AtCap.True() {
			d.Facts = append(d.Facts, value.F("days-to-cap.no-proj"))
		}
	}
}

// ---- backups and jobs

func (c *Collector) cnpgBackup(d *snapshot.Dataset, k *contract.Contract) {
	ns, cluster, _ := strings.Cut(k.Measure().Target, "/")
	d.RowsPerDay, d.BytesPerDay, d.Bytes = value.NA(value.PerDay, ""), value.NA(value.BytesDay, ""), value.NA(value.Bytes, value.NotExposed)
	bs, p := c.src.Kube("kube:backups", ns, "backups.postgresql.cnpg.io", "")
	var completed []value.Value
	if p == nil {
		phases := map[string]int{}
		other, n := 0, 0
		for _, b := range bs.Items("items") {
			if cl, _ := b.Str("spec.cluster.name"); cl != cluster {
				continue
			}
			n++
			ph, _ := b.OptStr("status.phase")
			if !value.InSet("backup.phase", ph) {
				other++
				continue
			}
			phases[ph]++
			if ph == "completed" {
				completed = append(completed, b.Time("status.stoppedAt"))
			}
		}
		d.Rows = value.Of(value.Count, float64(n))
		if !bs.OK() {
			// a Backup that could not be read may be any phase
			d.Rows, phases, other = value.Unread(value.Count, value.Partial), nil, 0
			completed = append(completed, value.Unread(value.Time, value.Partial))
		}
		for _, ph := range value.Words["backup.phase"] {
			if phases[ph] > 0 {
				d.Facts = append(d.Facts, value.F("backup.phase", "count", value.Of(value.Count, float64(phases[ph])), "phase", value.W("backup.phase", ph)))
			}
		}
		if other > 0 {
			d.Facts = append(d.Facts, value.F("backup.other-phase", "count", value.Of(value.Count, float64(other))))
		}
	} else {
		completed = append(completed, value.Unread(value.Time, value.ReadFailed))
	}
	cl, p := c.src.Kube("kube:cnpg-cluster", ns, "clusters.postgresql.cnpg.io", cluster)
	if p != nil {
		d.LastSuccess, d.Oldest = value.Unread(value.Time, value.ReadFailed), value.Unread(value.Time, value.ReadFailed)
		return
	}
	cl.At("status") // a Cluster the operator has not reconciled is no answer
	// The Cluster records the last success even when the Backup object is
	// gone; the newest completed object counts too.
	d.LastSuccess = value.Latest(append(completed, cl.OptTime("status.lastSuccessfulBackup"))...)
	if d.LastSuccess.State == value.NotApplicable {
		d.Facts = append(d.Facts, value.F("last-success.never"))
	}
	d.Oldest = cl.OptTime("status.firstRecoverabilityPoint")
	if lf := cl.OptTime("status.lastFailedBackup"); lf.Known() {
		d.Facts = append(d.Facts, value.F("backup.last-failed", "time", lf))
	}
	archiving := value.Unread(value.Flag, value.NotExposed)
	for _, cd := range cl.OptItems("status.conditions") {
		if t, _ := cd.Str("type"); t == "ContinuousArchiving" {
			if st, ok := cd.Str("status"); ok {
				archiving = value.Bool(st == "True")
			} else {
				archiving = value.Unread(value.Flag, value.Missing)
			}
		}
	}
	d.Facts = append(d.Facts, value.F("backup.archiving", "working", archiving))
	sbs, p := c.src.Kube("kube:scheduled-backups", ns, "scheduledbackups.postgresql.cnpg.io", "")
	if p != nil {
		return
	}
	for _, sb := range sbs.Items("items") {
		if n, _ := sb.Str("spec.cluster.name"); n != cluster {
			continue
		}
		if s, _ := sb.OptBool("spec.suspend"); s {
			d.Facts = append(d.Facts, value.F("backup.suspended"))
			break
		}
	}
}

func (c *Collector) cronJob(d *snapshot.Dataset, k *contract.Contract) {
	ns, name, _ := strings.Cut(k.Measure().Target, "/")
	d.Rows, d.RowsPerDay, d.Bytes, d.BytesPerDay = value.NA(value.Count, ""), value.NA(value.PerDay, ""), value.NA(value.Bytes, ""), value.NA(value.BytesDay, "")
	cj, p := c.src.Kube("kube:cronjob", ns, "cronjob", name)
	if p != nil {
		d.LastSuccess = value.Unread(value.Time, value.ReadFailed)
		return
	}
	d.LastSuccess = cj.OptTime("status.lastSuccessfulTime")
	if d.LastSuccess.State == value.NotApplicable {
		d.Facts = append(d.Facts, value.F("last-success.never"))
	}
	d.Facts = append(d.Facts, value.F("cron.schedule", "schedule", cj.Word("spec.schedule", "cron"), "last", cj.OptTime("status.lastScheduleTime")))
	if s, _ := cj.OptBool("spec.suspend"); s {
		d.Facts = append(d.Facts, value.F("cron.suspended"))
	}
	jobs, p := c.src.Kube("kube:jobs", ns, "jobs", "")
	if p != nil {
		return
	}
	// A Job is this CronJob's when its owner reference carries the
	// CronJob's uid: a Job left by an earlier CronJob of the same name is not.
	uid, _ := cj.Str("metadata.uid")
	var newest *source.Doc
	var newestT time.Time
	tie := false
	for _, j := range jobs.Items("items") {
		j.Str("metadata.name") // every object has one: without it the list is not of objects
		owned := false
		for _, o := range j.OptItems("metadata.ownerReferences") {
			kind, _ := o.Str("kind")
			ou, _ := o.Str("uid")
			owned = owned || (kind == "CronJob" && uid != "" && ou == uid)
		}
		if !owned {
			continue
		}
		t, ok := j.Time("metadata.creationTimestamp").Time()
		switch {
		case !ok:
		case newest == nil || t.After(newestT):
			newest, newestT, tie = j, t, false
		case t.Equal(newestT):
			tie = true
		}
	}
	switch {
	case !jobs.OK() || !cj.OK():
		// a Job that could not be read may be the newest
		d.Facts = append(d.Facts, value.F("cron.latest", "run", value.UnreadWord("cron.run", value.Partial)))
	case tie:
		d.Facts = append(d.Facts, value.F("cron.latest", "run", value.UnreadWord("cron.run", value.Conflict)))
	default:
		d.Facts = append(d.Facts, value.F("cron.latest", "run", jobRun(newest)))
	}
}

// jobRun is a Job's outcome from its own evidence: success only from a
// Complete condition that is True, failure only from a Failed one; neither,
// with no active pod, is unfinished; both is a conflict.
func jobRun(j *source.Doc) value.Value {
	if j == nil {
		return value.W("cron.run", "none")
	}
	// The Job controller writes a status object on every Job it has seen;
	// without one nothing is known of the run.
	j.At("status")
	complete, failed := false, false
	for _, cd := range j.OptItems("status.conditions") {
		t, _ := cd.Str("type")
		st, _ := cd.Str("status")
		complete = complete || (t == "Complete" && st == "True")
		failed = failed || (t == "Failed" && st == "True")
	}
	active, ok := j.OptInt("status.active", 0)
	switch {
	case !j.OK() || !ok:
		return value.UnreadWord("cron.run", value.Missing)
	case complete && failed:
		return value.UnreadWord("cron.run", value.Conflict)
	case complete:
		return value.W("cron.run", "succeeded")
	case failed:
		return value.W("cron.run", "failed")
	case active > 0:
		return value.W("cron.run", "running")
	}
	return value.W("cron.run", "unfinished")
}

func (c *Collector) etcdSnapshots(d *snapshot.Dataset, k *contract.Contract) {
	d.RowsPerDay, d.BytesPerDay = value.NA(value.PerDay, ""), value.NA(value.BytesDay, "")
	fs, p := c.src.Kube("kube:etcd-snapshots", "-", "etcdsnapshotfiles.k3s.cattle.io", "")
	if p != nil {
		return
	}
	type agg struct {
		n            int
		bytes, times []value.Value
	}
	byNode, byLoc := map[string]*agg{}, map[string]*agg{}
	add := func(m map[string]*agg, k string, size, t value.Value) {
		if m[k] == nil {
			m[k] = &agg{}
		}
		m[k].n++
		m[k].bytes, m[k].times = append(m[k].bytes, size), append(m[k].times, t)
	}
	var all, times []value.Value
	notReady, ready := 0, 0
	var nodes []string
	seen, dup := map[string]bool{}, false
	for _, f := range fs.Items("items") {
		// Each recovery point is one object: a repeated name would count twice.
		if n, ok := f.Str("metadata.name"); ok {
			dup = dup || seen[n]
			seen[n] = true
		}
		// Ready is the object's own word for a usable snapshot; a snapshot
		// that does not say is not counted either way.
		r, ok := f.Bool("status.readyToUse")
		if !ok {
			continue
		}
		if !r {
			notReady++ // a failed or unfinished snapshot is no recovery point
			continue
		}
		ready++
		loc, _ := f.Str("spec.location")
		kind := "local"
		if strings.HasPrefix(loc, "s3://") {
			kind = "s3"
		}
		node, _ := f.Str("spec.nodeName")
		size, t := f.Quantity("status.size"), f.Time("status.creationTime")
		all, times = append(all, size), append(times, t)
		add(byLoc, kind, size, t)
		if kind != "local" {
			continue // a node's own retention counts its local copies
		}
		if byNode[node] == nil {
			nodes = append(nodes, node)
		}
		add(byNode, node, size, t)
	}
	d.Rows, d.Bytes = value.Of(value.Count, float64(ready)), value.Sum(value.Bytes, all...)
	d.LastSuccess = value.Latest(times...)
	if !fs.OK() || dup {
		// a snapshot file that could not be read may be the newest, or ready
		why := value.Partial
		if dup {
			why = value.Conflict
		}
		d.Rows, d.Bytes, d.LastSuccess = value.Unread(value.Count, why), value.Unread(value.Bytes, why), value.Unread(value.Time, why)
		return
	}
	if d.LastSuccess.State == value.NotApplicable {
		d.Facts = append(d.Facts, value.F("last-success.never"))
	}
	sort.Strings(nodes)
	unknown := 0
	for _, n := range nodes {
		nv := c.names.N(value.NNode, n, "")
		if !nv.Known() {
			unknown += byNode[n].n
			continue
		}
		a := byNode[n]
		d.Facts = append(d.Facts, value.F("etcd.node", "node", nv, "count", value.Of(value.Count, float64(a.n)),
			"bytes", value.Sum(value.Bytes, a.bytes...), "newest", value.Latest(a.times...)))
	}
	if unknown > 0 {
		d.Facts = append(d.Facts, value.F("etcd.unknown-node", "count", value.Of(value.Count, float64(unknown))))
	}
	for _, l := range []string{"local", "s3"} {
		if a := byLoc[l]; a != nil {
			d.Facts = append(d.Facts, value.F("etcd.location", "location", value.W("snapshot.location", l),
				"count", value.Of(value.Count, float64(a.n)), "bytes", value.Sum(value.Bytes, a.bytes...)))
		}
	}
	if notReady > 0 {
		d.Facts = append(d.Facts, value.F("etcd.not-ready", "count", value.Of(value.Count, float64(notReady))))
	}
}

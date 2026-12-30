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

// lookupProblem is the problem a lookup that found nothing gives.
func lookupProblem(l value.Lookup) source.ProblemKind {
	if l == value.Ambiguous {
		return source.Ambiguous
	}
	return source.Missing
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
func limit(kind, size, max, daysTo value.Value) *snapshot.Limit {
	l := &snapshot.Limit{Kind: kind, Bytes: max, DaysTo: daysTo}
	l.Used = value.Div(value.Fraction, size, max)
	l.AtCap = value.AtLeast(l.Used, atCap)
	if l.AtCap.True() {
		l.DaysTo = value.As(value.Of(value.Days, 0), l.AtCap.State, l.AtCap.Why) // as sure as the figure it follows from
	}
	return l
}

// ---- database tables

func (c *Collector) relationFor(d *snapshot.Dataset, ms contract.Measure, kinds ...string) *snapshot.Relation {
	rel, l := c.s.Relation(ms.Target)
	switch l {
	case value.Found:
	case value.Ambiguous:
		problem(d, "catalog", source.Ambiguous)
		return nil
	default:
		problem(d, "catalog", source.Missing)
		return nil
	}
	// The contract's kind must be the catalog's: a hypertable measured as
	// a view would pass with nothing read.
	if !value.IsAny(rel.Kind, kinds...).True() {
		problem(d, "catalog", source.Mismatch)
		return nil
	}
	return rel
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
	c.jobFacts(d, rel.Name)
	c.compressionFacts(d, ms.Target, ms.Kind)
	if rel.RowSecurity.True() {
		// The read-only role cannot bypass row-level security: a count
		// would be a false zero.
		d.Rows = value.Unread(value.Count, value.RowSecurity)
		d.RowsPerDay, d.BytesPerDay = value.Unread(value.PerDay, value.RowSecurity), value.Unread(value.BytesDay, value.RowSecurity)
		d.Facts = append(d.Facts, value.F("rows.row-security"))
		return
	}
	// The scan must find the relation the catalog measured (its oid).
	g, gl := source.GuardFor(c.inv.rels, ms.Target, "")
	if value.Below(rel.Bytes, 64<<20).True() {
		// Statistics are unreliable on a small table; small ones are counted.
		d.Rows = value.Unread(value.Count, gl.Why())
		if gl == value.Found {
			d.Rows = value.Unread(value.Count, value.ReadFailed)
			if res, _ := c.src.Query("sql:count", c.Cfg.DB, g, fmt.Sprintf("select count(*) as n from %s", source.QuoteIdent(ms.Target))); res != nil {
				if row, ok := res.One(); ok {
					d.Rows = row.Num("n", value.Count)
				}
			}
		}
	}
	if ms.TimeColumn == "" {
		d.RowsPerDay, d.BytesPerDay = value.NA(value.PerDay, ""), value.NA(value.BytesDay, "")
		return
	}
	t, col := source.QuoteIdent(ms.Target), source.QuoteIdent(ms.TimeColumn)
	d.RowsPerDay = value.Unread(value.PerDay, value.ReadFailed)
	d.BytesPerDay = value.Unread(value.BytesDay, value.ReadFailed)
	d.Oldest, d.Newest = value.Unread(value.Time, value.ReadFailed), value.Unread(value.Time, value.ReadFailed)
	g, gl = source.GuardFor(c.inv.rels, ms.Target, ms.TimeColumn)
	if gl != value.Found {
		problem(d, "sql:catalog", source.Missing) // it gives no one oid to scan
		return
	}
	c.hop(d, k, g)
	// Both ends of the window are bounded: a row stamped in the future is
	// not a row of the last 7 days. to_char has null for an infinite time
	// and no era for a year before 1: the text is kept, which is no row's
	// time, so that neither reads as no rows or as a year of ours (Codex
	// reviews 650/4 #4, 650/18 #2).
	res, _ := c.src.Query("sql:time-range", c.Cfg.DB, g,
		fmt.Sprintf(`select (select count(*) from %[1]s where %[2]s > now() - interval '7 days' and %[2]s <= now()) as last7,
  (select case when isfinite(min(%[2]s)) and extract(year from min(%[2]s)) > 0 then to_char(min(%[2]s) at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"') else min(%[2]s)::text end from %[1]s) as oldest,
  (select case when isfinite(max(%[2]s)) and extract(year from max(%[2]s)) > 0 then to_char(max(%[2]s) at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"') else max(%[2]s)::text end from %[1]s) as newest`, t, col))
	if res == nil {
		return
	}
	row, ok := res.One()
	if !ok {
		return
	}
	last7 := row.Num("last7", value.Count)
	d.Oldest, d.Newest = row.OptRowTime("oldest"), row.OptRowTime("newest")
	if none := d.Oldest.State == value.NotApplicable; none != (d.Newest.State == value.NotApplicable) || none && value.Positive(last7).True() {
		// a table has both ends or neither, and neither has no recent rows
		problem(d, "sql:time-range", source.Shape)
		d.Oldest, d.Newest = value.Unread(value.Time, value.Missing), value.Unread(value.Time, value.Missing)
	}
	// judged whatever became of the oldest time
	if nt, ok := d.Newest.Time(); ok && nt.After(c.Now().Add(time.Hour)) {
		d.Facts = append(d.Facts, value.F("time.future"))
	}
	// Rows a day over the last 7 days, or over the table's age when it is
	// younger than that.
	window := 7.0
	if age, ok := c.ageDays(d.Oldest); ok && age < 7 {
		window = age
	} else if !ok && d.Oldest.State != value.NotApplicable {
		// the table's age is not known: neither is the window its rows span
		d.RowsPerDay = value.Unread(value.PerDay, value.Partial)
		return
	}
	if window < 1 {
		// Its age is counted from the metrics' instant and its rows to the
		// query's: minutes apart, which matter to a table hours old. Nor is
		// part of a day a day's.
		d.RowsPerDay = value.Unread(value.PerDay, value.UnderADay)
	} else {
		d.RowsPerDay = value.Scale(value.PerDay, last7, 1/window)
		if window < 7 {
			d.RowsPerDay = value.As(d.RowsPerDay, value.Estimate, value.Young)
		}
		d.Facts = append(d.Facts, value.F("rows.window", "window", value.Of(value.Seconds, window*86400)))
	}
	// Bytes a day: what a day costs once compressed when chunks are
	// compressed, else rows a day at the table's current bytes per row.
	sp, l := c.inv.chunks.Get(ms.Target)
	var bytes, days value.Value
	if l == value.Found {
		bytes, days = sp.Num("bytes", value.Bytes), sp.Num("days", value.Days)
	}
	switch spans := value.Positive(days); {
	case l == value.Found && spans.True():
		d.BytesPerDay = value.As(value.Div(value.BytesDay, bytes, days), value.Estimate, value.ChunkSpan)
		d.Facts = append(d.Facts, value.F("bytes-day.chunks", "bytes", bytes, "days", days))
	case l == value.Found && !spans.Known(), l == value.Ambiguous, l == value.Incomplete:
		// compressed chunks whose span cannot be read: not the per-row guess
		d.BytesPerDay = value.Unread(value.BytesDay, value.Partial)
	default:
		d.BytesPerDay = value.As(value.Mul(value.BytesDay, d.RowsPerDay, value.Div(value.Bytes, rel.Bytes, d.Rows)), value.Estimate, value.PerRow)
	}
}

func (c *Collector) compressionFacts(d *snapshot.Dataset, target, kind string) {
	cs, l := c.inv.compr.Get(target)
	switch {
	case l == value.Found:
	case l == value.Absent && kind != "hypertable":
		return
	case l == value.Absent:
		// every hypertable has a row: one without is no answer, not off
		problem(d, "sql:compression", source.Missing)
		return
	default:
		problem(d, "sql:compression", source.Ambiguous)
		return
	}
	// null until a chunk is compressed: none compressed yet
	compressed := cs.NumOrNull("compressed", value.Count, value.Of(value.Count, 0))
	switch f := value.Positive(compressed); {
	case f.True() || !f.Known():
		// some chunk is compressed: a null total is then not zero bytes
		d.Facts = append(d.Facts, value.F("compression.chunks", "compressed", compressed, "chunks", cs.Num("chunks", value.Count),
			"before", cs.Num("before", value.Bytes), "after", cs.Num("after", value.Bytes)))
	default:
		switch on := cs.Flag("enabled"); {
		case on.True():
			d.Facts = append(d.Facts, value.F("compression.none-yet"))
		case value.Not(on).True():
			d.Facts = append(d.Facts, value.F("compression.off"))
		}
	}
}

// jobFacts adds the facts of the jobs on a relation (bindJob named it).
func (c *Collector) jobFacts(d *snapshot.Dataset, rel value.Value) {
	for _, j := range c.s.Jobs {
		if !rel.Known() || !value.Is(j.Hypertable, rel.Text).True() {
			continue
		}
		d.Facts = append(d.Facts, value.F("job", "policy", j.Policy, "proc", j.Proc, "every", j.Every,
			"lastSuccess", j.LastSuccess, "failures", j.TotalFailures))
		for _, k := range value.Words["job.setting"] {
			if v, ok := j.Settings[k]; ok {
				d.Facts = append(d.Facts, value.F("job.setting", "policy", j.Policy, "setting", value.W("job.setting", k), "interval", v))
			}
		}
		if value.Not(value.Is(j.LastStatus, "Success")).True() {
			d.Facts = append(d.Facts, value.F("job.last-run", "policy", j.Policy, "status", j.LastStatus))
		}
		if j.Paused.Known() {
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
	switch _, l := c.inv.caggs.Get(ms.Target); l {
	case value.Found:
		c.jobFacts(d, rel.Name)
	case value.Ambiguous:
		problem(d, "sql:caggs", source.Ambiguous)
	default:
		problem(d, "sql:caggs", source.Missing)
	}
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
	st, l := c.s.Stream(name)
	switch l {
	case value.Found:
	case value.Ambiguous:
		problem(d, "jsz", source.Ambiguous)
		return
	default:
		problem(d, "jsz", source.Missing)
		return
	}
	if st.Messages.Why == value.Conflict {
		// a copy listed twice, or copies that name different leaders
		problem(d, "jsz", source.Ambiguous)
	}
	if st.MaxAge.Why == value.Partial || st.MaxBytes.Why == value.Partial {
		// a limit not read from every copy of the stream: the read is
		// incomplete, not the stream unlimited
		problem(d, "jsz", source.Partial)
	}
	d.Rows, d.Bytes = st.Messages, st.Bytes
	d.Oldest = value.When(value.Positive(st.Messages), st.FirstTime, value.NA(value.Time, value.Empty))
	d.Facts = append(d.Facts, value.F("stream.config", "retention", st.Retention, "maxAge", st.MaxAge, "maxBytes", st.MaxBytes, "discard", st.Discard, "replicas", st.Replicas),
		value.F("stream.subjects", "subjects", st.Subjects), value.F("stream.consumers", "count", st.ConsumersListed))
	if st.Leader.Known() {
		d.Facts = append(d.Facts, value.F("stream.leader", "server", st.Leader))
	} else if st.Messages.State == value.Provisional {
		d.Facts = append(d.Facts, value.F("stream.follower"))
	}
	// a count not read is said: with no fact the replicas would seem current
	if short := value.Positive(value.Minus(value.Count, st.ReplicasTotal, st.ReplicasCurrent)); short.True() || short.State == value.NotRead {
		d.Facts = append(d.Facts, value.F("stream.replicas", "current", st.ReplicasCurrent, "total", st.ReplicasTotal))
	}
	for _, cn := range st.Consumers {
		d.Facts = append(d.Facts, value.F("consumer", "kind", cn.Kind, "consumer", cn.Name, "filters", cn.Filters,
			"pending", cn.Pending, "ackPending", cn.AckPending, "lastActive", cn.LastActive))
		if cn.Paused.True() {
			d.Facts = append(d.Facts, value.F("consumer.paused", "consumer", cn.Name))
		}
	}
	// The leader's own series, in the account read: every replica reports
	// the stream, so a maximum over servers is any copy's, and a stream of
	// one name in another account is another stream (Codex review 345 #3,
	// e2#60). No leader, no rate.
	// The series must also say it is the leader's at the evaluation time
	// and carry the server_id /varz and /jsz proved: leadership moved since,
	// or a server name reused, is not the leader's series (Codex review
	// 466 #2).
	srv, ok := c.inv.leaders[name]
	sid, idOK := c.src.NATSServerID(srv)
	if ok && idOK {
		series := map[string]string{"stream_name": name, "account": natsAccount, "server_name": srv, "server_id": sid, "is_stream_leader": "true"}
		sel := fmt.Sprintf(`nats_stream_last_seq{stream_name=%q,account=%q,server_name=%q,server_id=%q,is_stream_leader="true"}`, name, natsAccount, srv, sid)
		v, _ := c.promQL("promql:stream-rate", "increase("+sel+"[1d])")
		// The increase is a day's only if the series is there at both ends
		// of the day: one that began when the server took the lead at noon,
		// or that stopped, gives the part it saw as if it were the whole
		// (Codex review 466 entry 10 #3). In between, last_seq only grows,
		// so a gap loses nothing.
		at := func(read, offset string) value.Value {
			v, _ := c.promQL(read, sel+offset)
			return value.AtLeast(v.ScalarOf(value.Count, series), 0)
		}
		// and the stream there a day ago is this one, not another of its
		// name on the same server
		whole := value.And(at("promql:stream-seq", ""), at("promql:stream-seq-1d", " offset 1d"), c.reaches(c.inv.made[name], 1))
		rate := v.ScalarOf(value.PerDay, series)
		d.RowsPerDay = value.When(whole, rate, value.Unread(value.PerDay, value.Partial))
	} else {
		d.RowsPerDay = value.Unread(value.PerDay, value.Follower)
	}
	d.BytesPerDay = value.As(value.Mul(value.BytesDay, d.RowsPerDay, value.Div(value.Bytes, st.Bytes, st.Messages)), value.Estimate, value.PerRow)
	// No byte limit only when the copies say so (0 or -1): a limit the
	// copies disagree on, or that cannot be read, is a limit not known,
	// not one that is not there (found by the generator once its
	// mutations wrote integers as integers).
	if st.MaxBytes.State == value.NotApplicable {
		return
	}
	d.Limit = limit(value.W("limit", "stream-max-bytes"), st.Bytes, st.MaxBytes, value.NA(value.Days, value.NoGrowth))
	switch {
	case d.Limit.AtCap.True():
		held := value.Unread(value.Seconds, value.Missing)
		if age, ok := c.ageDays(st.FirstTime); ok {
			held = value.Of(value.Seconds, age*86400)
		}
		d.Facts = append(d.Facts, value.F("stream.at-cap", "held", held, "maxAge", st.MaxAge, "discard", st.Discard))
	case !value.Is(st.Retention, "limits").Known():
		d.Limit.DaysTo = value.Unread(value.Days, st.Retention.Why)
	case !value.Is(st.Retention, "limits").True():
		// a queue's messages leave when they are taken: what is published
		// a day is not what it grows by
		d.Limit.DaysTo = value.NA(value.Days, value.Drains)
	case !c.inv.sheds[name].Known():
		d.Limit.DaysTo = value.Unread(value.Days, c.inv.sheds[name].Why)
	case c.inv.sheds[name].True():
		// a key-value bucket's new value replaces the old one: what is
		// published a day is not what it grows by
		d.Limit.DaysTo = value.Unread(value.Days, value.Replaces)
	case !st.MaxAge.Known() && st.MaxAge.State != value.NotApplicable:
		// an age limit not known is not one that is not there
		d.Limit.DaysTo = value.Unread(value.Days, st.MaxAge.Why)
	case d.BytesPerDay.Known() && d.BytesPerDay.F() > 0:
		d.Limit.DaysTo = value.Div(value.Days, value.Minus(value.Bytes, st.MaxBytes, st.Bytes), d.BytesPerDay)
		// A max age of 0 is no age limit: only the byte cap binds.
		if !st.MaxAge.Known() || !d.Limit.DaysTo.Known() {
			return
		}
		// It grows by what is published only until its oldest message
		// reaches the age limit: from then on it also loses what expires,
		// and by how much a day is not read (Codex review 591/2 #7). So a
		// cap it reaches before that is reached, wherever it would settle
		// later (Codex review 591/3 #3); one it would not reach in a whole
		// age limit with nothing expiring is not; between them is not known.
		maxAge := st.MaxAge.F() / 86400
		if age, ok := c.ageDays(st.FirstTime); ok && age+d.Limit.DaysTo.F() <= maxAge {
			return
		}
		never := d.Limit.DaysTo.F() > maxAge
		d.Limit.DaysTo = value.Unread(value.Days, value.Expires)
		if steady := value.Scale(value.Bytes, d.BytesPerDay, maxAge); steady.F() < st.MaxBytes.F() {
			d.Facts = append(d.Facts, value.F("stream.settles", "bytes", steady, "fraction", value.Div(value.Fraction, steady, st.MaxBytes)))
			if never {
				d.Limit.DaysTo = value.NA(value.Days, value.NoGrowth)
			}
		}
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
	if !value.Is(v.Phase, "Bound").True() {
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
	var used, caps, days, nominal []value.Value
	targets := strings.Split(k.Measure().Target, ",")
	// of several claims, one whose figure does not apply (a pending claim
	// has no capacity, a young one no growth yet) leaves the total not
	// known: Sum and Min pass over it
	part := func(v value.Value, na bool) value.Value {
		if len(targets) > 1 && na {
			return value.Unread(v.Kind, value.Partial)
		}
		return v
	}
	for _, t := range targets {
		v, l := c.s.Volume(strings.TrimSpace(t))
		if l != value.Found {
			// a claim not found makes the total partial, never a subtotal
			problem(d, "kube:pvcs", lookupProblem(l))
			used, caps, days = append(used, value.Unread(value.Bytes, l.Why())), append(caps, value.Unread(value.Bytes, l.Why())), append(days, value.Unread(value.Days, l.Why()))
			continue
		}
		used, caps, days, nominal = append(used, part(v.Used, v.Used.State == value.NotApplicable)), append(caps, part(v.Usable, v.Usable.State == value.NotApplicable)),
			append(days, part(v.DaysToFull, !value.Not(v.Nominal).True() || v.DaysToFull.State == value.NotApplicable && v.DaysToFull.Why != value.NoGrowth)), append(nominal, v.Nominal)
		c.volumeFacts(d, v)
	}
	d.Rows, d.RowsPerDay, d.BytesPerDay = value.NA(value.Count, ""), value.NA(value.PerDay, ""), value.NA(value.BytesDay, "")
	d.Bytes = value.Sum(value.Bytes, used...)
	d.Limit = limit(volumeLimit(nominal...), d.Bytes, value.Sum(value.Bytes, caps...), value.Min(value.Days, days...))
}

// storeVolume makes a store's own volume its limit; the dataset's size is
// the store's own, the fraction used is the volume's.
func (c *Collector) storeVolume(d *snapshot.Dataset, key string) {
	d.Problems = merge(d.Problems, c.inv.volProblems)
	if !c.inv.volumes {
		problem(d, "kube:pvcs", source.Inventory)
		return
	}
	v, l := c.s.Volume(key)
	if l != value.Found {
		problem(d, "kube:pvcs", lookupProblem(l))
		return
	}
	if _, ok := c.storePod(key); !ok {
		// the claim its name was given is one no pod, or more than one, holds
		problem(d, "kube:pods", source.Missing)
		return
	}
	c.volumeFacts(d, v)
	d.Limit = limit(volumeLimit(v.Nominal), v.Used, v.Usable, v.DaysToFull)
}

// volumeLimit is the kind of a volume limit: nominal when any of the
// volumes is (a host directory's size is the node's), not read when that
// is not known.
func volumeLimit(nominal ...value.Value) value.Value {
	return value.When(value.Or(nominal...), value.W("limit", "volume-nominal"), value.W("limit", "volume-capacity"))
}

// ---- observability stores

// storeScalar is one store's own aggregate: q aggregates "by (job,
// instance)" over the store's job, and the answer must be one series of
// that job (AggregateOf): another exporter of the metric, or a second
// instance, is not summed in.
// storeScalar reads one aggregate of a store's job, bound to the one
// instance the store's first read came from (Codex review 466 #2).
func (c *Collector) storeScalar(read, q, job string, k value.Kind) value.Value {
	v, _ := c.promQL(read, q)
	return v.PinnedAggregateOf(k, map[string]string{"job": job, "instance": ""}, c.pin(job))
}

// storeRate is what a store's counter grew by in a day. The counter is one
// process's: of one started in the day the increase is a part of the day,
// whatever was lost between its predecessor's last sample and its end. And
// its series are as many at both ends of the day as had any sample in it: a
// process drops none, so another count is a series that began in the day,
// one no longer read, or one written for a while under other labels (Codex
// review 591/2 #5, 591/3 #2, 591/4 #1).
func (c *Collector) storeRate(read, metric string, s store, k value.Kind) value.Value {
	sel := fmt.Sprintf("%s{job=%q}", metric, s.job)
	series := func(at, of string) value.Value {
		return c.storeScalar(read+at, "count by (job, instance) ("+of+")", s.job, value.Count)
	}
	whole := value.And(c.upADay(s), value.AtLeast(value.Agree(value.Count, series("-series", sel), series("-series-1d", sel+" offset 1d"),
		series("-series-day", "count_over_time("+sel+"[1d])")), 1))
	return value.When(whole, c.storeScalar(read, "sum by (job, instance) (increase("+sel+"[1d]))", s.job, k), value.Unread(k, value.Partial))
}

// upADay is the flag "the store has been one process for a day": what it
// took in over the day it still holds.
func (c *Collector) upADay(s store) value.Value {
	return c.reaches(value.UnixTime(c.storeScalar("promql:store-start", fmt.Sprintf("max by (job, instance) (process_start_time_seconds{job=%q})", s.job), s.job, value.Seconds)), 1)
}

// store is one observability store: the job its own metrics are scraped
// under, which is its Service's name, the port it answers on, and the claim its data is on. The pod that holds the claim is the store:
// every number of the dataset is that pod's.
type store struct {
	job, claim string
	port       int
}

const obsNS = "observability"

// promQL asks the metrics store, through the Service Collect proved to lead
// to its pod before the first of them and after the last. A store with no
// pod has no path, and nothing is asked.
func (c *Collector) promQL(read, q string) (*source.Vector, *source.Problem) {
	return c.src.PromQL(read, c.inv.metrics.Proxy(), q)
}

// scraped is the flag "the metrics store holds job's scrape of the time
// offset names": it reaches back that far, or it does not.
func (c *Collector) scraped(read, job, offset string) value.Value {
	v, p := c.promQL(read, fmt.Sprintf("count by (job) (up{job=%q}%s)", job, offset))
	if p != nil {
		return value.Unread(value.Flag, value.ReadFailed)
	}
	n := v.AggregateOf(value.Count, map[string]string{"job": job})
	if n.State == value.NotRead && n.Why == value.NoSample {
		return value.Bool(false)
	}
	return value.Positive(n)
}

var (
	vmStoreOf = store{job: vmJob, claim: obsNS + "/vmsingle-vmstack", port: 8428}
	vlStoreOf = store{job: vlJob, claim: obsNS + "/server-volume-victoria-logs-victoria-logs-single-server-0", port: 9428}
	vtStoreOf = store{job: vtJob, claim: obsNS + "/server-volume-victoria-traces-vt-single-server-0", port: 10428}
)

// pin is the instance a store job's metric reads must come from: the pod
// that holds the store's claim. When that pod is not known the pin matches
// nothing.
func (c *Collector) pin(job string) *source.Pin {
	for _, s := range []store{vmStoreOf, vlStoreOf, vtStoreOf} {
		if s.job != job {
			continue
		}
		p, _ := c.storePod(s.claim)
		return source.PinTo(p, s.port)
	}
	return source.PinTo(source.Pod{}, 0)
}

// keptSince is the flag "a store's volume is older than t": a store holds
// nothing from before the claim its data is on.
func (c *Collector) keptSince(s store, t time.Time) value.Value {
	v, l := c.s.Volume(s.claim)
	if l != value.Found {
		return value.Unread(value.Flag, l.Why())
	}
	return c.reaches(v.Created, time.Unix(c.src.At, 0).Sub(t).Hours()/24)
}

// through is one direct read of a store, asked through its Service while
// that is proven to lead to the pod that holds its claim and nowhere else.
// The answer is used only when, after it, the Service's endpoints have not
// changed and the pod of the name is still that pod: a StatefulSet gives a
// new pod the old one's name.
func through[T any](c *Collector, d *snapshot.Dataset, s store, read func(base string) (T, *source.Problem)) (T, bool) {
	var none T
	pod, ok := c.storePod(s.claim)
	if !ok {
		problem(d, "kube:store-pod", source.Missing)
		return none, false
	}
	at, p := c.src.EndpointOf("kube:store-endpoint", s.job, s.port, pod)
	if p != nil {
		return none, false
	}
	v, p := read(at.Proxy())
	if p != nil {
		return none, false
	}
	switch held := c.src.Held("kube:store-endpoint", at); {
	case value.Not(held).True():
		problem(d, "kube:store-endpoint", source.Moved)
		return none, false
	case !held.Known():
		return none, false // the read's own problem says why
	}
	switch same := c.src.Same("kube:store-pod", pod); {
	case value.Not(same).True():
		problem(d, "kube:store-pod", source.Mismatch)
		return none, false
	case !same.Known():
		return none, false // the read's own problem says why
	}
	return v, true
}

func (c *Collector) flag(d *snapshot.Dataset, job string) {
	v, _ := c.promQL("promql:retention-flag", fmt.Sprintf(`flag{name="retentionPeriod",job=%q}`, job))
	d.Facts = append(d.Facts, value.F("store.retention-flag", "flag", v.PinnedOneLabelOf("value", "duration-flag", map[string]string{"name": "retentionPeriod", "job": job}, c.pin(job))))
}

const (
	vmJob = "vmsingle-vmstack"
	vlJob = "victoria-logs-victoria-logs-single-server"
	vtJob = "victoria-traces-vt-single-server"
)

func (c *Collector) victoriaMetrics(d *snapshot.Dataset, k *contract.Contract) {
	d.Bytes = c.storeScalar("promql:vm-size", `sum by (job, instance) (vm_data_size_bytes{job="`+vmJob+`"})`, vmJob, value.Bytes)
	d.RowsPerDay = c.storeRate("promql:vm-rows", "vm_rows_added_to_storage_total", vmStoreOf, value.PerDay)
	d.BytesPerDay = value.NA(value.BytesDay, value.NotExposed)
	c.flag(d, vmJob)
	c.storeVolume(d, "observability/vmsingle-vmstack")
	// The series count over the last whole UTC day: today's is still filling.
	day := c.Now().UTC().Truncate(24*time.Hour).AddDate(0, 0, -1)
	d.Rows = value.Unread(value.Count, value.ReadFailed)
	// a claim older than the day may have been emptied since, and a store
	// may have been down or behind in it: the store's own scrape is there
	// from the day's first minutes and at each hour to its end, or the day
	// is a part
	hours, _ := c.promQL("promql:vm-held-hours", fmt.Sprintf("count_over_time((count by (job) (up{job=%q}))[1d:1h] @ %d)", vmJob, day.AddDate(0, 0, 1).Unix()))
	kept := value.And(c.keptSince(vmStoreOf, day), c.scraped("promql:vm-held", vmJob, fmt.Sprintf(" offset %ds", c.src.At-day.Unix())),
		value.AtLeast(hours.AggregateOf(value.Count, map[string]string{"job": vmJob}), 24))
	if !kept.True() {
		d.Rows = value.When(kept, d.Rows, value.Unread(value.Count, value.UnderADay))
		return
	}
	t, ok := through(c, d, vmStoreOf, func(base string) (*source.Doc, *source.Problem) {
		return c.src.RawJSON("vm-tsdb", base+"/api/v1/status/tsdb?topN=10&date="+day.Format("2006-01-02"))
	})
	if !ok {
		return
	}
	if !value.Is(t.Enum("status", "api.status"), "success").True() {
		problem(d, "vm-tsdb", source.Status)
		return
	}
	d.Rows = t.Num("data.totalSeries", value.Count)
	d.Facts = append(d.Facts, value.F("vm.series"))
	// Metric names are chosen by exporters: they go to the local log only.
	// The first row is the largest only if it says which metric it is
	// and no row of the ranking is larger or unreadable (entry 4 #5).
	// Every row must name its metric, once (entry 10 #4).
	rows := t.Items("data.seriesCountByMetricName")
	unique := source.IndexBy(rows, t.OK(), source.ByField("name"))
	identified := unique.Whole()
	for _, key := range unique.Keys() {
		if _, l := unique.Get(key); l != value.Found {
			identified = false
		}
	}
	var largest value.Value
	for i, x := range rows {
		n := x.Num("value", value.Count)
		named := c.src.LogText(x, "name", fmt.Sprintf("tsdb top metric %d", i+1), value.Format(n))
		switch {
		case !identified:
			largest = value.Unread(value.Count, value.Conflict)
		case !named:
			largest = value.Unread(value.Count, value.Missing)
		case i == 0:
			largest = n
		case !n.Known() && largest.Known():
			largest = value.Unread(value.Count, value.Partial)
		case largest.Known() && n.F() > largest.F():
			largest = value.Unread(value.Count, value.Conflict)
		}
	}
	if largest.Kind != "" {
		d.Facts = append(d.Facts, value.F("vm.largest-metric", "series", largest))
	}
}

func (c *Collector) victoriaLogs(d *snapshot.Dataset, k *contract.Contract) {
	d.Bytes = c.storeScalar("promql:vl-size", `sum by (job, instance) (vl_data_size_bytes{job="`+vlJob+`"})`, vlJob, value.Bytes)
	d.RowsPerDay = c.storeRate("promql:vl-rows", "vl_rows_ingested_total", vlStoreOf, value.PerDay)
	d.BytesPerDay = value.NA(value.BytesDay, value.NotExposed)
	d.Rows = value.NA(value.Count, value.NotExposed)
	d.Facts = append(d.Facts, value.F("store.ingest", "bytes", c.storeRate("promql:vl-ingest", "vl_bytes_ingested_total", vlStoreOf, value.BytesDay)),
		value.F("store.dropped", "rows", c.storeRate("promql:vl-dropped", "vl_rows_dropped_total", vlStoreOf, value.Count)))
	if t := c.storeScalar("promql:vl-oldest", `min by (job, instance) (vl_storage_log_min_timestamp_seconds{job="`+vlJob+`"})`, vlJob, value.Seconds); value.Positive(t).True() {
		d.Oldest = value.UnixTime(t)
	} else {
		d.Oldest = value.Unread(value.Time, t.Why)
	}
	c.flag(d, vlJob)
	c.storeVolume(d, "observability/server-volume-victoria-logs-victoria-logs-single-server-0")
	// Counted by pod and container, not by stream: a producer can put
	// anything in a stream label, and Vector writes namespace, pod and
	// container itself, from the API server's own metadata, after which it
	// copies only other fields out of a line (k8s/platform/vector
	// remap_logs). The query asks only for the register's namespaces, and
	// a line from another namespace means the filter was not applied: the
	// answer is refused, never counted (#9, P12).
	//
	// A line is a workload's when its pod is one the API server lists, the
	// container runs there, and one owner runs a container of that name
	// (and the workload is declared): the lines of a pod that is gone, of a
	// container not running, or of a name two owners share, are counted
	// and not named. A name alone would give a workload the lines of
	// whatever ran under its name earlier in the day (phase 1ma).
	scope := make([]string, len(c.Cfg.Scope))
	for i, ns := range c.Cfg.Scope {
		scope[i] = strconv.Quote(ns)
	}
	// Every pod's count, not the ten largest: a total of the largest ten is
	// no total. One more row than the bound means the answer was cut.
	q := fmt.Sprintf(`_time:1d namespace:in(%s) | stats by (namespace, pod, container) count() rows | limit %d`, strings.Join(scope, ", "), maxLogRows+1)
	// an old line alone does not say so: one sent late to an emptied store is
	// as old. The process that took the day's lines in is still the store.
	if !value.And(c.keptSince(vlStoreOf, time.Unix(c.src.At, 0).AddDate(0, 0, -1)), c.reaches(d.Oldest, 1), c.upADay(vlStoreOf)).True() {
		problem(d, "logsql:workloads", source.Partial) // it does not hold a day
		return
	}
	lines, ok := through(c, d, vlStoreOf, func(base string) ([]*source.Doc, *source.Problem) {
		return c.src.Lines("logsql:workloads", base+"/select/logsql/query?query="+url.QueryEscape(q))
	})
	if !ok {
		return
	}
	if len(lines) > maxLogRows {
		problem(d, "logsql:workloads", source.Partial)
		return
	}
	if len(lines) == 0 {
		// the store that answered runs in one of the register's own
		// namespaces (served), and a container running there writes logs:
		// a day without a line is a bad answer
		problem(d, "logsql:workloads", source.Empty)
		return
	}
	// each pod's container once: a repeated row, or one without a
	// namespace, pod or container, is not the answer to this query, and
	// none of it is used: a total with a disputed row in it is no total
	byPod := source.IndexBy(lines, true, source.ByJoined("namespace", "pod", "container"))
	if !byPod.Whole() {
		problem(d, "logsql:workloads", source.Shape)
		return
	}
	named, other := map[string][]value.Value{}, []value.Value{}
	words := map[string]value.Value{}
	for _, k := range byPod.Keys() {
		l, lk := byPod.Get(k)
		if lk != value.Found {
			problem(d, "logsql:workloads", source.Ambiguous)
			return
		}
		ns, rest, _ := strings.Cut(k, "/")
		if !c.inScope(ns) {
			problem(d, "logsql:workloads", source.Mismatch)
			return
		}
		_, ct, _ := strings.Cut(rest, "/")
		wk := ns + "/" + ct
		n := l.NumText("rows", value.Count)
		w := l.JoinedName(c.names, value.NWorkload, "", "namespace", "container")
		_, listed := c.inv.logPods[k]
		if !listed || !onlyRunningOwner(c.inv.running[wk]) || w.State != value.Measured {
			other = append(other, n)
			continue
		}
		named[wk], words[wk] = append(named[wk], n), w
	}
	wks := make([]string, 0, len(named))
	for wk := range named {
		wks = append(wks, wk)
	}
	sort.Strings(wks)
	for _, wk := range wks {
		d.Facts = append(d.Facts, value.F("log.workload", "workload", words[wk], "lines", value.Sum(value.Count, named[wk]...)))
	}
	if len(other) > 0 {
		d.Facts = append(d.Facts, value.F("log.other", "lines", value.Sum(value.Count, other...)))
	}
}

// maxLogRows bounds the pods and containers one day's log answer may hold:
// the scope runs some 60 pods, and its CronJobs start a few hundred a day.
const maxLogRows = 5000

// onlyRunningOwner reports whether exactly one owner may run the
// container, and it runs.
func onlyRunningOwner(owners map[string]bool) bool {
	if len(owners) != 1 {
		return false
	}
	for _, runs := range owners {
		return runs
	}
	return false
}

// vtSeries is what the recipe reads of the traces store's own metrics.
var vtSeries = []string{"flag", "process_start_time_seconds", "vt_bytes_ingested_total", "vt_compressed_data_size_bytes",
	"vt_data_size_bytes", "vt_max_disk_space_usage_bytes", "vt_rows_dropped_total", "vt_rows_ingested_total"}

func (c *Collector) victoriaTraces(d *snapshot.Dataset, k *contract.Contract) {
	d.Rows = value.NA(value.Count, value.NotExposed)
	d.BytesPerDay = value.NA(value.BytesDay, value.NotExposed)
	// the metrics store's scrape of the pod that holds the store's claim:
	// sessions have no path to the store itself, which holds the traces
	// (data-estate phase 3zu)
	if _, ok := c.storePod(vtStoreOf.claim); !ok {
		problem(d, "kube:store-pod", source.Missing) // no one pod's metrics are the store's
		return
	}
	fs, p := c.src.Scraped("promql:vt-store", c.inv.metrics.Proxy(), vtJob, c.pin(vtJob), vtSeries...)
	if p != nil {
		return
	}
	// An address is used again, and a set's pod has its predecessor's name:
	// samples of a process older than the pod are the pod's before it
	// (Codex review 650/4 #2). A sample can be as old as the lookback, so a
	// process younger than that is not told from the one before it, nor its
	// volume from the last (650/18 #1): a later run reads it.
	since := fs.Sum("process_start_time_seconds", "", "", value.Seconds)
	start := value.UnixTime(since)
	began, ran := start.Time()
	made, ok := c.inv.holders[vtStoreOf.claim][0].Time("metadata.creationTimestamp").Time()
	switch {
	case !since.Known():
		return // the sum's own problem says why
	case !ran:
		problem(d, "promql:vt-store", source.Shape) // a number that is no time
		return
	case !ok || began.Before(made) || !c.reaches(start, 0).True():
		problem(d, "promql:vt-store", source.Mismatch)
		return
	}
	d.Bytes = fs.Sum("vt_data_size_bytes", "type", "", value.Bytes, "indexdb", "storage")
	const otlp = "opentelemetry"
	// hours are not a day
	if upDays, ok := c.ageDays(start); ok && c.reaches(start, 1).True() {
		up := value.Of(value.Days, upDays)
		d.RowsPerDay = value.As(value.Div(value.PerDay, fs.Sum("vt_rows_ingested_total", "type", otlp, value.Count), up), value.Estimate, value.SinceStart)
		d.Facts = append(d.Facts,
			value.F("store.ingest", "bytes", value.As(value.Div(value.BytesDay, fs.Sum("vt_bytes_ingested_total", "type", otlp, value.Bytes), up), value.Estimate, value.SinceStart)),
			value.F("store.since-start", "days", up))
	} else {
		d.RowsPerDay = value.Unread(value.PerDay, value.UnderADay)
	}
	d.Facts = append(d.Facts, value.F("store.dropped-start", "rows", fs.Sum("vt_rows_dropped_total", "reason", "", value.Count, "debug", "too_many_fields", "too_big_timestamp", "too_small_timestamp")))
	keeps := fs.LabelWord("flag", map[string]string{"name": "retentionPeriod"}, "value", "duration-flag")
	if !keeps.Known() {
		problem(d, "promql:vt-store", source.Shape) // it has the flag once, with a value
	}
	d.Facts = append(d.Facts, value.F("store.retention-flag", "flag", keeps))
	c.storeVolume(d, "observability/server-volume-victoria-traces-vt-single-server-0")
	// The store's own disk cap binds before the volume's: report against it.
	// It is held against what the store has on disk, index, small and big
	// parts; the parts still in memory are in its size and not in this
	// (Codex review 591/3 #7). The cap in force is a metric, written only
	// when there is one; without it, neither flag may set one.
	size := func(metric, of string) value.Value { return fs.Sum(metric, "type", of, value.Bytes, of) }
	disk := value.Sum(value.Bytes, size("vt_data_size_bytes", "indexdb"),
		size("vt_compressed_data_size_bytes", "storage/small"), size("vt_compressed_data_size_bytes", "storage/big"))
	asked := func(flag string) value.Value {
		return value.Positive(fs.LabelBytes("flag", map[string]string{"name": flag}, "value"))
	}
	switch capB := fs.SumOrNone("vt_max_disk_space_usage_bytes", "path", value.Bytes); {
	case capB.Known():
		d.Limit = limit(value.W("limit", "store-disk-cap"), disk, capB, value.NA(value.Days, value.NotExposed))
		if !d.Limit.AtCap.True() {
			d.Facts = append(d.Facts, value.F("days-to-cap.no-proj"))
		}
	case capB.State == value.NotApplicable && value.Not(value.Or(asked("retention.maxDiskSpaceUsageBytes"), asked("retention.maxDiskUsagePercent"))).True():
		d.Facts = append(d.Facts, value.F("store.cap-unset"))
	default:
		// which of the two limits binds is not known, so neither is stated
		problem(d, "promql:vt-store", source.Shape)
		d.Limit = limit(value.UnreadWord("limit", value.Missing), disk, value.Unread(value.Bytes, value.Missing), value.Unread(value.Days, value.Missing))
	}
}

// ---- backups and jobs

func (c *Collector) cnpgBackup(d *snapshot.Dataset, k *contract.Contract) {
	ns, cluster, _ := strings.Cut(k.Measure().Target, "/")
	d.RowsPerDay, d.BytesPerDay, d.Bytes = value.NA(value.PerDay, ""), value.NA(value.BytesDay, ""), value.NA(value.Bytes, value.NotExposed)
	// A Backup is this Cluster's only if it was made after the Cluster
	// was: one of the same cluster name made before it belongs to an
	// earlier Cluster deleted and created again, and recovers nothing of
	// this one (Codex review 345 #8). Creation times have second
	// precision, so one made in the Cluster's own second, or one whose
	// creation or Cluster cannot be read, is of no known incarnation, and
	// the counts and the last success are not known (Codex review 466 #4).
	cl, clp := c.src.KubeGet("kube:cnpg-cluster", source.CNPGClusters, ns, cluster)
	var born time.Time
	bornOK := false
	if clp == nil {
		cl.At("status") // a Cluster the operator has not reconciled is no answer
		born, bornOK = cl.Time("metadata.creationTimestamp").Time()
	}
	bs, p := c.src.Kube("kube:backups", source.CNPGBackups, ns)
	var completed []value.Value
	if p == nil {
		named, whole := source.Filter(bs.Items("items"), "spec.cluster.name", cluster)
		whole = whole && bs.OK()
		var mine []*source.Doc
		for _, b := range named {
			// which Cluster a Backup is of is decided by when it ran, when
			// that is known: one made for an earlier Cluster of the name and
			// run after this one was made read this one (Codex review 466
			// entry 10 #2). One that never ran is judged by its creation.
			made := b.Time("metadata.creationTimestamp")
			ran := b.OptTime("status.startedAt")
			at, ok := ran.Time()
			if ran.State == value.NotApplicable {
				at, ok = made.Time()
			}
			switch {
			case !bornOK || !ok || at.Equal(born):
				whole = false
			case at.Before(born):
				if ran.State == value.NotApplicable && !value.Is(b.OptEnum("status.phase", "backup.phase"), "failed").True() {
					// never run, and not said to have failed: it may yet
					// run, against this Cluster
					whole = false
					break
				}
				continue // an earlier Cluster's
			}
			mine = append(mine, b)
		}
		// a backup is what its backupId names in the object store: two
		// completed Backup objects of one id are one backup listed twice,
		// and a completed one without an id cannot be told from another
		var done []*source.Doc
		for _, b := range mine {
			if value.Is(b.OptEnum("status.phase", "backup.phase"), "completed").True() {
				done = append(done, b)
			}
		}
		ids := source.IndexBy(done, bs.OK(), source.ByField("status.backupId"))
		if len(ids.Keys()) != len(done) {
			whole = false
			problem(d, "kube:backups", source.Ambiguous)
		}
		counts, other := map[string]int{}, 0
		for _, b := range mine {
			ph := b.OptEnum("status.phase", "backup.phase")
			if ph.Known() {
				counts[ph.Text]++
			} else {
				other++ // no phase yet, or one outside CloudNativePG's
			}
			if ph.State == value.NotRead {
				// a phase that cannot be read may be completed
				completed = append(completed, value.Unread(value.Time, ph.Why))
			}
			if ph.State == value.NotApplicable && (b.OptTime("status.startedAt").State != value.NotApplicable || b.OptTime("status.stoppedAt").State != value.NotApplicable) {
				// CloudNativePG leaves the phase out of a Backup it has not
				// started: one that ran without a phase may be completed
				completed = append(completed, value.Unread(value.Time, value.Missing))
			}
			if value.Is(ph, "completed").True() {
				completed = append(completed, b.Time("status.stoppedAt"))
			}
		}
		d.Rows = value.CountOf(len(mine), whole, -1)
		if !whole {
			// a Backup that could not be read may be any phase
			counts, other = nil, 0
			completed = append(completed, value.Unread(value.Time, value.Partial))
		}
		for _, ph := range value.Words["backup.phase"] {
			if counts[ph] > 0 {
				d.Facts = append(d.Facts, value.F("backup.phase", "count", value.Of(value.Count, float64(counts[ph])), "phase", value.W("backup.phase", ph)))
			}
		}
		if other > 0 {
			d.Facts = append(d.Facts, value.F("backup.other-phase", "count", value.Of(value.Count, float64(other))))
		}
	} else {
		completed = append(completed, value.Unread(value.Time, value.ReadFailed))
	}
	if clp != nil {
		d.LastSuccess, d.Oldest = value.Unread(value.Time, value.ReadFailed), value.Unread(value.Time, value.ReadFailed)
		return
	}
	// The Cluster records the last success even when the Backup object is
	// gone; the newest completed object counts too.
	// A Cluster with no status has said nothing: not "never".
	if d.LastSuccess = value.Unread(value.Time, value.Missing); cl.OK() {
		d.LastSuccess = value.Latest(append(completed, cl.OptTime("status.lastSuccessfulBackup"))...)
	}
	if d.LastSuccess.State == value.NotApplicable {
		d.Facts = append(d.Facts, value.F("last-success.never"))
	}
	// absent status is no answer (above), not a cluster with no
	// recoverability point yet
	if cl.OK() {
		d.Oldest = cl.OptTime("status.firstRecoverabilityPoint")
	} else {
		d.Oldest = value.Unread(value.Time, value.Missing)
	}
	if lf := cl.OptTime("status.lastFailedBackup"); lf.Known() {
		d.Facts = append(d.Facts, value.F("backup.last-failed", "time", lf))
	}
	d.Facts = append(d.Facts, value.F("backup.archiving", "working", cl.Condition("status.conditions", "ContinuousArchiving")))
	sbs, p := c.src.Kube("kube:scheduled-backups", source.CNPGScheduled, ns)
	if p != nil {
		return
	}
	// A schedule that cannot be read, or a list not read whole, is a
	// suspension not known, not a schedule running: the fact is published
	// unless every schedule of the cluster is known not suspended (Codex
	// review 466 R13 sweep).
	mine, whole := source.Filter(sbs.Items("items"), "spec.cluster.name", cluster)
	var suspended []value.Value
	if !whole || !sbs.OK() {
		suspended = append(suspended, value.Unread(value.Flag, value.Partial))
	}
	for _, sb := range mine {
		// CloudNativePG finds a schedule's Cluster by name, so one a person
		// made is this Cluster's whatever its age. One an earlier Cluster of
		// the name owns is on its way out with it.
		suspended = append(suspended, value.And(value.Not(source.OfEarlier(sb, cl)), sb.OptFlag("spec.suspend", false)))
	}
	if any := value.Or(suspended...); !any.Known() || any.True() {
		d.Facts = append(d.Facts, value.F("backup.suspended", "suspended", any))
	}
}

func (c *Collector) cronJob(d *snapshot.Dataset, k *contract.Contract) {
	ns, name, _ := strings.Cut(k.Measure().Target, "/")
	d.Rows, d.RowsPerDay, d.Bytes, d.BytesPerDay = value.NA(value.Count, ""), value.NA(value.PerDay, ""), value.NA(value.Bytes, ""), value.NA(value.BytesDay, "")
	cj, p := c.src.KubeGet("kube:cronjob", source.CronJobs, ns, name)
	if p != nil {
		d.LastSuccess = value.Unread(value.Time, value.ReadFailed)
		return
	}
	d.LastSuccess = cj.OptTime("status.lastSuccessfulTime")
	if d.LastSuccess.State == value.NotApplicable {
		d.Facts = append(d.Facts, value.F("last-success.never"))
	}
	d.Facts = append(d.Facts, value.F("cron.schedule", "schedule", cj.Word("spec.schedule", "cron"), "last", cj.OptTime("status.lastScheduleTime")))
	if cj.OptFlag("spec.suspend", false).True() {
		d.Facts = append(d.Facts, value.F("cron.suspended"))
	}
	jobs, p := c.src.Kube("kube:jobs", source.Jobs, ns)
	if p != nil {
		return
	}
	// A Job is this CronJob's when its controller reference carries the
	// CronJob's kind, name and uid: a Job left by an earlier CronJob of the
	// same name is not (brief P2).
	var newest *source.Doc
	var newestT time.Time
	tie, unsure := false, false
	for _, j := range jobs.Items("items") {
		switch owned := source.ControlledBy(j, cj); {
		case !owned.Known():
			unsure = true
			continue
		case !owned.True():
			continue
		}
		t, ok := j.Time("metadata.creationTimestamp").Time()
		switch {
		case !ok:
			unsure = true
		case newest == nil || t.After(newestT):
			newest, newestT, tie = j, t, false
		case t.Equal(newestT):
			tie = true
		}
	}
	switch {
	case !jobs.OK() || !cj.OK() || unsure:
		// a Job that could not be read may be the newest
		d.Facts = append(d.Facts, value.F("cron.latest", "run", value.UnreadWord("cron.run", value.Partial)))
	case tie:
		d.Facts = append(d.Facts, value.F("cron.latest", "run", value.UnreadWord("cron.run", value.Conflict)))
	default:
		d.Facts = append(d.Facts, value.F("cron.latest", "run", jobRun(newest)))
	}
}

// jobRun is a Job's outcome from its own evidence (brief P5): succeeded
// only from a Complete condition that is True, failed only from a Failed
// one, running only from active pods; two of them proven is a conflict
// (Kubernetes adds a terminal condition only after the pods end, K7), and
// unfinished needs all three known false.
func jobRun(j *source.Doc) value.Value {
	if j == nil {
		return value.W("cron.run", "none")
	}
	// The Job controller writes a status object on every Job it has seen;
	// without one nothing is known of the run.
	j.At("status")
	run := value.Decide("cron.run", "unfinished",
		value.Rule{Word: "succeeded", When: j.OptCondition("status.conditions", "Complete")},
		value.Rule{Word: "failed", When: j.OptCondition("status.conditions", "Failed")},
		value.Rule{Word: "running", When: value.Positive(j.OptNum("status.active", value.Count, value.Of(value.Count, 0)))})
	if !j.OK() {
		return value.UnreadWord("cron.run", value.Missing)
	}
	return run
}

// etcdSnap is one ready recovery point.
type etcdSnap struct {
	node, loc, bytes, at value.Value
}

func (c *Collector) etcdSnapshots(d *snapshot.Dataset, k *contract.Contract) {
	d.RowsPerDay, d.BytesPerDay = value.NA(value.PerDay, ""), value.NA(value.BytesDay, "")
	// Each recovery point is one object: the read refuses a repeated name.
	fs, p := c.src.Kube("kube:etcd-snapshots", source.EtcdSnapshotFiles, "")
	if p != nil {
		why := value.ReadFailed
		if p.Kind == source.Ambiguous {
			why = value.Conflict
		}
		d.Rows, d.Bytes, d.LastSuccess = value.Unread(value.Count, why), value.Unread(value.Bytes, why), value.Unread(value.Time, why)
		return
	}
	// Ready is the object's own word for a usable snapshot: a failed or
	// unfinished one is no recovery point, and one that does not say makes
	// the count not known.
	var snaps []etcdSnap
	var ready, notReady []value.Value
	var readyFiles []*source.Doc
	for _, f := range fs.Items("items") {
		r := f.Flag("status.readyToUse")
		ready, notReady = append(ready, r), append(notReady, value.Not(r))
		if !r.True() {
			continue
		}
		readyFiles = append(readyFiles, f)
		snaps = append(snaps, etcdSnap{node: f.Name(c.names, value.NNode, "spec.nodeName", ""), loc: f.Scheme("spec.location"),
			bytes: f.Quantity("status.size"), at: f.Time("status.creationTime")})
	}
	var all, times []value.Value
	for _, s := range snaps {
		all, times = append(all, s.bytes), append(times, s.at)
	}
	d.Rows, d.Bytes = value.CountTrue(ready...), value.Sum(value.Bytes, all...)
	d.LastSuccess = value.Latest(times...)
	// A ready file's identity (source.SnapshotFile): two objects naming
	// one file are one recovery point, listed twice (Codex review 345 #8),
	// so the count and the bytes are not known. A failed attempt is no
	// recovery point and K3s may record it with no location: it is
	// counted under not ready, not keyed (Codex review 466 #1).
	byLoc := source.IndexBy(readyFiles, fs.OK(), source.SnapshotFile)
	for _, l := range byLoc.Keys() {
		if _, lk := byLoc.Get(l); lk == value.Ambiguous {
			d.Rows, d.Bytes = value.Unread(value.Count, value.Conflict), value.Unread(value.Bytes, value.Conflict)
		}
	}
	if !byLoc.Whole() {
		d.Rows = value.Unread(value.Count, value.Missing)
	}
	if !fs.OK() || !d.Rows.Known() {
		// a snapshot file that could not be read may be the newest, or ready
		d.Rows, d.Bytes, d.LastSuccess = value.Unread(value.Count, value.Partial), value.Unread(value.Bytes, value.Partial), value.Unread(value.Time, value.Partial)
		return
	}
	if d.LastSuccess.State == value.NotApplicable {
		d.Facts = append(d.Facts, value.F("last-success.none"))
	}
	// A node's own retention counts its local copies; a node the
	// repository does not declare is counted, not named.
	byNode := map[string][]etcdSnap{}
	unknown := 0
	for _, s := range snaps {
		switch {
		case !value.Is(s.loc, "local").True():
		case s.node.Known():
			byNode[s.node.Text] = append(byNode[s.node.Text], s)
		default:
			unknown++
		}
	}
	nodes := make([]string, 0, len(byNode))
	for n := range byNode {
		nodes = append(nodes, n)
	}
	sort.Strings(nodes)
	for _, n := range nodes {
		var bytes, at []value.Value
		for _, s := range byNode[n] {
			bytes, at = append(bytes, s.bytes), append(at, s.at)
		}
		d.Facts = append(d.Facts, value.F("etcd.node", "node", c.names.N(value.NNode, n, ""), "count", value.CountOf(len(byNode[n]), true, -1),
			"bytes", value.Sum(value.Bytes, bytes...), "newest", value.Latest(at...)))
	}
	if unknown > 0 {
		d.Facts = append(d.Facts, value.F("etcd.unknown-node", "count", value.Of(value.Count, float64(unknown))))
	}
	for _, l := range value.Words["snapshot.location"] {
		var bytes []value.Value
		for _, s := range snaps {
			if value.Is(s.loc, l).True() {
				bytes = append(bytes, s.bytes)
			}
		}
		if len(bytes) > 0 {
			d.Facts = append(d.Facts, value.F("etcd.location", "location", value.W("snapshot.location", l),
				"count", value.CountOf(len(bytes), true, -1), "bytes", value.Sum(value.Bytes, bytes...)))
		}
	}
	if n := value.CountTrue(notReady...); value.Positive(n).True() {
		d.Facts = append(d.Facts, value.F("etcd.not-ready", "count", n))
	}
}

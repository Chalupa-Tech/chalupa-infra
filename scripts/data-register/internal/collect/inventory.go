package collect

import (
	"fmt"
	"slices"
	"sort"
	"strings"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/snapshot"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/source"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

// inventory is what the shared lists gave the recipes.
type inventory struct {
	compr     map[string]compression // hypertable -> compression stats
	chunks    map[string]chunkSpan   // hypertable -> compressed chunks' bytes and span
	matByCA   map[string]string      // cagg -> materialization hypertable
	workloads map[string]bool        // namespace/container of running or pending pods
	owners    map[string]string      // namespace/claim -> owner Kind/name
	volumes   bool                   // the volume list was read
	// volProblems are the problems of every read the volume table was
	// built from; each dataset measured from a volume carries them.
	volProblems []source.Problem
	nodes       bool
	catalog     bool
}

type compression struct {
	chunks, compressed, before, after value.Value
}

type chunkSpan struct{ bytes, days value.Value }

// ---- streams

type jszCopy struct {
	server string
	d      *source.Doc
}

// readStreams reads every server's /jsz. Each server reports its own copy;
// a follower can lag, so a stream's counts come from the report of the
// server that says it leads, and each consumer's from its own leader's. A
// replicated stream no server claims to lead gets provisional counts.
func (c *Collector) readStreams() error {
	by := map[string][]jszCopy{}
	var order []string
	for _, srv := range c.Cfg.JSZ {
		d, p := c.src.RawJSON("jsz", srv.Path)
		if p != nil {
			return fmt.Errorf("%s", p.Words())
		}
		d.Str("server_id")
		accts := d.Items("account_details")
		if len(accts) == 0 && len(d.Problems()) == 0 {
			return fmt.Errorf("jsz: a server reported no JetStream account")
		}
		for _, a := range accts {
			for _, s := range a.OptItems("stream_detail") {
				name, ok := s.Str("name")
				if !ok {
					continue
				}
				if by[name] == nil {
					order = append(order, name)
				}
				by[name] = append(by[name], jszCopy{srv.Server, s})
			}
		}
		if ps := d.Problems(); len(ps) > 0 {
			for _, l := range d.Detail() {
				c.logf("jsz: %s", l)
			}
			return fmt.Errorf("%s", ps[0].Words())
		}
	}
	if len(order) == 0 {
		return fmt.Errorf("/jsz listed no stream")
	}
	mark := c.src.Mark()
	sort.Strings(order)
	for _, name := range order {
		c.s.Streams = append(c.s.Streams, c.stream(name, by[name]))
	}
	if ps := c.src.ProblemsSince(mark); len(ps) > 0 {
		return fmt.Errorf("%s", ps[0].Words())
	}
	return nil
}

// leaderOf finds the one copy whose server reports itself the leader. The
// servers are read one after another, so a leadership change between reads
// can give two self-reports, or copies naming different leaders: then no
// copy is authoritative and conflict is true.
func leaderOf(copies []jszCopy, pick func(*source.Doc) *source.Doc) (doc *source.Doc, server string, conflict bool) {
	named := map[string]bool{}
	for _, r := range copies {
		x := pick(r.d)
		if x == nil {
			continue
		}
		l, _ := x.OptStr("cluster.leader")
		if l == "" {
			continue
		}
		named[l] = true
		if l == r.server {
			if doc != nil {
				conflict = true
			}
			doc, server = x, r.server
		}
	}
	if conflict || len(named) > 1 {
		return nil, "", true
	}
	return doc, server, false
}

func (c *Collector) stream(name string, copies []jszCopy) snapshot.Stream {
	s, from, conflict := leaderOf(copies, func(d *source.Doc) *source.Doc { return d })
	replicas, _ := copies[0].d.Int("config.num_replicas")
	prov := false
	switch {
	case conflict:
		s = copies[0].d // configuration only: counts are not read
	case s != nil:
	case len(copies) == 1 && replicas <= 1:
		// A single copy is the stream, unless it names another server as
		// the leader.
		s = copies[0].d
		if l, _ := s.OptStr("cluster.leader"); l != "" && l != copies[0].server {
			prov = true
		}
	default:
		s, prov = copies[0].d, true
	}
	count := func(path string, k value.Kind) value.Value {
		v := s.Num(path, k)
		switch {
		case conflict:
			return value.Unread(k, value.Conflict)
		case prov && v.Known():
			return value.Prov(k, v.F())
		}
		return v
	}
	if !c.names.N(value.NStream, name, "").Known() {
		c.logf("stream %q: no contract declares it; its name is withheld from measured.json", name)
	}
	st := snapshot.Stream{
		Name:      c.names.N(value.NStream, name, ""),
		Retention: s.Word("config.retention", "stream.retention"),
		Discard:   s.Word("config.discard", "stream.discard"),
		Replicas:  s.Num("config.num_replicas", value.Count),
		Messages:  count("state.messages", value.Count),
		Bytes:     count("state.bytes", value.Bytes),
		FirstTime: s.Time("state.first_ts"),
		Leader:    value.UnreadName(value.NServer, value.Follower),
	}
	if conflict {
		st.Leader, st.FirstTime = value.UnreadName(value.NServer, value.Conflict), value.Unread(value.Time, value.Conflict)
	}
	var subs []value.Value
	for _, x := range s.OptItems("config.subjects") {
		subs = append(subs, x.SelfName(c.names, value.NSubject, name))
	}
	st.Subjects = value.ListOf(subs...)
	if ns, ok := s.Int("config.max_age"); ok {
		if ns <= 0 {
			st.MaxAge = value.NA(value.Seconds, value.Empty)
		} else {
			st.MaxAge = value.Of(value.Seconds, float64(ns)/1e9)
		}
	} else {
		st.MaxAge = value.Unread(value.Seconds, value.Missing)
	}
	if b, ok := s.Int("config.max_bytes"); ok {
		if b <= 0 {
			st.MaxBytes = value.NA(value.Bytes, value.Empty)
		} else {
			st.MaxBytes = value.Of(value.Bytes, float64(b))
		}
	} else {
		st.MaxBytes = value.Unread(value.Bytes, value.Missing)
	}
	st.ReplicasCurrent, st.ReplicasTotal = value.NA(value.Count, ""), value.NA(value.Count, "")
	if from != "" {
		st.Leader = c.names.N(value.NServer, from, "")
		if reps := s.OptItems("cluster.replicas"); len(reps) > 0 {
			// The leader's report lists the followers; the leader is current.
			cur := 1
			for _, r := range reps {
				current, _ := r.OptBool("current")
				offline, _ := r.OptBool("offline")
				if current && !offline {
					cur++
				}
			}
			st.ReplicasCurrent, st.ReplicasTotal = value.Of(value.Count, float64(cur)), value.Of(value.Count, float64(1+len(reps)))
		}
	}
	for _, k := range s.OptItems("consumer_detail") {
		cname, ok := k.Str("name")
		if !ok {
			continue
		}
		kk, _, kconflict := leaderOf(copies, func(d *source.Doc) *source.Doc {
			for _, x := range d.OptItems("consumer_detail") {
				if n, _ := x.Str("name"); n == cname {
					return x
				}
			}
			return nil
		})
		kprov := false
		if kk == nil {
			kk = k
			kprov = replicas > 1 || len(copies) > 1
		}
		cnt := func(path string) value.Value {
			v := kk.Num(path, value.Count)
			switch {
			case kconflict || conflict:
				return value.Unread(value.Count, value.Conflict)
			case kprov && v.Known():
				return value.Prov(value.Count, v.F())
			}
			return v
		}
		durable, _ := kk.OptStr("config.durable_name")
		kind := "ephemeral"
		if durable != "" {
			kind = "durable"
		}
		var filters []value.Value
		if f, _ := kk.OptStr("config.filter_subject"); f != "" {
			filters = append(filters, c.names.N(value.NSubject, f, name))
		}
		for _, x := range kk.OptItems("config.filter_subjects") {
			filters = append(filters, x.SelfName(c.names, value.NSubject, name))
		}
		paused, _ := kk.OptBool("paused")
		last := kk.OptTime("delivered.last_active")
		if kconflict || conflict {
			last = value.Unread(value.Time, value.Conflict)
		}
		st.Consumers = append(st.Consumers, snapshot.Consumer{
			Name: c.names.N(value.NConsumer, cname, name), Kind: value.W("consumer.kind", kind),
			Filters: value.ListOf(filters...), Pending: cnt("num_pending"), AckPending: cnt("num_ack_pending"),
			LastActive: last, Paused: value.Bool(paused),
		})
	}
	return st
}

// ---- database

// readCatalog reads every relation, the TimescaleDB jobs, the continuous
// aggregates and the compression stats. Intervals are turned into seconds
// by PostgreSQL itself, so "1.5 days" and "1 day 12:00:00" are one value.
func (c *Collector) readCatalog() error {
	mark := c.src.Mark()
	d, p := c.src.Query("sql:catalog", c.Cfg.DB, "", `
with ht as (select format('%I.%I', hypertable_schema, hypertable_name)::regclass as oid from timescaledb_information.hypertables),
ca as (select view_schema, view_name, format('%I.%I', materialization_hypertable_schema, materialization_hypertable_name)::regclass as mat
       from timescaledb_information.continuous_aggregates)
select n.nspname || '.' || c.relname as name,
       case when c.oid in (select oid from ht) then 'hypertable'
            when ca.mat is not null then 'cagg'
            when c.relkind = 'v' then 'view'
            when c.relkind = 'm' then 'matview'
            when c.relkind = 'f' then 'foreign'
            else 'table' end as kind,
       case when c.oid in (select oid from ht) then public.hypertable_size(c.oid::regclass)
            when ca.mat is not null then public.hypertable_size(ca.mat)
            else pg_total_relation_size(c.oid) end as bytes,
       case when c.oid in (select oid from ht) then public.approximate_row_count(c.oid::regclass)
            when c.relkind in ('r', 'p') then c.reltuples::bigint end as rows,
       c.relrowsecurity as rls
from pg_class c
join pg_namespace n on n.oid = c.relnamespace
left join ca on ca.view_schema = n.nspname and ca.view_name = c.relname
where c.relkind in ('r', 'v', 'm', 'p', 'f')
  and n.nspname not in ('information_schema', 'timescaledb_information', 'timescaledb_experimental')
  and n.nspname !~ '^(pg_|_timescaledb_)'
order by 1`)
	if p != nil {
		return fmt.Errorf("%s", p.Words())
	}
	for _, r := range d.Elems() {
		rel := snapshot.Relation{
			Kind:  r.Word("kind", "relation.kind"),
			Bytes: r.Num("bytes", value.Bytes),
		}
		if n, ok := r.Str("name"); ok {
			rel.Name = c.names.N(value.NRelation, n, "")
			if !rel.Name.Known() {
				c.logf("relation %q: no contract or catalog declares it; its name is withheld from measured.json", n)
			}
		}
		rls, _ := r.Bool("rls")
		rel.RowSecurity = value.Bool(rls)
		switch {
		case !r.Has("rows"):
			rel.Rows = value.NA(value.Count, "")
		default:
			if n, ok := r.Int("rows"); !ok {
				rel.Rows = value.Unread(value.Count, value.Missing)
			} else if n < 0 {
				// reltuples is -1 on a table never analyzed: unknown, not 0.
				rel.Rows = value.Unread(value.Count, value.NotAnalyzed)
			} else {
				rel.Rows = value.Est(value.Count, float64(n), value.PlannerStats)
			}
		}
		c.s.Relations = append(c.s.Relations, rel)
	}
	if len(c.s.Relations) == 0 {
		return fmt.Errorf("no relations")
	}

	jobs, p := c.src.Query("sql:jobs", c.Cfg.DB, "", `
select j.job_id as id, j.proc_schema as schema, j.proc_name as proc,
       j.hypertable_schema || '.' || j.hypertable_name as hypertable,
       extract(epoch from j.schedule_interval) as every,
       j.scheduled as scheduled, coalesce(s.next_start = 'infinity'::timestamptz, false) as never,
       to_char(s.last_successful_finish at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"') as last_success,
       s.last_run_status as last_status, coalesce(s.total_failures, 0) as failures,
       case when j.proc_schema = '_timescaledb_functions' then
         coalesce((select jsonb_object_agg(k, extract(epoch from (j.config ->> k)::interval))
            from unnest(array['drop_after', 'drop_created_before', 'compress_after', 'compress_created_before', 'start_offset', 'end_offset', 'max_runtime']) k
           where jsonb_typeof(j.config -> k) = 'string' and pg_input_is_valid(j.config ->> k, 'interval')), '{}'::jsonb) end as settings,
       case when j.proc_schema = '_timescaledb_functions' then
         coalesce((select jsonb_agg(k order by k)
            from unnest(array['drop_after', 'drop_created_before', 'compress_after', 'compress_created_before', 'start_offset', 'end_offset', 'max_runtime']) k
           where j.config ? k), '[]'::jsonb) end as setting_keys
from timescaledb_information.jobs j left join timescaledb_information.job_stats s using (job_id)
order by 1`)
	if p != nil {
		return fmt.Errorf("%s", p.Words())
	}
	for _, r := range jobs.Elems() {
		c.s.Jobs = append(c.s.Jobs, c.job(r))
	}

	cas, p := c.src.Query("sql:caggs", c.Cfg.DB, "", `select view_schema || '.' || view_name as view,
       materialization_hypertable_schema || '.' || materialization_hypertable_name as mat
from timescaledb_information.continuous_aggregates`)
	if p != nil {
		return fmt.Errorf("%s", p.Words())
	}
	c.inv.matByCA = map[string]string{}
	for _, r := range cas.Elems() {
		v, ok1 := r.Str("view")
		m, ok2 := r.Str("mat")
		if ok1 && ok2 {
			c.inv.matByCA[v] = m
		}
	}

	// The stats function returns a row only for a hypertable with
	// compression enabled; its byte totals are null until a chunk is
	// compressed, which PostgreSQL turns into 0 here.
	cs, p := c.src.Query("sql:compression", c.Cfg.DB, "", `
select format('%s.%s', h.hypertable_schema, h.hypertable_name) as ht, coalesce(s.total_chunks, 0) as chunks,
       coalesce(s.number_compressed_chunks, 0) as compressed,
       coalesce(s.before_compression_total_bytes, 0) as before, coalesce(s.after_compression_total_bytes, 0) as after
from timescaledb_information.hypertables h,
     lateral public.hypertable_compression_stats(format('%I.%I', h.hypertable_schema, h.hypertable_name)::regclass) s`)
	if p != nil {
		return fmt.Errorf("%s", p.Words())
	}
	c.inv.compr = map[string]compression{}
	for _, r := range cs.Elems() {
		ht, _ := r.Str("ht")
		c.inv.compr[ht] = compression{r.Num("chunks", value.Count), r.Num("compressed", value.Count),
			r.Num("before", value.Bytes), r.Num("after", value.Bytes)}
	}

	// What a day of data costs once compressed: the compressed chunks'
	// bytes over the days their ranges span.
	sp, p := c.src.Query("sql:chunk-span", c.Cfg.DB, "", `
select format('%s.%s', h.hypertable_schema, h.hypertable_name) as ht, sum(d.total_bytes) as bytes,
       sum(extract(epoch from (ch.range_end - ch.range_start))) / 86400.0 as days
from timescaledb_information.hypertables h
cross join lateral public.chunks_detailed_size(format('%I.%I', h.hypertable_schema, h.hypertable_name)::regclass) d
join timescaledb_information.chunks ch on ch.chunk_schema = d.chunk_schema and ch.chunk_name = d.chunk_name
where ch.is_compressed and ch.range_start is not null and ch.range_end is not null
group by 1`)
	if p != nil {
		return fmt.Errorf("%s", p.Words())
	}
	c.inv.chunks = map[string]chunkSpan{}
	for _, r := range sp.Elems() {
		ht, _ := r.Str("ht")
		c.inv.chunks[ht] = chunkSpan{r.Num("bytes", value.Bytes), r.Num("days", value.Days)}
	}
	if ps := c.src.ProblemsSince(mark); len(ps) > 0 {
		return fmt.Errorf("%s", ps[0].Words())
	}
	c.inv.catalog = true
	return nil
}

var builtinPolicy = map[string]string{"policy_retention": "retention", "policy_compression": "compression",
	"policy_refresh_continuous_aggregate": "refresh"}

func (c *Collector) job(r *source.Doc) snapshot.Job {
	j := snapshot.Job{ID: r.Num("id", value.Count), Every: r.Num("every", value.Seconds),
		TotalFailures: r.Num("failures", value.Count), Settings: map[string]value.Value{}}
	schema, _ := r.Str("schema")
	proc, _ := r.Str("proc")
	j.Proc = c.names.N(value.NProc, proc, "")
	pol := "other"
	if p, ok := builtinPolicy[proc]; ok && schema == "_timescaledb_functions" {
		pol = p
	}
	j.Policy = value.W("job.policy", pol)
	if ht, _ := r.OptStr("hypertable"); ht != "" {
		j.Hypertable = c.names.N(value.NRelation, ht, "")
	} else {
		j.Hypertable = value.NAName(value.NRelation)
	}
	j.LastSuccess = r.OptTime("last_success")
	if st, _ := r.OptStr("last_status"); st != "" {
		j.LastStatus = value.W("job.status", st)
	} else {
		j.LastStatus = value.NAWord("job.status")
	}
	scheduled, _ := r.Bool("scheduled")
	never, _ := r.Bool("never")
	switch {
	case !scheduled:
		j.Paused = value.W("job.paused", "not scheduled")
	case never:
		j.Paused = value.W("job.paused", "next start infinity")
	default:
		j.Paused = value.NAWord("job.paused")
	}
	if pol == "other" {
		return j
	}
	// A policy's config names its settings; one that is not an interval
	// (an integer time column's, or a null start_offset: unbounded) is not
	// applicable, and a policy without the setting that defines it is a
	// fault in the read, not a policy without one.
	set := r.At("settings")
	present := map[string]bool{}
	for _, x := range r.Items("setting_keys") {
		k, ok := x.SelfWord("job.setting")
		if !ok {
			continue
		}
		present[k] = true
		if set.Has(k) {
			j.Settings[k] = set.Num(k, value.Seconds)
		} else {
			j.Settings[k] = value.NA(value.Seconds, "")
		}
	}
	for _, need := range policySettings[pol] {
		if !present[need[0]] && (len(need) == 1 || !present[need[1]]) {
			r.Fail("setting_keys", "the policy's defining setting is missing")
		}
	}
	return j
}

// policySettings is what each TimescaleDB policy's config must name: one of
// each group.
var policySettings = map[string][][]string{
	"retention":   {{"drop_after", "drop_created_before"}},
	"compression": {{"compress_after", "compress_created_before"}},
	"refresh":     {{"start_offset"}, {"end_offset"}},
}

// ---- pods, volumes, nodes

func (c *Collector) readPods() error {
	d, p := c.src.Kube("kube:pods", "", "pods", "")
	if p != nil {
		return fmt.Errorf("%s", p.Words())
	}
	c.inv.workloads, c.inv.owners = map[string]bool{}, map[string]string{}
	for _, pod := range d.Items("items") {
		phase, _ := pod.Str("status.phase")
		if phase != "Running" && phase != "Pending" {
			continue // Succeeded and Failed pods hold no volume and run nothing
		}
		ns, _ := pod.Str("metadata.namespace")
		name, _ := pod.Str("metadata.name")
		for _, k := range append(pod.Items("spec.containers"), pod.OptItems("spec.initContainers")...) {
			if cn, ok := k.Str("name"); ok {
				w := ns + "/" + cn
				if (value.Names{}).N(value.NWorkload, w, "").State == value.Measured {
					c.inv.workloads[w] = true
				}
			}
		}
		owner := "Pod/" + name
		if refs := pod.OptItems("metadata.ownerReferences"); len(refs) > 0 {
			kind, _ := refs[0].Str("kind")
			on, _ := refs[0].Str("name")
			owner = kind + "/" + on
			if kind == "ReplicaSet" {
				if i := strings.LastIndex(on, "-"); i > 0 {
					owner = "Deployment/" + on[:i]
				}
			}
		}
		for _, v := range pod.OptItems("spec.volumes") {
			if v.Has("persistentVolumeClaim") {
				if claim, ok := v.Str("persistentVolumeClaim.claimName"); ok {
					c.inv.owners[ns+"/"+claim] = owner
				}
			}
		}
	}
	if ps := d.Problems(); len(ps) > 0 {
		return fmt.Errorf("%s", ps[0].Words())
	}
	return nil
}

type lhVol struct {
	actual, replicas, healthy, rebuilding, robustness, state value.Value
	attached                                                 bool
}

// longhorn reads Longhorn's volumes and engines. A replica is healthy when
// the volume's active engine has it in mode RW; WO is rebuilding (the
// engine's replicaModeMap is the field that qualifies a replica, not the
// Replica object's running state).
// longhorn is each Longhorn volume by namespace/PVC, and the volume list
// (nil when it was not read).
func (c *Collector) longhorn() (map[string]lhVol, *source.Doc) {
	out := map[string]lhVol{}
	vols, p := c.src.Kube("kube:longhorn-volumes", "longhorn-system", "volumes.longhorn.io", "")
	if p != nil {
		c.warn(*p)
		return out, nil
	}
	engines, ep := c.src.Kube("kube:longhorn-engines", "longhorn-system", "engines.longhorn.io", "")
	modes := map[string][]map[string]string{} // volume -> active engines' mode maps
	if ep == nil {
		for _, e := range engines.Items("items") {
			v, _ := e.Str("spec.volumeName")
			// Only an engine that says it is active speaks for its volume.
			if active, _ := e.Bool("spec.active"); !active {
				continue
			}
			m, _ := e.StrMap("status.replicaModeMap")
			modes[v] = append(modes[v], m)
		}
	} else {
		c.warn(*ep)
	}
	for _, v := range vols.Items("items") {
		if !v.Has("status.kubernetesStatus.pvcName") {
			continue
		}
		pvc, _ := v.Str("status.kubernetesStatus.pvcName")
		ns, _ := v.Str("status.kubernetesStatus.namespace")
		name, _ := v.Str("metadata.name")
		state, _ := v.Str("status.state")
		lv := lhVol{actual: v.Num("status.actualSize", value.Bytes), replicas: v.Num("spec.numberOfReplicas", value.Count),
			robustness: v.Word("status.robustness", "longhorn.robustness"), state: v.Word("status.state", "longhorn.state"),
			attached: state == "attached"}
		lv.healthy, lv.rebuilding = value.Unread(value.Count, value.ReadFailed), value.Unread(value.Count, value.ReadFailed)
		switch ms := modes[name]; {
		case ep != nil:
		case !engines.OK():
			// an engine that could not be read may be this volume's
			lv.healthy, lv.rebuilding = value.Unread(value.Count, value.Partial), value.Unread(value.Count, value.Partial)
		case len(ms) == 1 && len(ms[0]) > 0:
			rw, wo, unknown := 0, 0, 0
			for _, m := range ms[0] {
				switch m {
				case "RW":
					rw++
				case "WO":
					wo++
				case "ERR":
				default:
					unknown++
				}
			}
			lv.healthy, lv.rebuilding = value.Of(value.Count, float64(rw)), value.Of(value.Count, float64(wo))
			if unknown > 0 {
				// a mode outside Longhorn's three could be either
				lv.healthy, lv.rebuilding = value.Unread(value.Count, value.Unrecognised), value.Unread(value.Count, value.Unrecognised)
			}
		case len(ms) > 1:
			lv.healthy, lv.rebuilding = value.Unread(value.Count, value.Conflict), value.Unread(value.Count, value.Conflict)
		case !lv.attached:
			lv.healthy, lv.rebuilding = value.NA(value.Count, ""), value.NA(value.Count, "")
		default:
			// attached with no single active engine reporting modes
			lv.healthy, lv.rebuilding = value.Unread(value.Count, value.Missing), value.Unread(value.Count, value.Missing)
		}
		key := ns + "/" + pvc
		if old, dup := out[key]; dup {
			switch {
			case old.attached && !lv.attached:
				continue // two volumes claim one PVC: the attached one is the live one
			case old.attached == lv.attached:
				// which of two volumes is the claim's is not known
				for _, f := range []*value.Value{&lv.healthy, &lv.rebuilding, &lv.replicas} {
					*f = value.Unread(value.Count, value.Conflict)
				}
				lv.actual = value.Unread(value.Bytes, value.Conflict)
				lv.robustness, lv.state = value.UnreadWord("longhorn.robustness", value.Conflict), value.UnreadWord("longhorn.state", value.Conflict)
			}
		}
		out[key] = lv
	}
	return out, vols
}

func (c *Collector) warn(p source.Problem) {
	for _, w := range c.s.Warnings {
		if w == p {
			return
		}
	}
	c.s.Warnings = append(c.s.Warnings, p)
}

func (c *Collector) readVolumes() {
	mark := c.src.Mark()
	defer func() {
		c.inv.volProblems = c.src.ProblemsSince(mark)
		for _, p := range c.inv.volProblems {
			c.warn(p)
		}
	}()
	pvcs, p := c.src.Kube("kube:pvcs", "", "pvc", "")
	if p != nil {
		c.s.VolumesNotRead = true
		return
	}
	lh, lhList := c.longhorn()
	used := func(offset string) map[string]value.Value {
		out := map[string]value.Value{}
		v, p := c.src.PromQL("promql:volume-used"+strings.ReplaceAll(offset, " ", "-"), c.Cfg.VMBase,
			`max by (namespace, persistentvolumeclaim) (kubelet_volume_stats_used_bytes{job="kubelet"}`+offset+`)`)
		if p != nil {
			return nil
		}
		for k, x := range v.Keyed("namespace", "persistentvolumeclaim") {
			out[k] = value.Of(value.Bytes, x)
		}
		return out
	}
	now, d7, d30 := used(""), used(" offset 7d"), used(" offset 30d")
	// No volume at all 30 days back is the metrics store's retention, not a
	// failed read: the column does not apply.
	noHistory30 := d30 != nil && len(d30) == 0
	get := func(m map[string]value.Value, k string, absent value.Reason) value.Value {
		if m == nil {
			return value.Unread(value.Bytes, value.ReadFailed)
		}
		if v, ok := m[k]; ok {
			return v
		}
		return value.Unread(value.Bytes, absent)
	}
	for _, it := range pvcs.Items("items") {
		ns, _ := it.Str("metadata.namespace")
		if !slices.Contains(c.Cfg.Scope, ns) {
			continue // another tenant's, or outside what the register covers
		}
		name, _ := it.Str("metadata.name")
		k := ns + "/" + name
		v := snapshot.Volume{Name: c.names.N(value.NVolume, k, ""), Created: it.Time("metadata.creationTimestamp"),
			Phase: it.Word("status.phase", "pvc.phase")}
		if o, ok := c.inv.owners[k]; ok {
			v.Owner = c.names.N(value.NOwner, o, "")
		} else {
			v.Owner = value.NAName(value.NOwner)
		}
		sc, _ := it.OptStr("spec.storageClassName")
		if sc != "" {
			v.StorageClass = c.names.N(value.NStorageClass, sc, "")
		} else {
			v.StorageClass = value.NAName(value.NStorageClass)
		}
		if ph, _ := it.Str("status.phase"); ph == "Bound" || it.Has("status.capacity.storage") {
			v.Capacity = it.Quantity("status.capacity.storage")
		} else {
			v.Capacity = value.NA(value.Bytes, value.Empty) // a claim not yet bound has none
		}
		v.Nominal = value.Bool(sc == "local-path")
		v.Used, v.Growth7d, v.Growth30d = get(now, k, value.NoSample), value.NA(value.Bytes, ""), value.NA(value.Bytes, "")
		if sc == "local-path" {
			// A local-path volume is a host directory: the kubelet reports
			// the node's whole filesystem for it, not the volume.
			v.Used = value.Unread(value.Bytes, value.LocalPath)
		} else {
			v.Growth7d = value.Minus(value.Bytes, v.Used, get(d7, k, value.NoSample))
			v.Growth30d = value.Minus(value.Bytes, v.Used, get(d30, k, value.NoSample))
			if noHistory30 {
				v.Growth30d = value.NA(value.Bytes, value.NoSample)
			}
		}
		v.DaysToFull = value.NA(value.Days, value.NoGrowth)
		switch {
		case v.Nominal.True():
		case !v.Growth7d.Known():
			v.DaysToFull = value.Unread(value.Days, value.Partial)
		case v.Growth7d.F() > 0:
			v.DaysToFull = value.Div(value.Days, value.Minus(value.Bytes, v.Capacity, v.Used), value.Scale(value.BytesDay, v.Growth7d, 1.0/7))
		}
		v.LonghornBytes, v.Replicas, v.Healthy, v.Rebuilding = value.NA(value.Bytes, ""), value.NA(value.Count, ""), value.NA(value.Count, ""), value.NA(value.Count, "")
		v.Robustness = value.NAWord("longhorn.robustness")
		v.State = value.NAWord("longhorn.state")
		if l, ok := lh[k]; ok {
			v.LonghornBytes, v.Replicas, v.Healthy, v.Rebuilding, v.Robustness, v.State = l.actual, l.replicas, l.healthy, l.rebuilding, l.robustness, l.state
		} else if strings.HasPrefix(sc, "longhorn") {
			// A Longhorn claim has a Longhorn volume: none found is a fault in
			// what was read, never a volume without replicas.
			why := value.ReadFailed
			if lhList != nil {
				why = value.Missing
				lhList.Fail("items", "no Longhorn volume for a Longhorn claim")
			}
			v.LonghornBytes, v.Replicas, v.Healthy, v.Rebuilding = value.Unread(value.Bytes, why), value.Unread(value.Count, why), value.Unread(value.Count, why), value.Unread(value.Count, why)
			v.Robustness, v.State = value.UnreadWord("longhorn.robustness", why), value.UnreadWord("longhorn.state", why)
		}
		c.s.Volumes = append(c.s.Volumes, v)
	}
	sort.Slice(c.s.Volumes, func(i, j int) bool { return c.s.Volumes[i].Name.Text < c.s.Volumes[j].Name.Text })
	if len(pvcs.Problems()) > 0 {
		c.s.VolumesNotRead = true
		return
	}
	c.inv.volumes = true
}

func (c *Collector) readNodes() {
	mark := c.src.Mark()
	defer func() {
		for _, p := range c.src.ProblemsSince(mark) {
			c.warn(p)
		}
	}()
	nodes, p := c.src.Kube("kube:nodes", "-", "nodes", "")
	if p != nil {
		c.s.NodesNotRead = true
		return
	}
	ipOf := func(inst string) string { h, _, _ := strings.Cut(inst, ":"); return h }
	by := func(read, q, label string, key func(string) string) map[string]value.Value {
		v, p := c.src.PromQL(read, c.Cfg.VMBase, q)
		if p != nil {
			return nil
		}
		out := map[string]value.Value{}
		for k, x := range v.Keyed(label) {
			out[key(k)] = value.Of(value.Bytes, x)
		}
		return out
	}
	id := func(s string) string { return s }
	size := by("promql:root-size", `max by (instance) (node_filesystem_size_bytes{mountpoint="/"})`, "instance", ipOf)
	avail := by("promql:root-avail", `max by (instance) (node_filesystem_avail_bytes{mountpoint="/"})`, "instance", ipOf)
	lcap := by("promql:longhorn-disk-cap", `sum by (node) (longhorn_disk_capacity_bytes)`, "node", id)
	luse := by("promql:longhorn-disk-used", `sum by (node) (longhorn_disk_usage_bytes)`, "node", id)
	pick := func(m map[string]value.Value, k string) value.Value {
		if m == nil {
			return value.Unread(value.Bytes, value.ReadFailed)
		}
		if v, ok := m[k]; ok {
			return v
		}
		return value.Unread(value.Bytes, value.NoSample)
	}
	// Which nodes Longhorn manages is an object list, not an inference from
	// which nodes a metric happens to have.
	var lhNodes map[string]bool
	if ln, p := c.src.Kube("kube:longhorn-nodes", "longhorn-system", "nodes.longhorn.io", ""); p == nil {
		lhNodes = map[string]bool{}
		for _, x := range ln.Items("items") {
			if n, ok := x.Str("metadata.name"); ok {
				lhNodes[n] = true
			}
		}
		if !ln.OK() {
			lhNodes = nil
		}
	}
	for _, n := range nodes.Items("items") {
		name, _ := n.Str("metadata.name")
		nd := snapshot.Node{Name: c.names.N(value.NNode, name, ""), Ready: value.UnreadWord("node.ready", value.Missing)}
		for _, cd := range n.Items("status.conditions") {
			if t, _ := cd.Str("type"); t == "Ready" {
				nd.Ready = cd.Word("status", "node.ready")
			}
		}
		imgs, imagesRead := n.Items("status.images"), n.Has("status.images")
		var sizes []value.Value
		for _, im := range imgs {
			sizes = append(sizes, im.Num("sizeBytes", value.Bytes))
		}
		nd.ImageCount, nd.ImageBytes = value.Of(value.Count, float64(len(imgs))), value.Sum(value.Bytes, sizes...)
		if !imagesRead {
			nd.ImageCount, nd.ImageBytes = value.Unread(value.Count, value.Missing), value.Unread(value.Bytes, value.Missing)
		} else if len(imgs) == 0 {
			nd.ImageBytes = value.Of(value.Bytes, 0)
		}
		ip := ""
		for _, a := range n.OptItems("status.addresses") {
			if t, _ := a.Str("type"); t == "InternalIP" {
				ip, _ = a.Str("address")
			}
		}
		nd.RootSize, nd.RootAvail = pick(size, ip), pick(avail, ip)
		switch {
		case lhNodes == nil:
			nd.LonghornCap, nd.LonghornUsage = value.Unread(value.Bytes, value.ReadFailed), value.Unread(value.Bytes, value.ReadFailed)
		case !lhNodes[name]:
			nd.LonghornCap, nd.LonghornUsage = value.NA(value.Bytes, ""), value.NA(value.Bytes, "") // not a Longhorn node
		default:
			nd.LonghornCap, nd.LonghornUsage = pick(lcap, name), pick(luse, name)
		}
		c.s.Nodes = append(c.s.Nodes, nd)
	}
	sort.Slice(c.s.Nodes, func(i, j int) bool { return c.s.Nodes[i].Name.Text < c.s.Nodes[j].Name.Text })
	if len(nodes.Problems()) > 0 {
		c.s.NodesNotRead = true
		return
	}
	c.inv.nodes = true
}

func (c *Collector) readDatabase() {
	db := &snapshot.Database{Name: c.names.N(value.NDatabase, c.Cfg.DB.Database, ""),
		Volume: c.names.N(value.NVolume, c.Cfg.DB.Namespace+"/"+c.Cfg.DB.Pod, "")}
	sel := fmt.Sprintf(`cnpg_pg_database_size_bytes{datname=%q,namespace=%q}`, c.Cfg.DB.Database, c.Cfg.DB.Namespace)
	now, p := c.src.PromQL("promql:database-size", c.Cfg.VMBase, "max("+sel+")")
	if p != nil {
		c.warn(*p)
	}
	db.Bytes = now.Scalar(value.Bytes)
	old, p := c.src.PromQL("promql:database-size-7d", c.Cfg.VMBase, "max("+sel+" offset 7d)")
	if p != nil {
		c.warn(*p)
	}
	db.Growth7d = value.Minus(value.Bytes, db.Bytes, old.Scalar(value.Bytes))
	db.DaysToFull = value.NA(value.Days, value.NoGrowth)
	if v := c.s.Volume(db.Volume.Text); v != nil {
		db.DaysToFull = v.DaysToFull
	}
	c.s.Database = db
}

// ageDays is how many days ago a known time was.
func (c *Collector) ageDays(v value.Value) (float64, bool) {
	t, ok := v.Time()
	if !ok {
		return 0, false
	}
	return c.Now().Sub(t).Hours() / 24, true
}

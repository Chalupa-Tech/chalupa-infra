package collect

import (
	"fmt"
	"sort"
	"strings"
	"time"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/snapshot"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/source"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

// inventory is what the shared lists gave the recipes.
type inventory struct {
	rels   *source.Index          // relation -> catalog row (its oid guards a scan)
	compr  *source.Index          // hypertable -> compression stats row
	chunks *source.Index          // hypertable -> compressed chunks' bytes and span
	caggs  *source.Index          // cagg -> row naming its materialization hypertable
	mats   *source.Index          // the same rows by the materialization
	owners map[string]value.Value // namespace/claim -> owner of the pods that mount it
	// running: namespace/container of every container of a Running pod in
	// the register's scope, as the API server lists them
	// running is, per namespace/container, the owners whose pods may run
	// a container of that name now: true when its state says running,
	// false when its state cannot be read (it may be running)
	running map[string]map[string]bool
	// logPods is the owner behind each namespace/pod/container that runs
	// or may run now: which lines of a log are a listed pod's
	logPods map[string]string
	// holders is the pods that may hold each claim now
	holders map[string][]*source.Doc
	// metrics is the metrics store's Service, proven to lead to its pod
	metrics source.Endpoint
	// makers is the pod each claim of a pod's own name was made for
	makers map[string]*source.Doc
	// volumes: the volume list was read; volProblems are the problems of
	// every read the volume table was built from, which each dataset
	// measured from a volume carries.
	volumes     bool
	volProblems []source.Problem
	nodes       bool
	catalog     bool
	// leaders: stream -> the configured server whose /jsz copy leads it,
	// for streams whose copies agree on one leader
	leaders map[string]string
	// made: stream -> when it was created, as every copy says
	made map[string]value.Value
	// sheds is whether a stream also bounds its messages, in all or by
	// subject: it can drop or replace one well below its byte cap
	sheds map[string]value.Value
	// streams: every stream name read, declared or not
	streams map[string]bool
}

// ---- streams

// Holds reports whether the run read a stream or relation of that exact
// name, whether or not measured.json may carry the name.
func (c *Collector) Holds(k value.NameKind, name string) bool {
	if k == value.NStream {
		return c.inv.streams[name]
	}
	_, l := c.inv.rels.Get(name)
	return k == value.NRelation && (l == value.Found || l == value.Ambiguous)
}

// natsAccount is the account whose streams are read.
const natsAccount = "$G"

// readStreams reads every server's /jsz, each proven to be that server's
// (source.NATS). Each server reports its own copy; a follower can lag, so
// a stream's counts come from the copy of the server that says it leads,
// and each consumer's from its own leader's. A replicated stream no server
// claims to lead gets provisional counts; copies that disagree on the
// stream's configuration give no configuration (brief P6).
func (c *Collector) readStreams() error {
	per := map[string]*source.Index{}
	all := map[string]bool{}
	var servers []string
	for _, srv := range c.Cfg.JSZ {
		acct, p := c.src.NATS("jsz:"+srv.Server, srv.At, srv.Server, natsAccount)
		if p != nil {
			return fmt.Errorf("%s", p.Words())
		}
		idx := source.IndexBy(acct.OptItems("stream_detail"), acct.OK(), source.ByField("name"))
		if !idx.Whole() {
			for _, l := range acct.Detail() {
				c.logf("jsz: %s", l)
			}
			return fmt.Errorf("jsz %s: a stream could not be read", srv.Server)
		}
		per[srv.Server] = idx
		servers = append(servers, srv.Server)
		for _, k := range idx.Keys() {
			all[k] = true
		}
	}
	names := make([]string, 0, len(all))
	for k := range all {
		names = append(names, k)
	}
	if len(names) == 0 {
		return fmt.Errorf("/jsz listed no stream")
	}
	sort.Strings(names)
	c.inv.streams = all
	mark := c.src.Mark()
	withheld := 0
	for _, name := range names {
		var copies []source.Copy
		dup := false
		for _, s := range servers {
			switch d, l := per[s].Get(name); l {
			case value.Found:
				copies = append(copies, source.Copy{Server: s, D: d})
			case value.Ambiguous:
				dup = true
			}
		}
		st := c.stream(name, copies, dup)
		if !st.Name.Known() {
			withheld++
		}
		c.s.Streams = append(c.s.Streams, st)
	}
	if withheld > 0 {
		c.logf("%d streams no contract declares: their names are withheld from measured.json", withheld)
	}
	if ps := c.src.ProblemsSince(mark); len(ps) > 0 {
		return fmt.Errorf("%s", ps[0].Words())
	}
	return nil
}

// firstTime is a stream's oldest message time: none when it holds no
// message, which NATS writes as Go's zero time; a zero time beside
// messages, or a time beside none, contradicts itself (Codex review 345
// #8).
func firstTime(s *source.Doc) value.Value {
	t, n := s.TimeOrNone("state.first_ts"), s.Num("state.messages", value.Count)
	switch {
	case !t.Known() && t.State != value.NotApplicable, !n.Known():
		return t
	case (t.State == value.NotApplicable) != (n.F() == 0):
		return value.Unread(value.Time, value.Conflict)
	}
	return t
}

func (c *Collector) stream(name string, copies []source.Copy, dup bool) snapshot.Stream {
	if len(copies) == 0 {
		// every server lists the stream twice: nothing of it is known
		return conflictStream(c.names.N(value.NStream, name, ""))
	}
	lead, named, l := source.Leader(copies)
	conflict := dup || l == value.Ambiguous || l == value.Incomplete
	// copies made at different times are copies of two streams, one deleted
	// between the servers' reads
	made := make([]value.Value, len(copies))
	for i, cp := range copies {
		made[i] = cp.D.OptTime("created")
		conflict = conflict || value.Not(source.SameTime(cp.D, copies[0].D, "created")).True()
	}
	created := value.Agree(value.Time, made...)
	var each = func(f func(*source.Doc) value.Value) []value.Value {
		out := make([]value.Value, len(copies))
		for i, cp := range copies {
			out[i] = f(cp.D)
		}
		return out
	}
	replicas := value.Agree(value.Count, each(func(d *source.Doc) value.Value { return d.Num("config.num_replicas", value.Count) })...)
	s := copies[0].D
	single := len(copies) == 1 && !named && value.Not(value.AtLeast(replicas, 2)).True()
	// authoritative: s is the copy whose counts are the stream's own (the
	// leader's, or the only copy of an unreplicated stream); any other copy
	// can lag, and its consumer list is not the stream's
	authoritative := false
	switch {
	case conflict:
		// configuration only: the counts are not read
	case l == value.Found:
		s = lead.D
		authoritative = true
	case single:
		// one copy of a stream with one replica, naming no other leader: it
		// is the stream
		authoritative = true
	default:
		s = copies[0].D.Provisional()
	}
	count := func(path string, k value.Kind) value.Value {
		if conflict {
			return value.Unread(k, value.Conflict)
		}
		return s.Num(path, k)
	}
	if c.inv.made == nil {
		c.inv.made, c.inv.sheds = map[string]value.Value{}, map[string]value.Value{}
	}
	c.inv.made[name] = created
	bounds := func(path string) value.Value {
		switch v := value.Agree(value.Count, each(func(d *source.Doc) value.Value { return d.Cap(path, value.Count, 1) })...); {
		case v.Known():
			return value.Bool(true)
		case v.State == value.NotApplicable:
			return value.Bool(false)
		default:
			return value.Unread(value.Flag, v.Why)
		}
	}
	// a header may give a message its own age, replace all before it, or
	// schedule one; a server older than the setting leaves it out
	allows := func(path string) value.Value {
		return value.Agree(value.Flag, each(func(d *source.Doc) value.Value { return d.OptFlag(path, false) })...)
	}
	c.inv.sheds[name] = value.Or(bounds("config.max_msgs"), bounds("config.max_msgs_per_subject"),
		allows("config.allow_msg_ttl"), allows("config.allow_rollup_hdrs"), allows("config.allow_msg_schedules"))
	subjects := each(func(d *source.Doc) value.Value { return d.Subjects(c.names, name) })
	st := snapshot.Stream{
		Name:      c.names.N(value.NStream, name, ""),
		Retention: value.Agree(value.Word, each(func(d *source.Doc) value.Value { return d.Enum("config.retention", "stream.retention") })...),
		Discard:   value.Agree(value.Word, each(func(d *source.Doc) value.Value { return d.Enum("config.discard", "stream.discard") })...),
		Replicas:  replicas,
		Messages:  count("state.messages", value.Count),
		Bytes:     count("state.bytes", value.Bytes),
		FirstTime: firstTime(s),
		Leader:    value.UnreadName(value.NServer, value.Follower),
		Subjects:  value.Agree(value.List, subjects...),
		// 0 and -1 are no limit; max_age is in nanoseconds.
		MaxAge:   value.Agree(value.Seconds, each(func(d *source.Doc) value.Value { return d.Cap("config.max_age", value.Seconds, 1e9) })...),
		MaxBytes: value.Agree(value.Bytes, each(func(d *source.Doc) value.Value { return d.Cap("config.max_bytes", value.Bytes, 1) })...),
	}
	if conflict {
		st.Leader, st.FirstTime = value.UnreadName(value.NServer, value.Conflict), value.Unread(value.Time, value.Conflict)
	}
	// a limit is the stream's only when every server that holds a copy was
	// read: a lone copy can be a stale one (a reassignment between reads)
	if !value.Agree(value.Count, replicas, value.CountOf(len(copies), true, -1)).Known() {
		st.MaxAge, st.MaxBytes = value.Unread(value.Seconds, value.Partial), value.Unread(value.Bytes, value.Partial)
	}
	// No leader's report, or copies that disagree: the replica list is not
	// known, which is not the same as a stream with one replica.
	switch {
	case conflict:
		st.ReplicasCurrent, st.ReplicasTotal = value.Unread(value.Count, value.Conflict), value.Unread(value.Count, value.Conflict)
	case l == value.Found || single:
		st.ReplicasCurrent, st.ReplicasTotal = value.NA(value.Count, ""), value.NA(value.Count, "")
	default:
		st.ReplicasCurrent, st.ReplicasTotal = value.Unread(value.Count, value.Follower), value.Unread(value.Count, value.Follower)
	}
	if l == value.Found && !conflict {
		st.Leader = c.names.N(value.NServer, lead.Server, "")
		if c.inv.leaders == nil {
			c.inv.leaders = map[string]string{}
		}
		c.inv.leaders[name] = lead.Server
		reps := s.OptItems("cluster.replicas")
		switch {
		case len(reps) > 0:
		case value.Not(value.AtLeast(replicas, 2)).True():
			// one replica: no followers to list, and only the leader
			// holds a copy; a copy on another server is a roster that
			// is not the copies' (a downscale between reads), not one
			// replica (Codex review 466 entry 10 #6)
			// (the leader is one of the copies, so that is exactly one)
			if len(copies) != 1 {
				st.ReplicasCurrent, st.ReplicasTotal = value.Unread(value.Count, value.Conflict), value.Unread(value.Count, value.Conflict)
			}
		default:
			// a replicated stream whose leader lists no follower: the
			// roster is not known, not empty (Codex review 345 #5)
			st.ReplicasCurrent, st.ReplicasTotal = value.Unread(value.Count, value.Missing), value.Unread(value.Count, value.Missing)
		}
		if len(reps) > 0 {
			// The leader's report lists the followers; the leader is current.
			var ok []value.Value
			for _, r := range reps {
				ok = append(ok, value.And(r.Flag("current"), value.Not(r.OptFlag("offline", false))))
			}
			// each follower once, by name: one listed twice is not two;
			// and each one of the servers the register reads, other than
			// the leader: a follower the roster does not hold is a list
			// that is not the cluster's (Codex review 345 #5)
			byName := source.IndexBy(reps, s.OK(), source.ByField("name"))
			followers := value.CountOf(len(byName.Keys()), byName.Whole(), int64(len(reps)))
			inRoster := 0
			for _, srv := range c.Cfg.JSZ {
				if _, l := byName.Get(srv.Server); l == value.Found {
					inRoster++
				}
			}
			if _, l := byName.Get(lead.Server); l != value.Absent || inRoster != len(byName.Keys()) {
				followers = value.Unread(value.Count, value.Conflict)
			}
			// and the roster agrees with the copies every server's whole
			// /jsz gave: a server the roster lists holds a copy of the
			// stream, and one it does not list (nor the leader) holds none.
			// A follower listed current whose own read lacks the stream,
			// or a copy the roster does not know, is a reassignment between
			// reads, not a current replica (Codex review 466 #5).
			holds := map[string]bool{}
			for _, cp := range copies {
				holds[cp.Server] = true
			}
			isLeader := map[string]bool{lead.Server: true}
			for _, srv := range c.Cfg.JSZ {
				_, l := byName.Get(srv.Server)
				if (l == value.Found || isLeader[srv.Server]) != holds[srv.Server] {
					followers = value.Unread(value.Count, value.Conflict)
				}
			}
			st.ReplicasCurrent = value.When(value.AtLeast(followers, 0), value.Sum(value.Count, value.CountTrue(ok...), value.Of(value.Count, 1)), followers)
			// the leader's list must account for every configured replica
			st.ReplicasTotal = value.Agree(value.Count, value.Sum(value.Count, followers, value.Of(value.Count, 1)), replicas)
			if !st.ReplicasTotal.Known() {
				st.ReplicasCurrent = value.Unread(value.Count, st.ReplicasTotal.Why)
			}
		}
	}
	// each copy's consumers, by name
	kidx := make([]*source.Index, len(copies))
	for i, cp := range copies {
		kidx[i] = source.IndexBy(cp.D.OptItems("consumer_detail"), cp.D.OK(), source.ByField("name"))
	}
	mine := source.IndexBy(s.OptItems("consumer_detail"), s.OK(), source.ByField("name"))
	// the copies are the stream's roster: the leader's own list of followers
	// matched the servers read (ReplicasTotal), or the stream has one
	// replica and one copy
	roster := st.ReplicasTotal
	if roster.State == value.NotApplicable {
		roster = replicas
	}
	st.ConsumersListed = consumersListed(authoritative, conflict, mine, s.OptNum("state.consumer_count", value.Count, value.Unread(value.Count, value.Missing)), roster, copies, kidx)
	// every consumer any copy lists: a consumer can live on some of the
	// stream's servers only, and one the leader's own list lacks is a
	// consumer all the same (phase 1ma)
	listed := map[string]bool{}
	for _, x := range append([]*source.Index{mine}, kidx...) {
		for _, cname := range x.Keys() {
			listed[cname] = true
		}
	}
	cnames := make([]string, 0, len(listed))
	for cname := range listed {
		cnames = append(cnames, cname)
	}
	sort.Strings(cnames)
	for _, cname := range cnames {
		k, kl := mine.Get(cname)
		var kc []source.Copy
		kdup := kl != value.Found && kl != value.Absent
		for i, cp := range copies {
			switch x, l := kidx[i].Get(cname); l {
			case value.Found:
				kc = append(kc, source.Copy{Server: cp.Server, D: x})
			case value.Ambiguous:
				kdup = true
			}
		}
		if kl == value.Absent && len(kc) > 0 {
			k = kc[0].D
		}
		klead, _, kl2 := source.Leader(kc)
		// several copies, none of them the leader's and none on the
		// stream's own leader: which one is current is not known, and the
		// first is only the first (Codex review 591 #7)
		kconflict := conflict || kdup || kl2 == value.Ambiguous || kl2 == value.Incomplete || (kl == value.Absent || !authoritative) && kl2 != value.Found && len(kc) > 1
		// the copies are of a consumer of this stream; their created times may
		// differ: a server restarted before an update keeps its own (live, 591)
		same := []value.Value{}
		one := k // any copy: they are all compared with it
		if one == nil && len(kc) > 0 {
			one = kc[0].D
		}
		for _, cp := range append([]source.Copy{{D: k}}, kc...) {
			if cp.D != nil {
				same = append(same, source.SameText(cp.D, "stream_name", s, "name"))
			}
		}
		kconflict = kconflict || !value.And(same...).True()
		kk := k
		switch {
		case kconflict:
		case kl2 == value.Found:
			kk = klead.D
		case len(copies) > 1 || !value.Not(value.AtLeast(replicas, 2)).True():
			kk = k.Provisional()
		}
		if kconflict || kk == nil {
			// copies that disagree, or a consumer listed twice: nothing of
			// it is known, its filters and kind no more than its counts
			st.Consumers = append(st.Consumers, snapshot.Consumer{Name: c.names.N(value.NConsumer, cname, name),
				Kind: value.UnreadWord("consumer.kind", value.Conflict), Filters: value.Unread(value.List, value.Conflict),
				Pending: value.Unread(value.Count, value.Conflict), AckPending: value.Unread(value.Count, value.Conflict),
				LastActive: value.Unread(value.Time, value.Conflict), Paused: value.Unread(value.Flag, value.Conflict)})
			continue
		}
		// asked for with config=true, a consumer has one: without it, no
		// filter and no durable name are not "takes everything, ephemeral"
		kk.At("config")
		var filters []value.Value
		switch one := kk.NonEmpty("config.filter_subject"); {
		case one.True():
			filters = append(filters, kk.Name(c.names, value.NSubject, "config.filter_subject", name))
		case !one.Known():
			filters = append(filters, value.UnreadName(value.NSubject, one.Why))
		}
		for _, x := range kk.OptItems("config.filter_subjects") {
			filters = append(filters, x.SelfName(c.names, value.NSubject, name))
		}
		st.Consumers = append(st.Consumers, snapshot.Consumer{
			Name:    c.names.N(value.NConsumer, cname, name),
			Kind:    value.Decide("consumer.kind", "ephemeral", value.Rule{Word: "durable", When: kk.NonEmpty("config.durable_name")}),
			Filters: value.ListOf(filters...), Pending: kk.Num("num_pending", value.Count), AckPending: kk.Num("num_ack_pending", value.Count),
			LastActive: lastActive(kk), Paused: kk.OptFlag("paused", false),
		})
	}
	return st
}

// consumersListed is how many consumers the stream has, known only when the
// leader's list is the stream's whole list. A /jsz reports the consumers its
// own server holds, and a consumer can live on some of a stream's servers
// only, so the leader's list is the stream's only when every copy of the
// stream was read, each copy's own count of consumers equals the distinct
// consumers it lists, and each copy lists the leader's consumers and no
// other. NATS leaves consumer_detail out of a stream with none and may cut a
// long list, so an absent or short list says nothing about whether a
// consumer exists.
func consumersListed(authoritative, conflict bool, lead *source.Index, have, roster value.Value, copies []source.Copy, kidx []*source.Index) value.Value {
	switch {
	case conflict:
		return value.Unread(value.Count, value.Conflict)
	case !authoritative:
		return value.Unread(value.Count, value.Follower)
	}
	n := listCount(lead, have)
	if !n.Known() {
		return n
	}
	// every server that holds a copy was read: the stream's validated roster
	// is the copies
	if !value.Agree(value.Count, roster, value.CountOf(len(copies), true, -1)).Known() {
		return value.Unread(value.Count, value.Partial)
	}
	for i, cp := range copies {
		own := listCount(kidx[i], cp.D.OptNum("state.consumer_count", value.Count, value.Unread(value.Count, value.Missing)))
		if !own.Known() || own.F() != n.F() {
			return value.Unread(value.Count, value.Partial)
		}
		for _, k := range kidx[i].Keys() {
			if _, l := lead.Get(k); l != value.Found {
				return value.Unread(value.Count, value.Partial)
			}
		}
	}
	return n
}

// listCount is the consumers one copy lists, known only when the copy's
// list was read whole with each name once and holds as many consumers as
// the copy's own consumer_count says.
func listCount(idx *source.Index, have value.Value) value.Value {
	if !have.Known() {
		return value.Unread(value.Count, value.Missing)
	}
	for _, k := range idx.Keys() {
		if _, l := idx.Get(k); l != value.Found {
			return value.Unread(value.Count, value.Conflict)
		}
	}
	return value.CountOf(len(idx.Keys()), idx.Whole(), int64(have.F()))
}

func conflictStream(name value.Value) snapshot.Stream {
	n := func(k value.Kind) value.Value { return value.Unread(k, value.Conflict) }
	w := func(set string) value.Value { return value.UnreadWord(set, value.Conflict) }
	return snapshot.Stream{Name: name, Retention: w("stream.retention"), Discard: w("stream.discard"),
		Replicas: n(value.Count), Messages: n(value.Count), Bytes: n(value.Bytes), FirstTime: n(value.Time),
		Leader: value.UnreadName(value.NServer, value.Conflict), Subjects: n(value.List),
		MaxAge: n(value.Seconds), MaxBytes: n(value.Bytes), ReplicasCurrent: n(value.Count), ReplicasTotal: n(value.Count), ConsumersListed: n(value.Count)}
}

// ---- database

// readCatalog reads every relation, the TimescaleDB jobs, the continuous
// aggregates and the compression stats. Intervals are turned into seconds
// by PostgreSQL itself, so "1.5 days" and "1 day 12:00:00" are one value;
// every word the register keeps is chosen by PostgreSQL from the catalog,
// not by the collector from text (brief P4, P10).
func (c *Collector) readCatalog() error {
	mark := c.src.Mark()
	d, p := c.src.Query("sql:catalog", c.Cfg.DB, nil, `
with ht as (select format('%I.%I', hypertable_schema, hypertable_name)::regclass as oid from timescaledb_information.hypertables),
ca as (select view_schema, view_name, format('%I.%I', materialization_hypertable_schema, materialization_hypertable_name)::regclass as mat
       from timescaledb_information.continuous_aggregates)
select n.nspname || '.' || c.relname as name, c.oid::text as oid,
       -- the hypertable a policy on this relation acts on: itself, or the
       -- materialization behind an aggregate
       case when c.oid in (select oid from ht) then c.oid::text else ca.mat::oid::text end as target,
       case when c.oid in (select oid from ht) then 'hypertable'
            when ca.mat is not null then 'cagg'
            when c.relkind = 'v' then 'view'
            when c.relkind = 'm' then 'matview'
            when c.relkind = 'f' then 'foreign'
            else 'table' end as kind,
       case when c.oid in (select oid from ht) then public.hypertable_size(c.oid::regclass)
            when ca.mat is not null then public.hypertable_size(ca.mat)
            -- a partitioned parent stores nothing itself: its size is its
            -- partitions', or a large table reads as empty (e4#44)
            when c.relkind = 'p' then (select sum(pg_total_relation_size(t.relid))::bigint from pg_partition_tree(c.oid) t)
            else pg_total_relation_size(c.oid) end as bytes,
       case when c.oid in (select oid from ht) then public.approximate_row_count(c.oid::regclass)
            when c.relkind in ('r', 'p') and c.reltuples >= 0 then c.reltuples::bigint end as rows,
       c.oid not in (select oid from ht) and c.relkind in ('r', 'p') and c.reltuples < 0 as not_analyzed,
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
	rows := d.Elems()
	c.inv.rels = source.IndexBy(rows, d.OK(), source.ByField("name"))
	withheld := 0
	for _, r := range rows {
		// reltuples is -1 on a table never analyzed: unknown, not 0.
		est := r.NumOrNull("rows", value.Count, value.NA(value.Count, ""))
		if est.Known() {
			est = value.As(est, value.Estimate, value.PlannerStats)
		}
		rel := snapshot.Relation{
			Name:        r.Name(c.names, value.NRelation, "name", ""),
			Kind:        r.Enum("kind", "relation.kind"),
			Bytes:       r.Num("bytes", value.Bytes),
			Rows:        value.When(r.Flag("not_analyzed"), value.Unread(value.Count, value.NotAnalyzed), est),
			RowSecurity: r.Flag("rls"),
		}
		if !rel.Name.Known() {
			withheld++
		}
		c.s.Relations = append(c.s.Relations, rel)
	}
	if withheld > 0 {
		c.logf("%d relations no contract or catalog declares: their names are withheld from measured.json", withheld)
	}
	if len(c.s.Relations) == 0 {
		return fmt.Errorf("no relations")
	}

	cas, p := c.src.Query("sql:caggs", c.Cfg.DB, nil, `select view_schema || '.' || view_name as view, to_regclass(format('%I.%I', view_schema, view_name))::oid::text as oid,
       materialization_hypertable_schema || '.' || materialization_hypertable_name as mat
from timescaledb_information.continuous_aggregates`)
	if p != nil {
		return fmt.Errorf("%s", p.Words())
	}
	c.inv.caggs = source.IndexBy(cas.Elems(), cas.OK(), source.ByField("view"))
	c.inv.mats = source.IndexBy(cas.Elems(), cas.OK(), source.ByField("mat"))
	for _, k := range c.inv.caggs.Keys() {
		row, l := c.inv.caggs.Get(k)
		rel, lr := c.inv.rels.Get(k)
		if l == value.Found && lr == value.Found && !source.SameField(row, rel, "oid").True() {
			return fmt.Errorf("sql:caggs: an aggregate is not the relation of that name sql:catalog read")
		}
	}

	// A job without statistics has never run: its failures and last run are
	// not applicable, not zero. job_stats lists every job, with nulls for one
	// that was never planned and zeroes for one planned for later (Codex
	// review 591/3 #1), so only a count of runs above zero says it ran. A job of
	// the database itself (telemetry, a user's procedure) is on no
	// relation, and format() refuses a null name (Codex review 591/2 #1).
	jobs, p := c.src.Query("sql:jobs", c.Cfg.DB, nil, `
select j.job_id as id, j.proc_name as proc,
       case when j.proc_schema <> '_timescaledb_functions' then 'other'
            when j.proc_name = 'policy_retention' then 'retention'
            when j.proc_name = 'policy_compression' then 'compression'
            when j.proc_name = 'policy_refresh_continuous_aggregate' then 'refresh'
            else 'other' end as policy,
       j.hypertable_schema || '.' || j.hypertable_name as hypertable,
       case when j.hypertable_name is not null
            then to_regclass(format('%I.%I', j.hypertable_schema, j.hypertable_name))::oid::text end as oid,
       (select to_regclass(format('%I.%I', h.schema_name, h.table_name))::oid::text from _timescaledb_catalog.hypertable h
         where j.proc_schema = '_timescaledb_functions'
           and h.id::text = (j.config ->> case when j.proc_name = 'policy_refresh_continuous_aggregate'
                                               then 'mat_hypertable_id' else 'hypertable_id' end)) as target,
       extract(epoch from j.schedule_interval) as every,
       extract(year from j.schedule_interval) <> 0 or extract(month from j.schedule_interval) <> 0 as every_months,
       case when not j.scheduled then 'not scheduled'
            when s.next_start = 'infinity'::timestamptz then 'next start infinity' end as paused,
       to_char(s.last_successful_finish at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"') as last_success,
       s.last_run_status as last_status, s.total_failures as failures, s.total_runs is not null and s.total_runs > 0 as has_run,
       case when j.proc_schema = '_timescaledb_functions' then to_jsonb(array(
         select jsonb_build_object('k', k, 't', jsonb_typeof(j.config -> k),
                                   's', case when jsonb_typeof(j.config -> k) = 'string' and pg_input_is_valid(j.config ->> k, 'interval')
                                             then ((j.config ->> k)::interval)::text end)
           from unnest(array['drop_after', 'drop_created_before', 'compress_after', 'compress_created_before', 'start_offset', 'end_offset', 'max_runtime']) k
          where j.config ? k order by k)) end as settings
from timescaledb_information.jobs j left join timescaledb_information.job_stats s using (job_id)
order by 1`)
	if p != nil {
		return fmt.Errorf("%s", p.Words())
	}
	rowsJ := jobs.Elems()
	if ids := source.IndexBy(rowsJ, jobs.OK(), source.ByNumber("id")); len(ids.Keys()) != len(rowsJ) {
		jobs.Fail("", "a job listed twice")
	}
	for _, r := range rowsJ {
		j := c.job(r)
		if err := c.bindJob(r, &j); err != nil {
			if ps := c.src.ProblemsSince(mark); len(ps) > 0 {
				return fmt.Errorf("%s", ps[0].Words()) // a row not read binds to nothing
			}
			return err
		}
		c.s.Jobs = append(c.s.Jobs, j)
	}

	// Whether compression is on is the hypertable's own column: the stats
	// function returns no row for a hypertable without it, and none for one
	// with it that has no chunk yet (Codex review 591/3 #1). Its counts and
	// byte totals are null until a chunk is compressed.
	cs, p := c.src.Query("sql:compression", c.Cfg.DB, nil, `
select format('%s.%s', h.hypertable_schema, h.hypertable_name) as ht,
       format('%I.%I', h.hypertable_schema, h.hypertable_name)::regclass::oid::text as oid, h.compression_enabled as enabled, s.total_chunks as chunks,
       s.number_compressed_chunks as compressed,
       s.before_compression_total_bytes as before, s.after_compression_total_bytes as after
from timescaledb_information.hypertables h
left join lateral public.hypertable_compression_stats(format('%I.%I', h.hypertable_schema, h.hypertable_name)::regclass) s on true`)
	if p != nil {
		return fmt.Errorf("%s", p.Words())
	}
	c.inv.compr = source.IndexBy(cs.Elems(), cs.OK(), source.ByField("ht"))
	if err := c.eachOneRelation("sql:compression", c.inv.compr); err != nil {
		return err
	}

	// What a day of data costs once compressed: the compressed chunks'
	// bytes over the days their ranges span, of chunks whose range ends
	// in the last 30 days. Older history may have been backfilled, at
	// another density than a day written now, so its span says nothing of
	// what a day costs (Codex review 345 #8).
	sp, p := c.src.Query("sql:chunk-span", c.Cfg.DB, nil, `
select format('%s.%s', h.hypertable_schema, h.hypertable_name) as ht,
       format('%I.%I', h.hypertable_schema, h.hypertable_name)::regclass::oid::text as oid, sum(d.total_bytes) as bytes,
       round(sum(extract(epoch from (ch.range_end - ch.range_start))) / 86400.0, 6) as days
from timescaledb_information.hypertables h
cross join lateral public.chunks_detailed_size(format('%I.%I', h.hypertable_schema, h.hypertable_name)::regclass) d
join timescaledb_information.chunks ch on ch.chunk_schema = d.chunk_schema and ch.chunk_name = d.chunk_name
where ch.is_compressed and ch.range_start is not null and ch.range_end is not null
  and ch.range_end > now() - interval '30 days' and ch.range_end <= now()
group by 1, 2`)
	if p != nil {
		return fmt.Errorf("%s", p.Words())
	}
	c.inv.chunks = source.IndexBy(sp.Elems(), sp.OK(), source.ByField("ht"))
	if err := c.eachOneRelation("sql:chunk-span", c.inv.chunks); err != nil {
		return err
	}
	if ps := c.src.ProblemsSince(mark); len(ps) > 0 {
		return fmt.Errorf("%s", ps[0].Words())
	}
	c.inv.catalog = true
	return nil
}

// eachOneRelation: every key of a per-hypertable read is a relation the
// catalog read lists, once. A hypertable missing from such a read has no
// compressed chunks, which is a statement; so a row under another name is
// not one to pass over, and two rows are not none.
func (c *Collector) eachOneRelation(read string, x *source.Index) error {
	for _, k := range x.Keys() {
		row, l := x.Get(k)
		if l != value.Found {
			return fmt.Errorf("%s: a hypertable has more than one row, or a row could not be read", read)
		}
		rel, l := c.inv.rels.Get(k)
		if l != value.Found {
			return fmt.Errorf("%s: a row names a hypertable that sql:catalog does not list once", read)
		}
		// each statement has its own snapshot: a table dropped and made
		// again between them keeps its name, not its oid
		if !source.SameField(row, rel, "oid").True() {
			return fmt.Errorf("%s: a row's hypertable is not the relation of that name sql:catalog read", read)
		}
	}
	return nil
}

// bindJob names the relation a job is on: the one its policy acts on, which
// is the hypertable its own config names, not the one the job is listed
// under (Codex review 591/2 #2). An aggregate's policies act on the
// materialization behind it and are listed under either name; they are the
// aggregate's. A policy bound to no relation the catalog read lists would be
// one that no table shows, so it is refused.
func (c *Collector) bindJob(r *source.Doc, j *snapshot.Job) error {
	rel, l := c.inv.rels.Named(r, "hypertable")
	if l == value.Found && !source.SameField(r, rel, "oid").True() {
		return fmt.Errorf("sql:jobs: a job's relation is not the relation of that name sql:catalog read")
	}
	if _, policy := policySettings[j.Policy.Text]; !policy {
		return nil
	}
	if l == value.Absent {
		if mat, lm := c.inv.mats.Named(r, "hypertable"); lm == value.Found {
			rel, l = c.inv.rels.Named(mat, "view")
			if l == value.Found && !source.SameText(r, "oid", rel, "target").True() {
				return fmt.Errorf("sql:jobs: a job's relation is not the materialization of that name sql:catalog read")
			}
		}
	}
	if l != value.Found || !source.SameField(r, rel, "target").True() {
		return fmt.Errorf("sql:jobs: a policy does not act on the relation it is listed under")
	}
	j.Hypertable = rel.Name(c.names, value.NRelation, "name", "")
	return nil
}

func (c *Collector) job(r *source.Doc) snapshot.Job {
	ran := r.Flag("has_run")
	j := snapshot.Job{ID: r.Num("id", value.Count), Every: r.Num("every", value.Seconds),
		Proc: r.Name(c.names, value.NProc, "proc", ""), Policy: r.Enum("policy", "job.policy"),
		Hypertable:    r.OptName(c.names, value.NRelation, "hypertable", ""),
		LastSuccess:   r.OptTime("last_success"),
		LastStatus:    value.WhenRead(ran, func() value.Value { return r.OptEnum("last_status", "job.status") }, value.NAWord("job.status")),
		TotalFailures: value.WhenRead(ran, func() value.Value { return r.Num("failures", value.Count) }, value.NA(value.Count, "")),
		Paused:        r.OptEnum("paused", "job.paused"),
		Settings:      map[string]value.Value{}}
	if months := r.Flag("every_months"); !months.Known() {
		j.Every = value.Unread(value.Seconds, months.Why)
	} else if months.True() {
		j.Every = value.As(j.Every, value.Estimate, value.Calendar)
	}
	if !j.Policy.Known() {
		// the policy word is the query's own: another is a fault in the read
		r.Fail("policy", "not a policy word")
		return j
	}
	need, builtin := policySettings[j.Policy.Text]
	if !builtin {
		return j
	}
	// A policy's config names its settings: null is unbounded, an integer
	// time column's number is no interval and is not read as one, and a
	// policy without the setting that defines it is a fault in the read, not
	// a policy without one.
	set := source.IndexBy(r.Items("settings"), r.OK(), source.ByField("k"))
	// Only the policy's own settings are published, and one rule counts
	// for the catalog, CI and the live read: every defining key of every
	// policy, every occurrence of it. A key repeated counts as present; a
	// key of another policy makes this one's not known (entry 4 #2).
	own, foreign := map[string]bool{}, false
	for _, group := range need {
		for _, k := range group {
			own[k] = true
		}
	}
	// the keys of the two policies the catalog and CI hold: a refresh
	// offset beside a compression key is not one of them, there or here
	// (entry 10 #5)
	for _, p := range []string{"retention", "compression"} {
		for _, group := range policySettings[p] {
			for _, k := range group {
				if _, l := set.Get(k); !own[k] && l != value.Absent {
					foreign = true
				}
			}
		}
	}
	for _, k := range value.Words["job.setting"] {
		if !own[k] {
			continue
		}
		switch x, l := set.Get(k); l {
		case value.Found:
			j.Settings[k] = x.Interval("t", "s", openEnded[j.Policy.Text])
		case value.Absent:
		default:
			j.Settings[k] = value.UnreadWord("interval", l.Why())
		}
	}
	// exactly one of each group defines the policy: two (data age and
	// creation age) leave which one TimescaleDB applies to its code, so
	// neither is read (Codex review 369 #6)
	for _, group := range need {
		var present []string
		for _, k := range group {
			if _, l := set.Get(k); l != value.Absent {
				present = append(present, k)
			}
		}
		switch {
		case len(present) == 0:
			r.Fail("settings", "the policy's defining setting is missing")
		case len(present) == 1 && !foreign:
		default:
			for _, k := range present {
				j.Settings[k] = value.UnreadWord("interval", value.Conflict)
			}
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

// openEnded are the policies whose settings may be null: an end of a
// refresh window is then open. A retention or compression age is an age.
var openEnded = map[string]bool{"refresh": true}

// ---- pods, volumes, nodes

// readPods finds which controller holds each claim: a pod's owner is its
// controller reference, and a ReplicaSet's own controller when it has one,
// each matched by uid (brief P2). Two pods of different owners mounting one
// claim give no owner.
func (c *Collector) readPods() error {
	pods, p := c.src.Kube("kube:pods", source.Pods, "")
	if p != nil {
		return fmt.Errorf("%s", p.Words())
	}
	rsl, p := c.src.Kube("kube:replicasets", source.ReplicaSets, "")
	if p != nil {
		return fmt.Errorf("%s", p.Words())
	}
	rss := source.IndexBy(rsl.Items("items"), rsl.OK(), source.ByNamespacedName)
	idx := source.IndexBy(pods.Items("items"), pods.OK(), source.ByNamespacedName)
	held := map[string][]owned{}
	holders, makers := map[string][]*source.Doc{}, map[string]*source.Doc{}
	running, logPods := map[string]map[string]bool{}, map[string]string{}
	for _, key := range idx.Keys() {
		pod, l := idx.Get(key)
		if l != value.Found {
			continue // a duplicate is refused by the read itself
		}
		// Succeeded and Failed pods hold no volume and run nothing; a phase
		// that cannot be read may hold one.
		if value.IsAny(pod.Enum("status.phase", "pod.phase"), "Succeeded", "Failed").True() {
			continue
		}
		claims, own, ok := source.Claims(pod)
		if !ok {
			return fmt.Errorf("kube:pods: pod %s: its volumes could not be read", key)
		}
		owner, uid := c.ownerOf(key, pod, rss)
		if ns, name, _ := strings.Cut(key, "/"); c.inScope(ns) {
			cts, ok := containersOf(pod)
			if !ok {
				return fmt.Errorf("kube:pods: pod %s: its containers could not be read", key)
			}
			// an owner that cannot be named counts as one of its own: it
			// still makes the container name shared
			// and two incarnations of one owner (one kind and name, two
			// uids) are two owners (Codex review 369 #8)
			who := value.Format(owner) + " " + uid
			if !owner.Known() {
				who = "pod " + key
			}
			for ct, runs := range cts {
				k := ns + "/" + ct
				if running[k] == nil {
					running[k] = map[string]bool{}
				}
				if prev, seen := running[k][who]; seen {
					runs = runs && prev
				}
				running[k][who] = runs
				logPods[ns+"/"+name+"/"+ct] = who
			}
		}
		for _, cl := range claims {
			held[cl] = append(held[cl], owned{owner, uid})
			holders[cl] = append(holders[cl], pod)
		}
		for _, cl := range own {
			held[cl] = append(held[cl], owned{owner, uid})
			makers[cl] = pod
		}
	}
	if ps := pods.Problems(); len(ps) > 0 {
		return fmt.Errorf("%s", ps[0].Words())
	}
	c.inv.running, c.inv.logPods, c.inv.holders, c.inv.makers = running, logPods, holders, makers
	c.inv.owners = map[string]value.Value{}
	for cl, os := range held {
		c.inv.owners[cl] = agreeOwners(os)
	}
	return nil
}

// containerLists are the three places a pod lists containers, and where
// each one's status is: an init container that never ends is a sidecar, a
// debug container is ephemeral, and all of them write logs.
var containerLists = [][2]string{
	{"spec.containers", "status.containerStatuses"},
	{"spec.initContainers", "status.initContainerStatuses"},
	{"spec.ephemeralContainers", "status.ephemeralContainerStatuses"},
}

// containersOf is the containers of a pod that run now (true) or may
// (false), from each one's own state, whatever the pod's phase: a Pending
// pod runs its init containers, and a Running one may hold a container
// still waiting (Codex review 369 #2) or one that fails its readiness probe
// and runs (phase 1ma). One whose state cannot be read is not "not
// running" (entry 4 #4), nor is any container of a pod whose node stopped
// reporting or whose statuses name a container its spec does not. ok is
// false when the containers themselves could not be read.
func containersOf(pod *source.Doc) (cts map[string]bool, ok bool) {
	phase := pod.Enum("status.phase", "pod.phase")
	unsure := !phase.Known() || value.Is(phase, "Unknown").True()
	// a pod no node has taken runs nothing, and has no statuses yet
	if value.Is(phase, "Pending").True() && value.Not(pod.NonEmpty("spec.nodeName")).True() {
		return nil, true
	}
	cts = map[string]bool{}
	for _, at := range containerLists {
		items := pod.OptItems(at[0])
		if at[0] == "spec.containers" {
			items = pod.Items(at[0])
		}
		spec := source.IndexBy(items, pod.OK(), source.ByField("name"))
		if !spec.Whole() {
			return nil, false
		}
		st := source.IndexBy(pod.OptItems(at[1]), pod.OK(), source.ByField("name"))
		for _, ct := range st.Keys() {
			if _, l := spec.Get(ct); l == value.Absent {
				// the answer contradicts itself
				unsure = true
				cts[ct] = false
			}
		}
		for _, ct := range spec.Keys() {
			runs := false
			if s, l := st.Get(ct); l == value.Found {
				f := s.Running()
				if f.Known() && !f.True() && !unsure {
					continue
				}
				runs = f.True()
			}
			cts[ct] = runs
		}
	}
	if unsure {
		for ct := range cts {
			cts[ct] = false
		}
	}
	return cts, true
}

// storePod is the one pod that holds a store's claim: the pod the store's
// numbers must come from.
func (c *Collector) storePod(claim string) (source.Pod, bool) {
	if ps := c.inv.holders[claim]; len(ps) == 1 {
		return source.PodOf(ps[0])
	}
	return source.Pod{}, false
}

// owned is an owner as rendered and the uid of the object it names.
type owned struct {
	name value.Value
	uid  string
}

// agreeOwners is the one owner of every pod mounting a claim: their names
// agree, and so do the uids behind them. Two controllers of one kind and
// name (an owner deleted and created again) render alike and are not one
// owner (Codex review 369 #8, 345 #7).
func agreeOwners(os []owned) value.Value {
	names := make([]value.Value, len(os))
	uids := map[string]bool{}
	for i, o := range os {
		names[i] = o.name
		uids[o.uid] = true
	}
	v := value.Agree(value.Name, names...)
	if v.Known() && len(uids) != 1 {
		return value.UnreadName(value.NOwner, value.Conflict)
	}
	return v
}

// ownerOf is the owner of the pod at key (namespace/name), and the uid of
// the object that owner names: the pod's own, its controller's, or the
// Deployment's behind its ReplicaSet. The uid is kept beside the rendered
// name, which drops it, so owners are compared with it (Codex review 369
// #8). An owner not read has no uid.
func (c *Collector) ownerOf(key string, pod *source.Doc, rss *source.Index) (value.Value, string) {
	ns, name, _ := strings.Cut(key, "/")
	ref, l := pod.Controller()
	switch l {
	case value.Absent:
		self, ok := source.Self(pod)
		if !ok {
			return value.UnreadName(value.NOwner, value.Missing), ""
		}
		return c.names.N(value.NOwner, "Pod/"+name, ""), self.UID
	case value.Found:
	default:
		return value.UnreadName(value.NOwner, l.Why()), ""
	}
	if ref.Kind != "ReplicaSet" {
		return c.names.N(value.NOwner, ref.Kind+"/"+ref.Name, ""), ref.UID
	}
	rs, l := rss.Get(ns + "/" + ref.Name)
	if l != value.Found {
		return value.UnreadName(value.NOwner, l.Why()), ""
	}
	if f := source.ControlledBy(pod, rs); !f.True() {
		// the ReplicaSet of that name is not the one the pod names
		return value.UnreadName(value.NOwner, value.Conflict), ""
	}
	switch dref, l := rs.Controller(); l {
	case value.Found:
		return c.names.N(value.NOwner, dref.Kind+"/"+dref.Name, ""), dref.UID
	case value.Absent:
		return c.names.N(value.NOwner, "ReplicaSet/"+ref.Name, ""), ref.UID
	default:
		return value.UnreadName(value.NOwner, l.Why()), ""
	}
}

type lhVol struct {
	actual, replicas, healthy, rebuilding, robustness, state value.Value
}

// longhornVolume is the Longhorn volume behind a claim's PersistentVolume:
// the one whose name is the PV's CSI volume handle (the PV names it, K5;
// the volume's own kubernetesStatus may be history, O5). A replica is
// healthy when the volume's one active engine has it in mode RW; WO is
// rebuilding (the engine's replicaModeMap is the field that qualifies a
// replica, not the Replica object's running state).
func longhornVolume(v *source.Doc, engines *source.Index, ep *source.Problem) lhVol {
	lv := lhVol{actual: v.Num("status.actualSize", value.Bytes), replicas: v.Num("spec.numberOfReplicas", value.Count),
		robustness: v.Enum("status.robustness", "longhorn.robustness"), state: v.Enum("status.state", "longhorn.state")}
	attached := value.Is(lv.state, "attached")
	both := func(x value.Value) { lv.healthy, lv.rebuilding = x, x }
	name, _ := v.Object()
	switch {
	case ep != nil:
		both(value.Unread(value.Count, value.ReadFailed))
		return lv
	}
	e, l := engines.Get(name.Name)
	switch l {
	case value.Found:
	case value.Absent:
		// attached with no active engine is a fault; detached has none
		both(value.When(attached, value.Unread(value.Count, value.Missing), value.NA(value.Count, "")))
		return lv
	default:
		both(value.Unread(value.Count, l.Why()))
		return lv
	}
	if own := source.OwnedBy(e, v); !own.True() {
		// an engine of an earlier volume of the name
		both(value.Unread(value.Count, value.Conflict))
		return lv
	}
	modes, ok := e.EnumMap("status.replicaModeMap", "longhorn.mode")
	if !ok || len(modes) == 0 {
		both(value.When(attached, value.Unread(value.Count, value.Missing), value.NA(value.Count, "")))
		return lv
	}
	var rw, wo []value.Value
	for _, m := range modes {
		rw, wo = append(rw, value.Is(m, "RW")), append(wo, value.Is(m, "WO"))
	}
	lv.healthy, lv.rebuilding = value.CountTrue(rw...), value.CountTrue(wo...)
	return lv
}

func (c *Collector) warn(p source.Problem) {
	for _, w := range c.s.Warnings {
		if w == p {
			return
		}
	}
	c.s.Warnings = append(c.s.Warnings, p)
}

const longhornDriver = "driver.longhorn.io"

func (c *Collector) readVolumes() {
	mark := c.src.Mark()
	defer func() {
		c.inv.volProblems = c.src.ProblemsSince(mark)
		for _, p := range c.inv.volProblems {
			c.warn(p)
		}
	}()
	pvcs, p := c.src.Kube("kube:pvcs", source.PVCs, "")
	if p != nil {
		c.s.VolumesNotRead = true
		return
	}
	pvl, p := c.src.Kube("kube:pvs", source.PVs, "")
	if p != nil {
		c.s.VolumesNotRead = true
		return
	}
	pvs := source.IndexBy(pvl.Items("items"), pvl.OK(), source.ByName)
	lhl, lp := c.src.Kube("kube:longhorn-volumes", source.LonghornVolumes, "longhorn-system")
	var lh *source.Index
	if lp == nil {
		lh = source.IndexBy(lhl.Items("items"), lhl.OK(), source.ByName)
	}
	// Only an engine that says it is active speaks for its volume; two
	// active engines for one volume are ambiguous.
	var engines *source.Index
	el, ep := c.src.Kube("kube:longhorn-engines", source.LonghornEngines, "longhorn-system")
	if ep == nil {
		var active []*source.Doc
		whole := el.OK()
		for _, e := range el.Items("items") {
			switch a := e.Flag("spec.active"); {
			case a.True():
				active = append(active, e)
			case !a.Known():
				whole = false
			}
		}
		engines = source.IndexBy(active, whole, source.ByField("spec.volumeName"))
	}
	// each claim's series as the kubelet exposes it, not a maximum by
	// claim: two kubelets reporting one claim are two readings of which one
	// is current is not known, never the larger (phase 1ma)
	kubelet := map[string]string{"job": "kubelet"}
	stats := func(v *source.Vector, p *source.Problem) map[string]value.Value {
		if p != nil {
			return nil
		}
		return v.Values(value.Bytes, kubelet, "namespace", "persistentvolumeclaim")
	}
	used := func(offset string) map[string]value.Value {
		return stats(c.promQL("promql:volume-used"+strings.ReplaceAll(offset, " ", "-"), `round(kubelet_volume_stats_used_bytes{job="kubelet"}`+offset+")"))
	}
	now, d7, d30 := used(""), used(" offset 7d"), used(" offset 30d")
	// added by the store, series by series: both figures are one kubelet's
	holds := stats(c.promQL("promql:volume-holds", `kubelet_volume_stats_used_bytes{job="kubelet"} + kubelet_volume_stats_available_bytes{job="kubelet"}`))
	// Whether the metrics store reaches back that far is its own answer: it
	// holds the kubelet's scrapes of that time or it does not. No volume's
	// sample there says only that no volume's sample was read.
	held7, held30 := c.scraped("promql:scraped-offset-7d", "kubelet", " offset 7d"), c.scraped("promql:scraped-offset-30d", "kubelet", " offset 30d")
	get := func(m map[string]value.Value, k string, absent value.Reason) value.Value {
		if m == nil {
			return value.Unread(value.Bytes, value.ReadFailed)
		}
		if v, ok := m[k]; ok {
			return v
		}
		return value.Unread(value.Bytes, absent)
	}
	idx := source.IndexBy(pvcs.Items("items"), pvcs.OK(), source.ByNamespacedName)
	for _, k := range idx.Keys() {
		ns, _, _ := strings.Cut(k, "/")
		if !c.inScope(ns) {
			continue // another tenant's, or outside what the register covers
		}
		it, l := idx.Get(k)
		if l != value.Found {
			continue
		}
		// the class as read decides; the class as written must be declared
		class := it.OptName(value.Names{}, value.NStorageClass, "spec.storageClassName", "")
		// the volume says what it is; the class only of a claim that has
		// none yet, or whose volume was not read (a claim need not name its
		// class)
		phase := it.Enum("status.phase", "pvc.phase")
		nominal := value.Is(class, "local-path")
		if class.State == value.NotApplicable {
			nominal = value.Unread(value.Flag, value.Missing)
		}
		if value.Is(phase, "Pending").True() {
			// the volume it names may not name it back yet
		} else if pv, l := source.BoundPV(it, pvs); l == value.Found {
			nominal = source.OnHost(pv)
		}
		v := snapshot.Volume{Name: c.names.N(value.NVolume, k, ""), Created: it.Time("metadata.creationTimestamp"),
			Phase:        phase,
			StorageClass: it.OptName(c.names, value.NStorageClass, "spec.storageClassName", ""),
			Nominal:      nominal}
		if o, ok := c.inv.owners[k]; ok {
			v.Owner = o
		} else {
			v.Owner = value.NAName(value.NOwner)
		}
		if pod := c.inv.makers[k]; pod != nil && !source.ControlledBy(it, pod).True() {
			// Kubernetes mounts a claim of this name only into its own pod
			v.Owner = value.UnreadName(value.NOwner, value.Conflict)
		}
		// a claim not yet bound has no capacity
		v.Capacity = value.WhenRead(value.Is(v.Phase, "Bound"), func() value.Value { return it.Quantity("status.capacity.storage") }, value.NA(value.Bytes, value.Empty))
		// A local-path volume is a host directory: the kubelet reports the
		// node's whole filesystem for it, not the volume.
		// A claim younger than the reads' lookback may be answered with its
		// predecessor's last sample.
		v.Used = value.When(nominal, value.Unread(value.Bytes, value.LocalPath), value.When(c.reaches(v.Created, 0), get(now, k, value.NoSample), value.Unread(value.Bytes, value.NoSample)))
		// What the claim's filesystem holds is less than the claim's size by
		// the filesystem's own tables, 1 to 3% here: a full volume is one
		// with nothing available, not one that uses all of its capacity.
		v.Usable = value.WhenRead(value.Is(v.Phase, "Bound"), func() value.Value {
			return value.When(nominal, v.Capacity,
				value.When(c.reaches(v.Created, 0), get(holds, k, value.NoSample), value.Unread(value.Bytes, value.NoSample)))
		}, value.NA(value.Bytes, value.Empty))
		// A sample from before the claim was created is its predecessor's,
		// under the same name: growth reaches back only within this claim's
		// own life, and a claim whose creation cannot be read has no known
		// history (Codex review 345 #3, e2#66, e4#39).
		past := func(m map[string]value.Value, days float64, reach value.Value) value.Value {
			switch own := c.reaches(v.Created, days); {
			case !own.Known():
				return value.Unread(value.Bytes, value.Missing)
			case !own.True():
				return value.NA(value.Bytes, value.Young)
			}
			return value.When(reach, get(m, k, value.NoSample), value.NA(value.Bytes, value.NoSample))
		}
		v.Growth7d = value.When(nominal, value.NA(value.Bytes, ""), value.Minus(value.Bytes, v.Used, past(d7, 7, held7)))
		v.Growth30d = value.When(nominal, value.NA(value.Bytes, ""), value.Minus(value.Bytes, v.Used, past(d30, 30, held30)))
		v.DaysToFull = value.When(nominal, value.NA(value.Days, value.NoGrowth),
			value.When(value.Positive(v.Growth7d),
				value.Div(value.Days, value.Minus(value.Bytes, v.Usable, v.Used), value.Scale(value.BytesDay, v.Growth7d, 1.0/7)),
				value.NA(value.Days, value.NoGrowth)))
		lv := c.longhornOf(it, pvs, lh, lp, engines, ep)
		v.LonghornBytes, v.Replicas, v.Healthy, v.Rebuilding, v.Robustness, v.State = lv.actual, lv.replicas, lv.healthy, lv.rebuilding, lv.robustness, lv.state
		c.s.Volumes = append(c.s.Volumes, v)
	}
	sort.SliceStable(c.s.Volumes, func(i, j int) bool { return value.Format(c.s.Volumes[i].Name) < value.Format(c.s.Volumes[j].Name) })
	if !pvcs.OK() || !idx.Whole() {
		c.s.VolumesNotRead = true
		return
	}
	c.inv.volumes = true
}

// longhornOf is the Longhorn side of a claim: not applicable when its
// volume is not Longhorn's, not read when which volume it is cannot be told.
func (c *Collector) longhornOf(pvc *source.Doc, pvs, lh *source.Index, lp *source.Problem, engines *source.Index, ep *source.Problem) lhVol {
	all := func(why value.Reason, na bool) lhVol {
		n := func(k value.Kind) value.Value {
			if na {
				return value.NA(k, "")
			}
			return value.Unread(k, why)
		}
		w := func(set string) value.Value {
			if na {
				return value.NAWord(set)
			}
			return value.UnreadWord(set, why)
		}
		return lhVol{n(value.Bytes), n(value.Count), n(value.Count), n(value.Count), w("longhorn.robustness"), w("longhorn.state")}
	}
	if value.Is(pvc.Enum("status.phase", "pvc.phase"), "Pending").True() {
		return all("", true) // may name a PV not yet bound back to it
	}
	pv, l := source.BoundPV(pvc, pvs)
	switch l {
	case value.Found:
	case value.Absent:
		// only a pending claim, above, has no volume
		pvc.Fail("spec.volumeName", "a claim that is not pending names no volume")
		return all(value.Missing, false)
	default:
		// the claim and the volume do not name each other
		pvc.Fail("spec.volumeName", "not the volume bound to this claim")
		return all(l.Why(), false)
	}
	driver, handle, l := source.CSIHandle(pv)
	switch {
	case l == value.Absent || (l == value.Found && driver != longhornDriver):
		return all("", true)
	case l != value.Found:
		return all(l.Why(), false)
	case lp != nil:
		return all(value.ReadFailed, false)
	}
	v, l := lh.Get(handle)
	if l != value.Found {
		// A Longhorn claim has a Longhorn volume: none found is a fault in
		// what was read, never a volume without replicas.
		pvc.Fail("spec.volumeName", "no Longhorn volume for a Longhorn claim")
		return all(l.Why(), false)
	}
	return longhornVolume(v, engines, ep)
}

// kubeletImages is the kubelet's default nodeStatusMaxImages: the most
// images a node's status lists.
const kubeletImages = 50

// longhornJob is the scrape job of Longhorn's managers.
const longhornJob = "longhorn-backend"

// hasNode reports a series keyed node/disk for the node.
func hasNode(m map[string]value.Value, node string) bool {
	for k := range m {
		if n, _, _ := strings.Cut(k, "/"); n == node {
			return true
		}
	}
	return false
}

func (c *Collector) readNodes() {
	mark := c.src.Mark()
	defer func() {
		for _, p := range c.src.ProblemsSince(mark) {
			c.warn(p)
		}
	}()
	nodes, p := c.src.Kube("kube:nodes", source.Nodes, "")
	if p != nil {
		c.s.NodesNotRead = true
		return
	}
	// Each series as scraped, not a maximum by address: two exporters
	// answering for one address are ambiguous, never the larger of the two
	// (Codex review 345 #3). The size and the free space are of one
	// filesystem: the one mounted at /, on one device.
	rootSize, _ := c.promQL("promql:root-size", `node_filesystem_size_bytes{mountpoint="/"}`)
	rootAvail, _ := c.promQL("promql:root-avail", `node_filesystem_avail_bytes{mountpoint="/"}`)
	size, avail := source.PairByHost(value.Bytes, rootSize, rootAvail, map[string]string{"mountpoint": "/"}, "device", "fstype")
	// Each disk's own series, summed over the disks the node's Longhorn
	// object lists: a disk with no sample leaves the total not known, and
	// one the manager reports twice is not counted twice (phase 1ma).
	lh := map[string]string{"job": longhornJob}
	disks := func(read, metric string) map[string]value.Value {
		v, p := c.promQL(read, metric+`{job="`+longhornJob+`"}`)
		if p != nil {
			return nil
		}
		return v.Values(value.Bytes, lh, "node", "disk")
	}
	lcap := disks("promql:longhorn-disk-cap", "longhorn_disk_capacity_bytes")
	luse := disks("promql:longhorn-disk-used", "longhorn_disk_usage_bytes")
	pick := func(m map[string]value.Value, k string, l value.Lookup) value.Value {
		switch {
		case l != value.Found:
			return value.Unread(value.Bytes, l.Why())
		case m == nil:
			return value.Unread(value.Bytes, value.ReadFailed)
		}
		if v, ok := m[k]; ok {
			return v
		}
		return value.Unread(value.Bytes, value.NoSample)
	}
	// Which nodes Longhorn manages is an object list, not an inference from
	// which nodes a metric happens to have.
	var lhNodes *source.Index
	if ln, p := c.src.Kube("kube:longhorn-nodes", source.LonghornNodes, "longhorn-system"); p == nil {
		lhNodes = source.IndexBy(ln.Items("items"), ln.OK(), source.ByName)
	}
	idx := source.IndexBy(nodes.Items("items"), nodes.OK(), source.ByName)
	// an address two nodes report is no one node's: its series cannot be
	// joined to either
	byAddr := map[string]int{}
	for _, name := range idx.Keys() {
		if n, l := idx.Get(name); l == value.Found {
			if a, al := source.NodeIP(n); al == value.Found {
				byAddr[a]++
			}
		}
	}
	for _, name := range idx.Keys() {
		n, l := idx.Get(name)
		if l != value.Found {
			continue
		}
		ready := n.Condition("status.conditions", "Ready")
		nd := snapshot.Node{Name: c.names.N(value.NNode, name, ""),
			Ready: value.When(ready, value.W("node.ready", "True"), value.W("node.ready", "False"))}
		// each image once, by every name it has: entries sharing any name
		// are one image listed twice, or two images claiming one name, and
		// neither is a count
		imgs := n.OptItems("status.images") // left out when it reports none
		groups, whole := source.Group(imgs, n.OK(), source.Aliases("names"))
		var sizes []value.Value
		for _, im := range imgs {
			sizes = append(sizes, im.Num("sizeBytes", value.Bytes))
		}
		// the kubelet reports at most its nodeStatusMaxImages: a list that
		// long may be cut short, and is not the node's count
		nd.ImageCount = value.CountOf(len(groups), whole && len(imgs) > 0 && len(imgs) < kubeletImages, int64(len(imgs)))
		nd.ImageBytes = value.When(value.Positive(nd.ImageCount), value.Sum(value.Bytes, sizes...), value.Of(value.Bytes, 0))
		addr, al := source.NodeIP(n)
		if al == value.Found && byAddr[addr] > 1 {
			al = value.Ambiguous
		}
		nd.RootSize, nd.RootAvail = pick(size, addr, al), pick(avail, addr, al)
		if !c.reaches(n.Time("metadata.creationTimestamp"), 0).True() {
			// the sample may be of the machine that had this name and
			// address before
			nd.RootSize, nd.RootAvail = value.Unread(value.Bytes, value.NoSample), value.Unread(value.Bytes, value.NoSample)
		}
		if lhNodes == nil {
			nd.LonghornCap, nd.LonghornUsage = value.Unread(value.Bytes, value.ReadFailed), value.Unread(value.Bytes, value.ReadFailed)
		} else {
			switch ln, l := lhNodes.Get(name); l {
			case value.Absent:
				// not a Longhorn node, unless Longhorn's own metrics report a
				// disk on it: then the list and the metrics disagree
				switch {
				case hasNode(lcap, name) || hasNode(luse, name):
					nd.LonghornCap, nd.LonghornUsage = value.Unread(value.Bytes, value.Conflict), value.Unread(value.Bytes, value.Conflict)
				case lcap == nil || luse == nil:
					nd.LonghornCap, nd.LonghornUsage = value.Unread(value.Bytes, value.ReadFailed), value.Unread(value.Bytes, value.ReadFailed)
				default:
					nd.LonghornCap, nd.LonghornUsage = value.NA(value.Bytes, ""), value.NA(value.Bytes, "")
				}
			case value.Found:
				own := c.reaches(n.Time("metadata.creationTimestamp"), 0)
				nd.LonghornCap = value.When(own, source.DiskTotal(lcap, name, ln), value.Unread(value.Bytes, value.NoSample))
				nd.LonghornUsage = value.When(own, source.DiskTotal(luse, name, ln), value.Unread(value.Bytes, value.NoSample))
			default:
				nd.LonghornCap, nd.LonghornUsage = value.Unread(value.Bytes, l.Why()), value.Unread(value.Bytes, l.Why())
			}
		}
		c.s.Nodes = append(c.s.Nodes, nd)
	}
	if !nodes.OK() || !idx.Whole() {
		c.s.NodesNotRead = true
		return
	}
	c.inv.nodes = true
}

func (c *Collector) readDatabase() {
	db := &snapshot.Database{Name: c.names.N(value.NDatabase, c.Cfg.DB.Database, ""),
		Volume: c.names.N(value.NVolume, c.Cfg.DB.Namespace+"/"+c.Cfg.DB.Pod, "")}
	// The primary's own series, not the largest of every instance and
	// cluster in the namespace: one series, from the pod whose volume the
	// snapshot names, now and 7 days ago (Codex review 345 #3, e4#24,
	// e4#43). Two series are ambiguous, not a maximum.
	sel := fmt.Sprintf(`cnpg_pg_database_size_bytes{datname=%q,namespace=%q,pod=%q}`, c.Cfg.DB.Database, c.Cfg.DB.Namespace, c.Cfg.DB.Pod)
	// the answer must be the series asked for, not any singleton
	asked := map[string]string{"datname": c.Cfg.DB.Database, "namespace": c.Cfg.DB.Namespace, "pod": c.Cfg.DB.Pod}
	now, p := c.promQL("promql:database-size", "round("+sel+")")
	if p != nil {
		c.warn(*p)
	}
	db.Bytes = now.ScalarOf(value.Bytes, asked)
	old, p := c.promQL("promql:database-size-7d", "round("+sel+" offset 7d)")
	if p != nil {
		c.warn(*p)
	}
	then := old.ScalarOf(value.Bytes, asked)
	// The pod's name outlives the pod: the size 7 days back is this
	// database's only if the volume it is on is older than that. One
	// created since holds another database, whatever its pod was called
	// (phase 1ma, as a claim's growth above).
	claim := c.Cfg.DB.Namespace + "/" + c.Cfg.DB.Pod
	v, l := c.s.Volume(claim)
	if _, ok := c.storePod(claim); !ok && l == value.Found {
		l = value.Absent // a claim of its name that no pod is on
	}
	switch l {
	case value.Found:
		db.DaysToFull = v.DaysToFull
		db.Bytes = value.When(c.reaches(v.Created, 0), db.Bytes, value.Unread(value.Bytes, value.NoSample))
		switch own := c.reaches(v.Created, 7); {
		case !own.Known():
			then = value.Unread(value.Bytes, value.Missing)
		case !own.True():
			then = value.NA(value.Bytes, value.Young)
		}
	default:
		db.DaysToFull, then = value.Unread(value.Days, l.Why()), value.Unread(value.Bytes, l.Why())
		db.Bytes = value.Unread(value.Bytes, l.Why()) // of which volume's database is not known
	}
	db.Growth7d = value.Minus(value.Bytes, db.Bytes, then)
	c.s.Database = db
}

// ageDays is how many days ago a known time was.
func (c *Collector) ageDays(v value.Value) (float64, bool) {
	t, ok := v.Time()
	if !ok {
		return 0, false
	}
	// from the one instant every metric is evaluated at, not a clock read
	// later: a claim created between the two would otherwise reach back to
	// its predecessor's sample (Codex review 466 R1 sweep)
	return time.Unix(c.src.At, 0).Sub(t).Hours() / 24, true
}

// lastActive is when the consumer last delivered. Its leader keeps the time
// in memory and leaves it out until it has delivered something itself, so a
// time left out is not a consumer that never delivered.
func lastActive(k *source.Doc) value.Value {
	v := k.OptTime("delivered.last_active")
	if v.State == value.NotApplicable {
		return value.Unread(value.Time, value.NotExposed)
	}
	return v
}

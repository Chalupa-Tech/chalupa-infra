package value

import (
	"fmt"
	"regexp"
	"sort"
	"strings"
)

// Key names a fact. Every key has one phrase in Phrases, which is the only
// place a fact's words come from: no text read from the cluster reaches a
// fact except as a checked Value in one of its slots.
type Key string

// Fact is one typed statement about a dataset: a key and a Value for each
// slot its phrase names.
type Fact struct {
	Key  Key              `json:"key"`
	Args map[string]Value `json:"args,omitempty"`
}

// Slot is one value a phrase needs.
type Slot struct {
	Name string
	Kind Kind
	Set  string // the word set of a Word, the name kind of a Name, the item kind of a List
}

// Phrase words a fact.
type Phrase struct {
	Text string // {slot} is replaced by the slot's value, written by Format
	// Subject is the slot naming what the fact is about (a consumer, a
	// volume): a claim with a subject is matched against it.
	Subject string
	Slots   []Slot
}

func s(name string, k Kind) Slot       { return Slot{Name: name, Kind: k} }
func word(name, set string) Slot       { return Slot{Name: name, Kind: Word, Set: set} }
func name(n string, k NameKind) Slot   { return Slot{Name: n, Kind: Name, Set: string(k)} }
func listOf(n string, k NameKind) Slot { return Slot{Name: n, Kind: List, Set: string(k)} }
func p(text, subject string, sl ...Slot) Phrase {
	return Phrase{Text: text, Subject: subject, Slots: sl}
}

// Phrases is the phrase table.
var Phrases = map[Key]Phrase{
	// streams
	"stream.config":    p("{retention} retention, max age {maxAge}, max bytes {maxBytes}, discard {discard}, {replicas} replicas", "", word("retention", "stream.retention"), s("maxAge", Seconds), s("maxBytes", Bytes), word("discard", "stream.discard"), s("replicas", Count)),
	"stream.consumers": p("{count} consumers listed", "", s("count", Count)),
	"stream.subjects":  p("subjects {subjects}", "", listOf("subjects", NSubject)),
	"stream.leader":    p("counts read from {server}, the stream's leader", "", name("server", NServer)),
	"stream.follower":  p("no server reported itself the stream's leader: counts are from a follower and provisional", ""),
	"stream.replicas":  p("{current} of {total} replicas current", "", s("current", Count), s("total", Count)),
	"stream.at-cap":    p("at its byte cap: holds {held} of max age {maxAge}; its discard policy (old: the oldest messages go, new: new ones are refused) is {discard}", "", s("held", Seconds), s("maxAge", Seconds), word("discard", "stream.discard")),
	"stream.settles":   p("at the current rate it settles near {bytes}, {fraction} of its cap, when max age binds", "", s("bytes", Bytes), s("fraction", Fraction)),
	"consumer":         p("{kind} consumer {consumer} ({filters}): {pending} pending, {ackPending} awaiting ack, last active {lastActive}", "consumer", word("kind", "consumer.kind"), name("consumer", NConsumer), listOf("filters", NSubject), s("pending", Count), s("ackPending", Count), s("lastActive", Time)),
	"consumer.paused":  p("consumer {consumer} is paused", "consumer", name("consumer", NConsumer)),

	// database tables
	"view.stores-nothing":  p("a plain view stores nothing", ""),
	"compression.chunks":   p("{compressed} of {chunks} chunks compressed, {before} to {after}", "", s("compressed", Count), s("chunks", Count), s("before", Bytes), s("after", Bytes)),
	"compression.none-yet": p("compression enabled, no chunks compressed yet", ""),
	"compression.off":      p("compression not enabled", ""),
	"job":                  p("{policy} job {proc} every {every}: last success {lastSuccess}, {failures} failures in total", "policy", word("policy", "job.policy"), name("proc", NProc), s("every", Seconds), s("lastSuccess", Time), s("failures", Count)),
	"job.setting":          p("{policy} job setting {setting} {interval}", "policy", word("policy", "job.policy"), word("setting", "job.setting"), word("interval", "interval")),
	"job.last-run":         p("{policy} job's last run: {status}", "policy", word("policy", "job.policy"), word("status", "job.status")),
	"job.paused":           p("{policy} job will not run: {why}", "policy", word("policy", "job.policy"), word("why", "job.paused")),
	"rows.window":          p("rows a day are the rows of the last {window}, per day", "", s("window", Seconds)),
	"time.future":          p("the newest row's time is in the future", ""),
	"hop.day":              p("its producer counted {published} messages to {stream} over the day to 10 minutes before the collection, and the table holds {held} rows of that day; they agree within {slack}, what was published in the two minutes around each end, every producer series of the day scraped in the minute before and the minute after both ends ({covered}): {agrees}; rows written twice under one identity: {doubled}", "", name("stream", NStream), s("published", Count), s("held", Count), s("slack", Count), s("covered", Flag), s("agrees", Flag), s("doubled", Count)),
	"hop.day.snapshots":    p("its producer counted {published} messages to {stream} over the day to 10 minutes before the collection, and the table holds {held} distinct messages' rows of that day (a message counts if any of its rows is there); they agree within {slack}, what was published in the two minutes around each end, every producer series of the day scraped in the minute before and the minute after both ends ({covered}): {agrees}; rows written twice under one identity: {doubled}", "", name("stream", NStream), s("published", Count), s("held", Count), s("slack", Count), s("covered", Flag), s("agrees", Flag), s("doubled", Count)),
	"bytes-day.chunks":     p("bytes a day are the compressed chunks' {bytes} over the {days} days they span", "", s("bytes", Bytes), s("days", Days)),

	// volumes
	"volume":          p("volume {volume}: {used} used of {capacity}, growth over 7 days {growth}", "volume", name("volume", NVolume), s("used", Bytes), s("capacity", Bytes), s("growth", Bytes)),
	"volume.young":    p("volume {volume} was created {days} days ago: a store with an age-based retention may still be filling, so the projection is an upper bound on risk", "volume", name("volume", NVolume), s("days", Days)),
	"volume.phase":    p("volume {volume}: PVC phase {phase}", "volume", name("volume", NVolume), word("phase", "pvc.phase")),
	"volume.nominal":  p("volume {volume} is local-path: its capacity is nominal, not enforced; the node's free space is the real limit", "volume", name("volume", NVolume)),
	"volume.replicas": p("volume {volume}: {configured} replicas configured, {healthy} healthy, {rebuilding} rebuilding, Longhorn robustness {robustness}", "volume", name("volume", NVolume), s("configured", Count), s("healthy", Count), s("rebuilding", Count), word("robustness", "longhorn.robustness")),

	// observability stores
	"store.retention-flag": p("retentionPeriod flag {flag}", "", word("flag", "duration-flag")),
	"store.ingest":         p("ingest {bytes} a day before compression", "", s("bytes", BytesDay)),
	"store.dropped":        p("{rows} rows dropped in the last day", "", s("rows", Count)),
	"store.dropped-start":  p("{rows} rows dropped since the process started", "", s("rows", Count)),
	"store.since-start":    p("not scraped by VictoriaMetrics: rates are means over the {days} days since the process started", "", s("days", Days)),
	"store.cap-unset":      p("no disk cap set (retention.maxDiskSpaceUsageBytes, retention.maxDiskUsagePercent)", ""),
	"vm.series":            p("rows are the series active on the last whole UTC day", ""),
	"vm.largest-metric":    p("the largest metric name holds {series} series (names in the collector's local log only)", "", s("series", Count)),
	"log.workload":         p("{workload}: {lines} log lines in the last day from pods of the names it runs now", "workload", name("workload", NWorkload), s("lines", Count)),
	"log.other":            p("{lines} log lines in the last day from every other container: undeclared, not running now, a pod since replaced, or a name two workloads share", "", s("lines", Count)),

	// backups and jobs
	"backup.phase":        p("{count} Backup objects {phase}", "phase", s("count", Count), word("phase", "backup.phase")),
	"backup.other-phase":  p("{count} Backup objects in a phase not recognised", "", s("count", Count)),
	"backup.last-failed":  p("last failed backup {time}", "", s("time", Time)),
	"backup.archiving":    p("continuous archiving (point-in-time recovery) working: {working}", "", s("working", Flag)),
	"backup.suspended":    p("a scheduled backup suspended: {suspended}", "", s("suspended", Flag)),
	"backup.recovery":     p("recoverable from {time}", "", s("time", Time)),
	"cron.schedule":       p("schedule {schedule}, last scheduled {last}", "", word("schedule", "cron"), s("last", Time)),
	"cron.suspended":      p("the CronJob is suspended", ""),
	"cron.latest":         p("latest run {run}", "", word("run", "cron.run")),
	"etcd.node":           p("{node}: {count} ready local snapshots, {bytes}, newest {newest}", "node", name("node", NNode), s("count", Count), s("bytes", Bytes), s("newest", Time)),
	"etcd.location":       p("{location}: {count} ready snapshots, {bytes}", "location", word("location", "snapshot.location"), s("count", Count), s("bytes", Bytes)),
	"etcd.not-ready":      p("{count} snapshot records not ready to use (failed or unfinished), not counted", "", s("count", Count)),
	"etcd.unknown-node":   p("{count} ready snapshots on a node not recognised", "", s("count", Count)),
	"last-success.never":  p("last success: never", ""),
	"last-success.none":   p("none of the snapshots listed now succeeded", ""),
	"rows.row-security":   p("row-level security: rows and times not visible to the collector's read-only role", ""),
	"rows.estimate":       p("rows: a planner estimate", ""),
	"rows.not-analyzed":   p("rows: not counted, the table was never analyzed", ""),
	"days-to-cap.no-proj": p("days to the cap: not projected (the store's own growth is not measured)", ""),
}

func init() {
	for k, ph := range Phrases {
		for _, sl := range ph.Slots {
			if !strings.Contains(ph.Text, "{"+sl.Name+"}") {
				panic(fmt.Sprintf("value: phrase %s does not use slot %s", k, sl.Name))
			}
		}
		for _, m := range slotRef.FindAllStringSubmatch(ph.Text, -1) {
			if _, ok := ph.slot(m[1]); !ok {
				panic(fmt.Sprintf("value: phrase %s names slot %s it does not declare", k, m[1]))
			}
		}
		if ph.Subject != "" {
			if _, ok := ph.slot(ph.Subject); !ok {
				panic(fmt.Sprintf("value: phrase %s subject %s is not a slot", k, ph.Subject))
			}
		}
	}
}

var slotRef = regexp.MustCompile(`\{([A-Za-z]+)\}`)

func (ph Phrase) slot(n string) (Slot, bool) {
	for _, sl := range ph.Slots {
		if sl.Name == n {
			return sl, true
		}
	}
	return Slot{}, false
}

// F makes a fact. It panics on a key with no phrase or on args that do not
// match the phrase's slots: both are mistakes in the collector's code, not
// in what it read.
func F(k Key, args ...any) Fact {
	if _, ok := Phrases[k]; !ok {
		panic("value: no phrase for " + string(k))
	}
	if len(args)%2 != 0 {
		panic("value: odd args for " + string(k))
	}
	f := Fact{Key: k}
	if len(args) > 0 {
		f.Args = map[string]Value{}
	}
	for i := 0; i < len(args); i += 2 {
		f.Args[args[i].(string)] = args[i+1].(Value)
	}
	if p := CheckFact(f); len(p) > 0 {
		panic(fmt.Sprintf("value: fact %s: %s", k, strings.Join(p, "; ")))
	}
	return f
}

// CheckFact returns the problems with a fact: a key with no phrase, a slot
// missing or extra, a value of the wrong kind or set, or an invalid value.
func CheckFact(f Fact) []string {
	ph, ok := Phrases[f.Key]
	if !ok {
		return []string{"no phrase for key"}
	}
	var out []string
	for _, sl := range ph.Slots {
		v, ok := f.Args[sl.Name]
		if !ok {
			out = append(out, "missing slot "+sl.Name)
			continue
		}
		if v.Kind != sl.Kind {
			out = append(out, "slot "+sl.Name+" holds "+string(v.Kind))
			continue
		}
		if (sl.Kind == Word || sl.Kind == Name) && v.Set != sl.Set {
			out = append(out, "slot "+sl.Name+" holds set "+v.Set)
		}
		if sl.Kind == List {
			for _, it := range v.Items {
				if it.Kind != Name || it.Set != sl.Set {
					out = append(out, "slot "+sl.Name+" holds an item of another kind")
				}
			}
		}
		for _, x := range Check(v) {
			out = append(out, "slot "+sl.Name+": "+x)
		}
	}
	for n := range f.Args {
		if _, ok := ph.slot(n); !ok {
			out = append(out, "extra slot "+n)
		}
	}
	sort.Strings(out)
	return out
}

// Subject is the value of the fact's subject slot, if its phrase has one.
func (f Fact) Subject() (Value, bool) {
	ph := Phrases[f.Key]
	if ph.Subject == "" {
		return Value{}, false
	}
	v, ok := f.Args[ph.Subject]
	return v, ok
}

// Words a fact: its phrase with each slot written by Format.
func (f Fact) Words() string {
	ph, ok := Phrases[f.Key]
	if !ok {
		return "(unrecognised fact)"
	}
	return slotRef.ReplaceAllStringFunc(ph.Text, func(m string) string {
		v, ok := f.Args[m[1:len(m)-1]]
		if !ok {
			return "(missing)"
		}
		return Format(v)
	})
}

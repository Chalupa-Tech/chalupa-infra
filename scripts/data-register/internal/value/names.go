package value

import (
	"regexp"
	"sort"
	"strings"
)

// Words are the fixed sets a Word value may come from. A word read from a
// response outside its set is written as unrecognised, never as itself.
var Words = map[string][]string{
	"stream.retention":    {"limits", "interest", "workqueue"},
	"stream.discard":      {"old", "new"},
	"consumer.kind":       {"durable", "ephemeral"},
	"relation.kind":       {"hypertable", "table", "cagg", "view", "matview", "foreign"},
	"longhorn.robustness": {"healthy", "degraded", "faulted", "unknown"},
	"longhorn.state":      {"attached", "detached", "attaching", "detaching", "creating", "deleting"},
	"pvc.phase":           {"Bound", "Pending", "Lost"},
	"node.ready":          {"True", "False", "Unknown"},
	"job.status":          {"Success", "Failed", "Started", "Scheduled"},
	"job.policy":          {"retention", "compression", "refresh", "other"},
	"job.setting":         {"drop_after", "drop_created_before", "compress_after", "compress_created_before", "start_offset", "end_offset", "max_runtime"},
	"job.paused":          {"not scheduled", "next start infinity"},
	// CNPG Backup phases (api/v1 backup_types.go).
	"backup.phase":      {"pending", "started", "running", "finalizing", "completed", "failed", "walArchivingFailing"},
	"snapshot.location": {"local", "s3"},
	"cron.run":          {"failed", "running", "succeeded", "unfinished", "none"},
	// What a dataset's limit is.
	"limit": {"stream-max-bytes", "volume-capacity", "volume-nominal", "store-disk-cap", "database-volume"},
	// A store's retention flag value, in its documented shape (checked as a
	// pattern, see wordPatterns).
	"duration-flag": nil,
	"cron":          nil,
	"interval":      nil,
}

// wordPatterns check the sets whose members are a shape rather than a list.
var wordPatterns = map[string]*regexp.Regexp{
	"duration-flag": regexp.MustCompile(`^[0-9]+(\.[0-9]+)?[hdwy]?$`),
	// Five numeric cron fields or a named schedule.
	"cron": regexp.MustCompile(`^(@(yearly|annually|monthly|weekly|daily|midnight|hourly)|[0-9*/,?-]+( [0-9*/,?-]+){4})$`),
	// PostgreSQL interval output.
	"interval": regexp.MustCompile(`^(-?[0-9]+ (years?|mons?|days?|hours?|mins?|secs?)|[+-]?[0-9]+:[0-9]{2}:[0-9]{2}(\.[0-9]+)?)( (-?[0-9]+ (years?|mons?|days?|hours?|mins?|secs?)|[+-]?[0-9]+:[0-9]{2}:[0-9]{2}(\.[0-9]+)?))*$`),
}

// InSet reports s as a member of the word set.
func InSet(set, s string) bool {
	if re, ok := wordPatterns[set]; ok {
		return len(s) <= 100 && re.MatchString(s)
	}
	for _, w := range Words[set] {
		if w == s {
			return true
		}
	}
	return false
}

// UnreadWord is a word of the set that was not read.
func UnreadWord(set string, why Reason) Value {
	return Value{State: NotRead, Kind: Word, Set: set, Why: why}
}

// NAWord is a word of the set with nothing to say.
func NAWord(set string) Value { return Value{State: NotApplicable, Kind: Word, Set: set} }

// UnreadName is a name of the kind that was not read.
func UnreadName(k NameKind, why Reason) Value {
	return Value{State: NotRead, Kind: Name, Set: string(k), Why: why}
}

// NAName is a name of the kind that does not apply.
func NAName(k NameKind) Value { return Value{State: NotApplicable, Kind: Name, Set: string(k)} }

// W is the word s of the set, or a withheld word when s is not in it.
func W(set, s string) Value {
	if _, ok := Words[set]; !ok {
		panic("value: unknown word set " + set)
	}
	if !InSet(set, s) {
		return Value{State: Withheld, Kind: Word, Set: set, Why: Unrecognised}
	}
	return Value{State: Measured, Kind: Word, Set: set, Text: s}
}

// NameKind says what a name names; each has a shape it must have, and
// some must also be declared by a contract.
type NameKind string

const (
	NVolume       NameKind = "volume"        // namespace/name of a PVC
	NNamespace    NameKind = "namespace"     // a Kubernetes namespace
	NNode         NameKind = "node"          // a Kubernetes node
	NServer       NameKind = "server"        // a NATS server (its pod name)
	NStorageClass NameKind = "storage-class" // a StorageClass
	NOwner        NameKind = "owner"         // Kind/name of a pod's owner
	NWorkload     NameKind = "workload"      // namespace/container of a running pod
	NRelation     NameKind = "relation"      // schema.name in the market database
	NProc         NameKind = "proc"          // a TimescaleDB job's procedure
	NDatabase     NameKind = "database"      // a PostgreSQL database
	NStream       NameKind = "stream"        // a JetStream stream a contract measures
	NConsumer     NameKind = "consumer"      // a consumer a contract declares for its stream
	NSubject      NameKind = "subject"       // a subject or filter a contract declares for its stream
)

var (
	reDNS      = regexp.MustCompile(`^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$`)
	reRelation = regexp.MustCompile(`^[a-z_][a-z0-9_]*\.[a-z_][a-z0-9_$]*$`)
	reOwner    = regexp.MustCompile(`^[A-Z][A-Za-z]*/[a-z0-9]([-a-z0-9.]*[a-z0-9])?$`)
	reIdent    = regexp.MustCompile(`^[a-z_][a-z0-9_$]*$`)
	reStream   = regexp.MustCompile(`^[A-Za-z0-9_-]+$`)
	reSubject  = regexp.MustCompile(`^[A-Za-z0-9_*>-]+(\.[A-Za-z0-9_*>-]+)*$`)
)

func dns(s string) bool { return len(s) <= 253 && reDNS.MatchString(s) }

func pair(s string) bool {
	a, b, ok := strings.Cut(s, "/")
	return ok && dns(a) && dns(b)
}

// nameShapes is the shape each kind of name must have. Accepted residual:
// a value with a name's shape passes the shape check; the declared kinds
// (stream, consumer, subject) must also be named by a contract, and the
// sentinel tests list the shape-only kinds with the reason each is allowed.
var nameShapes = map[NameKind]func(string) bool{
	NVolume:       pair,
	NNamespace:    dns,
	NNode:         dns,
	NServer:       dns,
	NStorageClass: dns,
	NOwner:        func(s string) bool { return len(s) <= 253 && reOwner.MatchString(s) },
	NWorkload:     pair,
	NRelation:     func(s string) bool { return len(s) <= 253 && reRelation.MatchString(s) },
	NProc:         func(s string) bool { return len(s) <= 63 && reIdent.MatchString(s) },
	NDatabase:     func(s string) bool { return len(s) <= 63 && reIdent.MatchString(s) },
	NStream:       func(s string) bool { return len(s) <= 255 && reStream.MatchString(s) },
	NConsumer:     func(s string) bool { return len(s) <= 255 && reStream.MatchString(s) },
	NSubject:      func(s string) bool { return len(s) <= 255 && reSubject.MatchString(s) },
}

// NameKinds lists every kind of name, sorted.
func NameKinds() []NameKind {
	out := make([]NameKind, 0, len(nameShapes))
	for k := range nameShapes {
		out = append(out, k)
	}
	sort.Slice(out, func(i, j int) bool { return out[i] < out[j] })
	return out
}

// Declared is what the contracts declare: the names that must be declared
// to be written. A nil Declared checks shape only (the offline seal of a
// snapshot whose run-time allowlists are gone).
type Declared struct {
	Streams   map[string]bool            // measure targets of nats-stream contracts
	Consumers map[string]map[string]bool // stream -> consumer names its contract declares
	Subjects  map[string]map[string]bool // stream -> subjects and filters its contract declares
	Relations map[string]bool            // relations database contracts name
	Workloads map[string]bool            // namespace/container of running pods (collect only)
}

// Names checks names when they are made.
type Names struct{ D *Declared }

// N is the name s of kind k, or a withheld name. scope is the stream a
// consumer or subject belongs to.
func (n Names) N(k NameKind, s, scope string) Value {
	shape, ok := nameShapes[k]
	if !ok {
		panic("value: unknown name kind " + string(k))
	}
	v := Value{State: Measured, Kind: Name, Set: string(k), Text: s}
	if !shape(s) || !n.declared(k, s, scope) {
		return Value{State: Withheld, Kind: Name, Set: string(k), Why: Unreviewed}
	}
	return v
}

func (n Names) declared(k NameKind, s, scope string) bool {
	d := n.D
	if d == nil {
		return true
	}
	switch k {
	case NStream:
		return d.Streams[s]
	case NConsumer:
		return d.Consumers[scope][s]
	case NSubject:
		return d.Subjects[scope][s]
	case NWorkload:
		return d.Workloads == nil || d.Workloads[s]
	case NRelation:
		// a contract or the schema catalog (the repository's migrations)
		// declares it, or TimescaleDB generated it from a number
		return d.Relations[s] || materialized.MatchString(s)
	case NProc:
		return procs[s]
	}
	return true
}

var materialized = regexp.MustCompile(`^_timescaledb_internal\._materialized_hypertable_[0-9]{1,9}$`)

// procs are the job procedures a name may be: TimescaleDB's own policies,
// and the functions the repository's migrations define for jobs
// (k8s/apps/schwab/timescaledb/migrations/002 and 006).
var procs = map[string]bool{
	"policy_compression": true, "policy_retention": true, "policy_refresh_continuous_aggregate": true,
	"policy_reorder": true, "policy_job_stat_history_retention": true, "policy_telemetry": true, "policy_job_error_retention": true,
	"merge_quote_candles": true, "merge_quote_candles_1h": true, "merge_quote_candles_1d": true,
}

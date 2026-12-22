// Package snapshot is measured.json: what one read-only collection found.
// Every number, time, word and name in it is a value.Value; everything said
// about a dataset is a value.Fact worded by the phrase table; every failure
// is a source.Problem. No string read from the cluster is stored except as
// a checked name or a word from a fixed set.
package snapshot

import (
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/source"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

// Snapshot is measured.json.
type Snapshot struct {
	CollectedAt string              `json:"collectedAt"`
	Datasets    map[string]*Dataset `json:"datasets"` // by contract id
	Streams     []Stream            `json:"streams"`
	Relations   []Relation          `json:"relations"`
	Jobs        []Job               `json:"jobs"`
	Volumes     []Volume            `json:"volumes"`
	Nodes       []Node              `json:"nodes"`
	Database    *Database           `json:"database,omitempty"`
	// Warnings are reads of shared lists that went wrong; each dataset that
	// needed one also says so in its own Problems.
	Warnings []source.Problem `json:"warnings,omitempty"`
	// AllowedErrors: collect was run with -allow-errors over problems.
	AllowedErrors bool `json:"allowedErrors,omitempty"`
	// VolumesNotRead and NodesNotRead: the list failed, so the table is
	// empty because nothing was read, not because there is nothing.
	VolumesNotRead bool `json:"volumesNotRead,omitempty"`
	NodesNotRead   bool `json:"nodesNotRead,omitempty"`
}

// Scope is the namespaces the register covers: volumes, workloads and logs
// of any other are not collected, and the report says so.
var Scope = []string{"schwab-ddowell", "nats", "observability", "openbao"}

// Dataset is one contract's measurements.
type Dataset struct {
	// Selector is the contract's measure (kind|target|timeColumn) this was
	// collected for; check rejects a dataset whose contract has changed it.
	Selector    string           `json:"selector"`
	Rows        value.Value      `json:"rows"`
	RowsPerDay  value.Value      `json:"rowsPerDay"`
	Bytes       value.Value      `json:"bytes"`
	BytesPerDay value.Value      `json:"bytesPerDay"`
	Oldest      value.Value      `json:"oldest"`
	Newest      value.Value      `json:"newest"`
	LastSuccess value.Value      `json:"lastSuccess"`
	Limit       *Limit           `json:"limit,omitempty"`
	Facts       []value.Fact     `json:"facts,omitempty"`
	Problems    []source.Problem `json:"problems,omitempty"`
}

// Limit is what bounds a dataset's size.
type Limit struct {
	Kind  value.Value `json:"kind"`  // a word of set "limit"
	Bytes value.Value `json:"bytes"` // the limit
	Used  value.Value `json:"used"`  // fraction of the limit used now
	// DaysTo is the projected days until the limit at the current growth.
	DaysTo value.Value `json:"daysTo"`
	// AtCap is set from the size and the limit alone, never from a
	// projection: a store at or over its cap is at its cap.
	AtCap value.Value `json:"atCap"`
}

// NewDataset is a dataset with every column not read until a recipe reads it.
func NewDataset(selector string) *Dataset {
	return &Dataset{Selector: selector,
		Rows: value.Unread(value.Count, value.ReadFailed), RowsPerDay: value.Unread(value.PerDay, value.ReadFailed),
		Bytes: value.Unread(value.Bytes, value.ReadFailed), BytesPerDay: value.Unread(value.BytesDay, value.ReadFailed),
		Oldest: value.NA(value.Time, ""), Newest: value.NA(value.Time, ""), LastSuccess: value.NA(value.Time, ""),
	}
}

// Stream is one JetStream stream as its leader reported it.
type Stream struct {
	Name      value.Value `json:"name"`
	Subjects  value.Value `json:"subjects"`
	Retention value.Value `json:"retention"`
	MaxAge    value.Value `json:"maxAge"`   // seconds; n/a is unlimited
	MaxBytes  value.Value `json:"maxBytes"` // n/a is unlimited
	Discard   value.Value `json:"discard"`
	Replicas  value.Value `json:"replicas"`
	Messages  value.Value `json:"messages"` // provisional when no leader reported
	Bytes     value.Value `json:"bytes"`
	FirstTime value.Value `json:"firstTime"`
	// Leader is the server whose report gave the counts; withheld/not read
	// when none said it led.
	Leader          value.Value `json:"leader"`
	ReplicasCurrent value.Value `json:"replicasCurrent"`
	ReplicasTotal   value.Value `json:"replicasTotal"`
	Consumers       []Consumer  `json:"consumers"`
	// ConsumersListed is how many consumers the leader's whole list held, known only when that list was read whole: the stream's own consumer_count equals the distinct consumers listed.
	ConsumersListed value.Value `json:"consumersListed"`
}

type Consumer struct {
	Name       value.Value `json:"name"`
	Kind       value.Value `json:"kind"` // durable or ephemeral
	Filters    value.Value `json:"filters"`
	Pending    value.Value `json:"pending"`
	AckPending value.Value `json:"ackPending"`
	LastActive value.Value `json:"lastActive"`
	Paused     value.Value `json:"paused"`
}

type Relation struct {
	Name  value.Value `json:"name"`
	Kind  value.Value `json:"kind"`
	Bytes value.Value `json:"bytes"`
	Rows  value.Value `json:"rows"` // an estimate: planner statistics or approximate_row_count
	// RowSecurity: row-level security is on, so the read-only role may see
	// fewer rows than exist.
	RowSecurity value.Value `json:"rowSecurity"`
}

type Job struct {
	ID         value.Value `json:"id"`
	Proc       value.Value `json:"proc"`
	Policy     value.Value `json:"policy"` // retention, compression, refresh or other
	Hypertable value.Value `json:"hypertable"`
	Every      value.Value `json:"every"` // schedule interval, seconds as PostgreSQL computes them
	// Settings are the policy's interval settings, in PostgreSQL's own
	// canonical text (drop_after, compress_after, start_offset ...); only
	// TimescaleDB's own policies keep theirs.
	Settings      map[string]value.Value `json:"settings,omitempty"`
	LastSuccess   value.Value            `json:"lastSuccess"`
	LastStatus    value.Value            `json:"lastStatus"`
	TotalFailures value.Value            `json:"totalFailures"`
	Paused        value.Value            `json:"paused"` // a word of job.paused, or n/a
}

type Volume struct {
	Name         value.Value `json:"name"` // namespace/name
	Owner        value.Value `json:"owner"`
	StorageClass value.Value `json:"storageClass"`
	Created      value.Value `json:"created"`
	Phase        value.Value `json:"phase"`
	Capacity     value.Value `json:"capacity"`
	// Usable is what the filesystem holds: used and available bytes.
	Usable value.Value `json:"usable"`
	// Nominal: the capacity is not enforced (local-path).
	Nominal       value.Value `json:"nominal"`
	Used          value.Value `json:"used"`
	LonghornBytes value.Value `json:"longhornActualBytes"`
	Replicas      value.Value `json:"replicas"` // configured
	// Healthy counts replicas in mode RW in the volume's engine; Rebuilding
	// those in WO. Robustness and State are Longhorn's own.
	Healthy    value.Value `json:"healthyReplicas"`
	Rebuilding value.Value `json:"rebuildingReplicas"`
	Robustness value.Value `json:"robustness"`
	State      value.Value `json:"state"`
	Growth7d   value.Value `json:"growth7d"`
	Growth30d  value.Value `json:"growth30d"`
	DaysToFull value.Value `json:"daysToFull"`
}

type Node struct {
	Name          value.Value `json:"name"`
	Ready         value.Value `json:"ready"`
	RootSize      value.Value `json:"rootSize"`
	RootAvail     value.Value `json:"rootAvail"`
	ImageBytes    value.Value `json:"imageBytes"`
	ImageCount    value.Value `json:"imageCount"`
	LonghornCap   value.Value `json:"longhornCapacity"`
	LonghornUsage value.Value `json:"longhornUsage"`
}

type Database struct {
	Name       value.Value `json:"name"`
	Bytes      value.Value `json:"bytes"`
	Growth7d   value.Value `json:"growth7d"`
	Volume     value.Value `json:"volume"`
	DaysToFull value.Value `json:"daysToFull"`
}

// Stream is the one stream of that name.
func (s *Snapshot) Stream(name string) (*Stream, value.Lookup) {
	var out []*Stream
	for i := range s.Streams {
		if value.Is(s.Streams[i].Name, name).True() {
			out = append(out, &s.Streams[i])
		}
	}
	return one(out)
}

// Relation is the one relation of that name (brief P3: two are ambiguous,
// never the first).
func (s *Snapshot) Relation(name string) (*Relation, value.Lookup) {
	var out []*Relation
	for i := range s.Relations {
		if value.Is(s.Relations[i].Name, name).True() {
			out = append(out, &s.Relations[i])
		}
	}
	return one(out)
}

// Volume is the one volume namespace/name.
func (s *Snapshot) Volume(key string) (*Volume, value.Lookup) {
	var out []*Volume
	for i := range s.Volumes {
		if value.Is(s.Volumes[i].Name, key).True() {
			out = append(out, &s.Volumes[i])
		}
	}
	return one(out)
}

func one[T any](xs []*T) (*T, value.Lookup) {
	switch len(xs) {
	case 0:
		return nil, value.Absent
	case 1:
		return xs[0], value.Found
	}
	return nil, value.Ambiguous
}

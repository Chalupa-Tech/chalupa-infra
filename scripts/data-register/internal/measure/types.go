// Package measure holds what the collector reads from the cluster, and the
// collector itself. Everything it runs is a read: kubectl get, the API
// server's service proxy, and psql in a read-only transaction.
package measure

// Measured is measured.json.
type Measured struct {
	CollectedAt string              `json:"collectedAt"`
	Datasets    map[string]*Dataset `json:"datasets"`  // by contract id
	Streams     []Stream            `json:"streams"`   // every JetStream stream seen
	Relations   []Relation          `json:"relations"` // every relation in the market database
	Jobs        []Job               `json:"jobs"`      // every TimescaleDB background job
	Volumes     []Volume            `json:"volumes"`   // every PVC in the cluster
	Nodes       []Node              `json:"nodes"`
	Database    *Database           `json:"database,omitempty"`
	Warnings    []string            `json:"warnings,omitempty"`
	// AllowedErrors: collect was run with -allow-errors over dataset errors or
	// warnings, so check does not fail on them.
	AllowedErrors bool `json:"allowedErrors,omitempty"`
	// VolumesNotRead and NodesNotRead: the PVC or node list failed, so the
	// tables are empty because nothing was collected, not because none exist.
	VolumesNotRead bool `json:"volumesNotRead,omitempty"`
	NodesNotRead   bool `json:"nodesNotRead,omitempty"`
}

// Dataset is one contract's measured facts. Nil means not measured.
type Dataset struct {
	// Selector is the contract's measure (kind|target|timeColumn) this was
	// collected for; check rejects a dataset whose contract has changed it.
	Selector     string   `json:"selector"`
	Rows         *int64   `json:"rows,omitempty"`
	RowsPerDay   *float64 `json:"rowsPerDay,omitempty"`
	Bytes        *int64   `json:"bytes,omitempty"`
	BytesPerDay  *float64 `json:"bytesPerDay,omitempty"`
	Oldest       string   `json:"oldest,omitempty"`
	Newest       string   `json:"newest,omitempty"`
	Compression  string   `json:"compression,omitempty"`
	Limit        string   `json:"limit,omitempty"`
	LimitBytes   *int64   `json:"limitBytes,omitempty"`
	UsedFraction *float64 `json:"usedFraction,omitempty"`
	DaysToLimit  *float64 `json:"daysToLimit,omitempty"`
	AtLimit      bool     `json:"atLimit,omitempty"`
	Jobs         []string `json:"jobs,omitempty"`
	LastSuccess  string   `json:"lastSuccess,omitempty"`
	Details      []string `json:"details,omitempty"`
	Errors       []string `json:"errors,omitempty"`
}

type Stream struct {
	Name      string     `json:"name"`
	Subjects  []string   `json:"subjects"`
	Retention string     `json:"retention"`
	MaxAgeH   float64    `json:"maxAgeHours"`
	MaxBytes  int64      `json:"maxBytes"`
	Discard   string     `json:"discard"`
	Replicas  int        `json:"replicas"`
	Messages  int64      `json:"messages"`
	Bytes     int64      `json:"bytes"`
	FirstTime string     `json:"firstTime"`
	Consumers []Consumer `json:"consumers"`
	// StateFrom names the server whose report gave the counts: the leader,
	// or "a replica (leader not read)".
	StateFrom string `json:"stateFrom,omitempty"`
	// ReplicasCurrent of ReplicasTotal servers hold a current copy, from the
	// leader's cluster report (leader included); nil when not reported.
	ReplicasCurrent *int `json:"replicasCurrent,omitempty"`
	ReplicasTotal   *int `json:"replicasTotal,omitempty"`
}

type Consumer struct {
	Name       string   `json:"name"`
	Filters    []string `json:"filters"`
	Pending    int64    `json:"pending"`
	AckPending int64    `json:"ackPending"`
	LastActive string   `json:"lastActive,omitempty"`
	StateFrom  string   `json:"stateFrom,omitempty"`
	// Durable is true only when the consumer has a durable name; otherwise
	// it is ephemeral and goes away with its client.
	Durable bool `json:"durable"`
	Paused  bool `json:"paused,omitempty"`
}

type Relation struct {
	Name  string `json:"name"` // schema.name
	Kind  string `json:"kind"` // hypertable, table, cagg, view, matview
	Bytes int64  `json:"bytes"`
	Rows  *int64 `json:"rows,omitempty"`
	// RowsBasis says what Rows is: "estimate" (planner statistics or
	// approximate_row_count) or "not analyzed" (Rows nil: the table was never
	// analyzed, so the count is unknown, not 0). Empty when not applicable.
	RowsBasis string `json:"rowsBasis,omitempty"`
	// RowSecurity: row-level security is on, so the collector's read-only
	// role may see fewer rows than exist.
	RowSecurity bool `json:"rowSecurity,omitempty"`
}

type Job struct {
	ID            int    `json:"id"`
	Proc          string `json:"proc"`
	Hypertable    string `json:"hypertable,omitempty"`
	Schedule      string `json:"schedule"`
	Config        string `json:"config,omitempty"`
	LastSuccess   string `json:"lastSuccess,omitempty"`
	LastStatus    string `json:"lastStatus,omitempty"`
	TotalFailures int64  `json:"totalFailures"`
	// Paused says why a job will not run: "not scheduled" or "next start
	// infinity"; empty for a job that runs.
	Paused string `json:"paused,omitempty"`
}

type Volume struct {
	Namespace    string `json:"namespace"`
	Name         string `json:"name"`
	Owner        string `json:"owner,omitempty"`
	StorageClass string `json:"storageClass"`
	Created      string `json:"created"`
	Capacity     int64  `json:"capacity"`
	// CapacityUnknown: the PVC's capacity did not parse; Capacity is 0 and
	// means unknown.
	CapacityUnknown bool   `json:"capacityUnknown,omitempty"`
	Used            *int64 `json:"used,omitempty"`
	LonghornBytes   *int64 `json:"longhornActualBytes,omitempty"`
	Replicas        *int   `json:"replicas,omitempty"`
	// HealthyReplicas counts Longhorn replicas that are running and not
	// failed; Robustness and State are Longhorn's own enums.
	HealthyReplicas *int     `json:"healthyReplicas,omitempty"`
	Robustness      string   `json:"robustness,omitempty"`
	State           string   `json:"state,omitempty"`
	Growth7d        *int64   `json:"growth7d,omitempty"`
	Growth30d       *int64   `json:"growth30d,omitempty"`
	DaysToFull      *float64 `json:"daysToFull,omitempty"`
	Note            string   `json:"note,omitempty"`
}

type Node struct {
	Name          string `json:"name"`
	RootSize      *int64 `json:"rootSize,omitempty"`
	RootAvail     *int64 `json:"rootAvail,omitempty"`
	ImageBytes    int64  `json:"imageBytes"`
	ImageCount    int    `json:"imageCount"`
	LonghornCap   *int64 `json:"longhornCapacity,omitempty"`
	LonghornUsage *int64 `json:"longhornUsage,omitempty"`
	// Note says why the node is not Ready; empty for a Ready node.
	Note string `json:"note,omitempty"`
	// NotRead lists what was not read for this node ("root filesystem",
	// "longhorn disks"): the nil fields above are unknown, not 0.
	NotRead []string `json:"notRead,omitempty"`
}

type Database struct {
	Name       string   `json:"name"`
	Bytes      int64    `json:"bytes"`
	Growth7d   *int64   `json:"growth7d,omitempty"`
	Volume     string   `json:"volume"`
	DaysToFull *float64 `json:"daysToFull,omitempty"`
	// NotRead: the database size was not read (Bytes is then 0 and means unknown).
	NotRead bool `json:"notRead,omitempty"`
}

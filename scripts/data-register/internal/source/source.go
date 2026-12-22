// Package source is the only code that reads the cluster. Each read is
// declared (a fixed id and the kubectl arguments the collector built), goes
// through one Fetcher that records it, and is decoded by the one decoder
// for its kind. A failed read, or a response that is not the expected
// shape, is a Problem made of the read's id and a fixed kind: what the
// cluster said goes to the local log and nowhere else.
package source

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net/url"
	"os/exec"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
)

// Runner is a cluster to read. It has no exported method: a caller can hand
// it to a Fetcher and nothing else, so a response is only ever read through
// this package (Codex review 466, static-check sweep).
type Runner struct {
	run func(args ...string) ([]byte, error)
}

// Cluster is the real cluster, through kubectl; what kubectl says of a
// failure goes to log.
func Cluster(log io.Writer) Runner { return Runner{kubectl{Log: log}.run} }

// Answering is a cluster that answers as f does, for tests.
func Answering(f func(args ...string) ([]byte, error)) Runner { return Runner{f} }

// kubectl runs the real kubectl. What kubectl wrote to stderr, and what it
// wrote to stdout before it failed, go to Log; the error carries the exit
// status only. Every call is bounded in time and in size (brief P9):
// PostgreSQL's statement timeout bounds a statement, not the kubectl
// connection or an exec stream (Q7a).
type kubectl struct {
	Log io.Writer
	// Timeout bounds each call (DefaultTimeout when zero); MaxBytes bounds
	// what one call may write to stdout (DefaultMaxBytes when zero).
	Timeout  time.Duration
	MaxBytes int64
	// Bin is the program run (kubectl when empty); tests substitute one.
	Bin string
}

const (
	DefaultTimeout  = 60 * time.Second
	DefaultMaxBytes = 64 << 20
)

var errTooLarge = errors.New("output over the size limit")

// capped is a writer that refuses to grow past max, and remembers that it did:
// once a write is refused the command usually dies of SIGPIPE, and Run reports
// that exit before the writer's error, so the caller asks the writer instead.
type capped struct {
	buf  bytes.Buffer
	max  int64
	over bool
}

func (c *capped) Write(p []byte) (int, error) {
	if int64(c.buf.Len()+len(p)) > c.max {
		c.over = true
		return 0, errTooLarge
	}
	return c.buf.Write(p)
}

// head keeps the first max bytes written to it and drops the rest, without
// failing the writer: what it holds is for the log, not an answer.
type head struct {
	buf bytes.Buffer
	max int
}

func (h *head) Write(p []byte) (int, error) {
	if room := h.max - h.buf.Len(); room > 0 {
		h.buf.Write(p[:min(len(p), room)])
	}
	return len(p), nil
}

func (h *head) String() string { return h.buf.String() }

// classify names why a bounded call failed. A refused write is the cause even when
// the deadline also passed while the command was cleaned up: Run reports the
// command's own exit (often SIGPIPE) before the writer's error.
func classify(err error, over, deadline bool, timeout time.Duration) error {
	switch {
	case errors.Is(err, errTooLarge) || over:
		return errTooLarge
	case deadline:
		return fmt.Errorf("no answer within %s", timeout)
	}
	return err
}

func (k kubectl) run(args ...string) ([]byte, error) {
	timeout, max, bin := k.Timeout, k.MaxBytes, k.Bin
	if timeout <= 0 {
		timeout = DefaultTimeout
	}
	if max <= 0 {
		max = DefaultMaxBytes
	}
	if bin == "" {
		bin = "kubectl"
	}
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, bin, args...)
	cmd.WaitDelay = time.Second // do not wait on a child that keeps the pipe open
	// stderr is kept to its first 64 KiB: it is only logged, and a
	// command that floods it must not grow the collector (Codex review 345
	// #13)
	stderr := &head{max: 64 << 10}
	stdout := &capped{max: max}
	cmd.Stdout, cmd.Stderr = stdout, stderr
	err := cmd.Run() // its own statement: Run must finish before stdout.over is read
	err = classify(err, stdout.over, ctx.Err() != nil, timeout)
	out := stdout.buf.Bytes()
	if err != nil {
		if k.Log != nil {
			fmt.Fprintf(k.Log, "kubectl %s: %v\n%s\n%s\n", strings.Join(args, " "), err, strings.TrimSpace(stderr.String()), strings.TrimSpace(string(out)))
		}
		return nil, fmt.Errorf("kubectl failed: %w", err)
	}
	return bytes.Clone(out), nil
}

// ProblemKind is what went wrong with a read. A fixed set.
type ProblemKind string

const (
	Failed    ProblemKind = "failed"    // the call failed
	NotJSON   ProblemKind = "not-json"  // the body did not decode
	Shape     ProblemKind = "shape"     // a field the recipe needs was absent, null or of the wrong type
	Status    ProblemKind = "status"    // the API said the query did not succeed
	Ambiguous ProblemKind = "ambiguous" // more than one sample where one was expected
	Guarded   ProblemKind = "guard"     // the SQL guard did not pass
	Empty     ProblemKind = "empty"     // nothing where something must be
	Missing   ProblemKind = "not-found" // the object the contract names is not there
	Mismatch  ProblemKind = "mismatch"  // the object is not the kind the contract says
	Inventory ProblemKind = "inventory" // a shared list this dataset needs was not read
	Partial   ProblemKind = "partial"   // the answer says it may be incomplete
	Moved     ProblemKind = "moved"     // what the reads describe changed between them
)

var problemKinds = map[ProblemKind]bool{Failed: true, NotJSON: true, Shape: true, Status: true, Ambiguous: true,
	Guarded: true, Empty: true, Missing: true, Mismatch: true, Inventory: true, Partial: true, Moved: true}

// Problem is one read that went wrong. Read is the read's fixed id.
type Problem struct {
	Read string      `json:"read"`
	Kind ProblemKind `json:"kind"`
}

var reReadID = regexp.MustCompile(`^[a-z0-9][a-z0-9.:/-]{0,79}$`)

// Valid reports a problem whose read id has the shape the collector's ids
// have and whose kind is in the fixed set.
func (p Problem) Valid() bool { return problemKinds[p.Kind] && reReadID.MatchString(p.Read) }

// Words is the problem for the report.
func (p Problem) Words() string {
	w := map[ProblemKind]string{
		Failed: "the read failed", NotJSON: "the response was not JSON", Shape: "a field was absent, null or of the wrong type",
		Status: "the query did not succeed", Ambiguous: "more than one sample where one was expected", Guarded: "the read guard refused the scan",
		Empty: "the response was empty", Missing: "not found", Mismatch: "not the kind the contract says", Inventory: "a shared list it needs was not read",
		Partial: "the answer said it may be incomplete", Moved: "what it read changed between reads",
	}[p.Kind]
	return p.Read + ": " + w
}

// Call is one recorded kubectl call.
type Call struct {
	Read string
	Args []string
	docs []*Doc
}

// Access is every field a recipe read from this call's response: path
// pattern -> whether some read required it (false: only optional reads).
func (c Call) Access() map[string]bool {
	out := map[string]bool{}
	for _, d := range c.docs {
		for p, req := range d.s.access {
			out[p] = out[p] || req
		}
	}
	return out
}

// Fetcher runs reads and records each call.
type Fetcher struct {
	R   Runner
	Log io.Writer
	// Lookback bounds an instant PromQL query to samples this recent (the
	// step parameter); older series are not read.
	Lookback string
	// At pins every instant PromQL query to one evaluation time (Unix
	// seconds), and every sample must say it was evaluated then: values
	// joined or subtracted come from one instant (Codex review 345 #3).
	// 0 leaves the time to the server.
	At      int64
	Calls   []Call
	tracked []tracked
	// server is the first SQL bracket's server token; Moved is set when a
	// later read came from another server process (see Query).
	server string
	Moved  bool
	// natsIDs maps each NATS server_id seen to the server it answered for.
	natsIDs map[string]string
}

// tracked is a result whose problems are known only once a recipe has read
// its fields (a Doc), or a failure. count grows as accessors find faults.
type tracked interface {
	Problems() []Problem
	count() int
}

type problemList []Problem

func (p problemList) Problems() []Problem { return p }
func (p problemList) count() int          { return len(p) }

func (f *Fetcher) track(t tracked) { f.tracked = append(f.tracked, t) }

func (f *Fetcher) failed(p *Problem) *Problem {
	f.track(problemList{*p})
	return p
}

// Mark is a point in the run.
type Mark struct {
	n      int
	counts []int
}

// Mark records the run so far; ProblemsSince lists every problem of every
// read made since, and of every earlier read in which an accessor found a
// fault since (an inventory response read again by a recipe). The
// collector marks before each dataset, so a dataset's problems are gathered
// for it, not remembered by each recipe.
func (f *Fetcher) Mark() Mark {
	m := Mark{n: len(f.tracked), counts: make([]int, len(f.tracked))}
	for i, t := range f.tracked {
		m.counts[i] = t.count()
	}
	return m
}

func (f *Fetcher) ProblemsSince(m Mark) []Problem {
	seen := map[Problem]bool{}
	var out []Problem
	for i, t := range f.tracked {
		if i < m.n && t.count() == m.counts[i] {
			continue
		}
		for _, p := range t.Problems() {
			if !seen[p] {
				seen[p] = true
				out = append(out, p)
			}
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

func (f *Fetcher) logf(format string, a ...any) {
	if f.Log != nil {
		fmt.Fprintf(f.Log, format+"\n", a...)
	}
}

// run makes one call. The runner's error goes to the log; the Problem says
// only that the read failed.
func (f *Fetcher) run(read string, args ...string) ([]byte, *Problem) {
	f.Calls = append(f.Calls, Call{Read: read, Args: args})
	if f.R.run == nil {
		return nil, f.failed(&Problem{Read: read, Kind: Failed})
	}
	out, err := f.R.run(args...)
	if err != nil {
		status := "no exit status"
		var ee *exec.ExitError
		if errors.As(err, &ee) {
			status = fmt.Sprintf("exit status %d", ee.ExitCode())
		}
		f.logf("%s: %v (%s)", read, err, status)
		return nil, f.failed(&Problem{Read: read, Kind: Failed})
	}
	return out, nil
}

func (f *Fetcher) kubeArgs(read string, args ...string) (*Doc, *Problem) {
	out, p := f.run(read, args...)
	if p != nil {
		return nil, p
	}
	return f.decode(read, out)
}

func (f *Fetcher) decode(read string, out []byte) (*Doc, *Problem) {
	d, p := Decode(read, out)
	if p != nil {
		f.logf("%s: response is not JSON (%d bytes)", read, len(out))
		return nil, f.failed(p)
	}
	f.track(d)
	if n := len(f.Calls); n > 0 {
		f.Calls[n-1].docs = append(f.Calls[n-1].docs, d)
	}
	return d, nil
}

// Raw reads a path through the API server (a service or pod proxy).
func (f *Fetcher) raw(read, path string) ([]byte, *Problem) {
	return f.run(read, "get", "--raw", path)
}

// RawJSON is Raw decoded as one JSON document.
func (f *Fetcher) RawJSON(read, path string) (*Doc, *Problem) {
	out, p := f.raw(read, path)
	if p != nil {
		return nil, p
	}
	return f.decode(read, out)
}

// Lines is Raw decoded as JSON lines (LogsQL). An empty body is no lines.
func (f *Fetcher) Lines(read, path string) ([]*Doc, *Problem) {
	out, p := f.raw(read, path)
	if p != nil {
		return nil, p
	}
	var docs []*Doc
	for _, line := range strings.Split(strings.TrimSpace(string(out)), "\n") {
		if strings.TrimSpace(line) == "" {
			continue
		}
		d, p := f.decode(read, []byte(line))
		if p != nil {
			return nil, p
		}
		docs = append(docs, d)
	}
	return docs, nil
}

// settled is how far behind the clock metrics are evaluated. VictoriaMetrics
// answers a query for the last 30 seconds (its latency offset) as of 30
// seconds ago, and writes the time asked for on the answer.
const settled = time.Minute

// EvalAt is the instant a run that starts now evaluates its metrics at.
func EvalAt(now time.Time) time.Time { return now.Truncate(time.Second).Add(-settled) }

// PromQL runs an instant query against base (a VictoriaMetrics proxy path).
func (f *Fetcher) PromQL(read, base, query string) (*Vector, *Problem) {
	if base == "" {
		return nil, f.failed(&Problem{Read: read, Kind: Missing}) // no pod is the store's
	}
	// nocache: at the time asked for, whatever this clock is off by
	q := base + "/api/v1/query?nocache=1&query=" + url.QueryEscape(query)
	if f.Lookback != "" {
		q += "&step=" + f.Lookback
	}
	if f.At != 0 {
		q += "&time=" + strconv.FormatInt(f.At, 10)
	}
	d, p := f.RawJSON(read, q)
	if p != nil {
		return nil, p
	}
	return decodeVector(f, read, d)
}

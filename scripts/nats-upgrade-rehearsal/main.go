// Command rehearsal moves three real NATS members from one server version to
// another, one at a time, and back again, with our streams and consumers on them.
//
// streams.json holds the definitions read from the live cluster. Every stream is
// filled, and every consumer is left partway: some messages acknowledged, some
// delivered and not, some never delivered. Publishers and consumers (go-platform's
// own loop, natsconn.Run) keep working on four streams throughout.
//
// After the first start and after each member's move:
//   - every member is healthy, on the version it should run, and every stream has
//     three current copies;
//   - each copy of each stream holds the same messages as its leader, and every
//     message from before the first move reads back unchanged;
//   - each consumer that nothing pulls from is exactly where it was left;
//   - everything published during the move was stored once and handled;
//   - declaring each stream and consumer again, as a service does when it starts,
//     is accepted and changes nothing.
//
// At the end it deletes one message and one consumer, which the checks must see.
//
// One thing is allowed while the members run two versions (platform phase 180).
// An acknowledged message of a work queue is deleted when one member proposes it:
// up to 2.12 the consumer's leader does, from 2.14 the stream's. With the stream
// led by an old member and the consumer by a new one nobody does, so handled
// messages stay, and the copies may differ in how many. They can stay on one copy
// after the last member has moved too. None may be unhandled, and a restart of
// the member that holds them must leave three equal, empty copies.
//
// -leaders says who leads the work queues under load after each move: `worst`
// gives the stream to an old member and the consumer to a new one, `best` gives
// the stream to a new one, which is what to do on the cluster.
package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"maps"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/Chalupa-Tech/go-platform/natsconn"
	"github.com/nats-io/nats.go"
	"github.com/nats-io/nats.go/jetstream"
)

const (
	members = 3
	prefix  = "nats-rehearsal"
	settle  = 3 * time.Minute
	cleanup = time.Minute // for handled messages to go by themselves, on one version
)

// What keeps moving during the upgrade: a subject that only this consumer reads.
var busy = map[string]struct{ consumer, subject string }{
	"SCHWAB_MARKET": {"market-store", "market.quote.REHEARSAL"},
	"EVENTS":        {"market-store-events", "events.rehearsal.load"},
	"EDGAR":         {"market-store-edgar", "edgar.rehearsal.load"},
	"SCHWAB_TOKENS": {"go-notify", "schwab.token.refreshed"},
}

type definition struct {
	Config    json.RawMessage   `json:"config"`
	Consumers []json.RawMessage `json:"consumers"`

	stream    jetstream.StreamConfig
	consumers []jetstream.ConsumerConfig
}

func main() {
	work := flag.String("work", "", "directory with from/ and to/, as render.py writes them")
	file := flag.String("streams", "streams.json", "stream and consumer definitions")
	leaders := flag.String("leaders", "worst", "who leads the work queues between two moves: worst or best")
	flag.Parse()
	if *leaders != "worst" && *leaders != "best" {
		fmt.Printf("FAIL: -leaders is worst or best, not %q\n", *leaders)
		os.Exit(1)
	}
	// The names are fixed and the run ends by removing them, so the network, which
	// only one run can create, comes first.
	if _, err := docker("network", "create", prefix); err != nil {
		fmt.Printf("FAIL: another rehearsal runs here, or one was cut off (then remove the containers and volumes %s-0 to -2 and the network %s): %v\n", prefix, prefix, err)
		os.Exit(1)
	}
	r := &rehearsal{work: *work, best: *leaders == "best", logs: map[string]int{}}
	err := r.run(*file)
	r.printLogs()
	r.cleanUp()
	if err != nil {
		fmt.Println("FAIL:", err)
		os.Exit(1)
	}
	if r.again > 0 {
		fmt.Printf("Handled messages took %d more restarts to go.\n", r.again)
	}
	fmt.Println("PASS: NATS upgrade rehearsal")
}

type rehearsal struct {
	work string
	best bool
	defs []*definition
	nc   *natsconn.Conn
	js   jetstream.JetStream
	side [members]string
	load []*traffic
	logs map[string]int

	stayed bool // handled messages were seen to stay
	again  int  // restarts for handled messages that stayed
}

func (r *rehearsal) run(file string) error {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Minute)
	defer cancel()
	data, err := os.ReadFile(file)
	if err != nil {
		return err
	}
	if err := json.Unmarshal(data, &r.defs); err != nil {
		return err
	}
	for _, d := range r.defs {
		if err := json.Unmarshal(d.Config, &d.stream); err != nil {
			return err
		}
		for _, raw := range d.Consumers {
			var c jetstream.ConsumerConfig
			if err := json.Unmarshal(raw, &c); err != nil {
				return err
			}
			d.consumers = append(d.consumers, c)
		}
	}

	for i := range members {
		if err := r.start(i, "from"); err != nil {
			return err
		}
	}
	var urls []string
	for i := range members {
		urls = append(urls, fmt.Sprintf("nats://127.0.0.1:%d", 14220+i))
	}
	if err := r.healthy(ctx); err != nil {
		return err
	}
	quiet := slog.New(slog.NewTextHandler(io.Discard, nil))
	if r.nc, err = natsconn.Connect(strings.Join(urls, ","), prefix, quiet, nats.ReconnectWait(250*time.Millisecond)); err != nil {
		return err
	}
	defer r.nc.Close()
	if r.js, err = jetstream.New(r.nc.Conn, jetstream.WithPublishAsyncMaxPending(1000)); err != nil {
		return err
	}
	if err := r.fill(ctx); err != nil {
		return fmt.Errorf("fill: %w", err)
	}
	lctx, stop := context.WithCancel(ctx)
	defer stop()
	for name, b := range busy {
		t, err := r.startTraffic(lctx, name, b.consumer, b.subject, quiet)
		if err != nil {
			return err
		}
		r.load = append(r.load, t)
	}
	// The traffic's consumers handle what fill left them before the first
	// snapshot; nothing is published until then.
	for _, t := range r.load {
		if _, err := t.drained(ctx); err != nil {
			return fmt.Errorf("%s: %w", t.stream, err)
		}
	}
	if err := r.settled(ctx); err != nil {
		return err
	}
	before, err := r.snapshot(ctx)
	if err != nil {
		return err
	}
	fmt.Printf("%d streams, %d consumers and %d messages in place\n", len(before.streams), len(before.consumers), len(before.messages))
	for _, t := range r.load {
		t.resume()
	}
	time.Sleep(2 * time.Second)

	if err := r.step(ctx, "at the start", before); err != nil {
		return err
	}
	for _, to := range []string{"to", "from"} {
		for i := members - 1; i >= 0; i-- { // as a StatefulSet does
			began := time.Now()
			if err := r.stop(i); err != nil {
				return err
			}
			stopped := time.Since(began)
			if err := r.start(i, to); err != nil {
				return err
			}
			name := fmt.Sprintf("nats-%d on %s", i, r.image(to))
			if err := r.healthy(ctx); err != nil {
				return fmt.Errorf("%s: %w", name, err)
			}
			if err := r.settled(ctx); err != nil {
				if r.mixed() {
					return fmt.Errorf("%s: %w", name, err)
				}
				if err := r.restartHolders(ctx, err); err != nil {
					return fmt.Errorf("%s: %w", name, err)
				}
			}
			fmt.Printf("\n%s: stopped in %.0fs, all current %.0fs after it began\n", name, stopped.Seconds(), time.Since(began).Seconds())
			if r.mixed() {
				if err := r.lead(ctx); err != nil {
					return fmt.Errorf("%s: %w", name, err)
				}
				for _, t := range r.load {
					t.resume()
				}
				time.Sleep(5 * time.Second)
			}
			if err := r.step(ctx, name, before); err != nil {
				return err
			}
		}
	}
	stop()
	if !r.best && r.stream214("from") != r.stream214("to") && !r.stayed {
		return errors.New("no handled message stayed while two versions ran: this run did not rehearse what -leaders worst is for")
	}
	return r.control(ctx, before)
}

// step pauses the traffic, and compares everything with the state before.
func (r *rehearsal) step(ctx context.Context, name string, before *state) error {
	var problems []string
	for _, t := range r.load {
		t.pause()
	}
	sent := map[string]uint64{}
	for _, t := range r.load {
		n, err := t.drained(ctx)
		sent[t.stream] = n
		if err != nil {
			problems = append(problems, fmt.Sprintf("%s: of %d messages: %v", t.stream, n, err))
		}
		if t.failed.Load() != nil {
			problems = append(problems, fmt.Sprintf("%s: consuming ended: %v", t.stream, *t.failed.Load()))
		}
	}
	if err := r.settled(ctx); err != nil {
		return err
	}
	now, err := r.snapshot(ctx)
	if err != nil {
		return err
	}
	problems = append(problems, before.compare(now, sent, r.mixed())...)
	clean, out, err := r.check()
	if err != nil {
		return err
	}
	if !clean && (r.best || !r.mixed()) {
		problems = append(problems, "handled messages stayed:\n"+out)
	}
	for _, t := range r.load {
		if !r.workQueue(t.stream) {
			continue
		}
		handled, not, err := r.left(ctx, t)
		if err != nil {
			return err
		}
		if not > 0 {
			problems = append(problems, fmt.Sprintf("%s holds %d messages nobody handled", t.stream, not))
		}
		if handled > 0 {
			fmt.Printf("     %s: %d handled messages not deleted yet\n", t.stream, handled)
			r.stayed = true
			if len(holders(out, t.stream)) == 0 {
				problems = append(problems, fmt.Sprintf("queues.py check does not see %s's handled messages:\n%s", t.stream, out))
			}
		}
	}
	if !r.mixed() {
		differ, err := r.everyCopy(ctx, now)
		if err != nil {
			return err
		}
		problems = append(problems, differ...)
	}
	problems = append(problems, r.declareAgain(ctx)...)
	var mem []string
	for i := range members {
		var v struct {
			Mem int64 `json:"mem"`
		}
		if err := get(i, "varz", &v); err != nil {
			return err
		}
		mem = append(mem, strconv.FormatInt(v.Mem>>20, 10))
	}
	var slowest []string
	for _, t := range r.load {
		t.mu.Lock()
		slowest = append(slowest, fmt.Sprintf("%s %.1fs", t.stream, t.slowest.Seconds()))
		t.slowest = 0
		t.mu.Unlock()
	}
	slices.Sort(slowest)
	total := uint64(0)
	for _, n := range sent {
		total += n
	}
	if len(problems) > 0 {
		return fmt.Errorf("%s:\n  %s", name, strings.Join(problems, "\n  "))
	}
	fmt.Printf("ok   %s: %d messages so far under load, all stored once and handled; the rest unchanged; memory %s MiB\n", name, total, strings.Join(mem, ", "))
	fmt.Printf("     longest wait from stored to handled: %s\n", strings.Join(slowest, ", "))
	for _, t := range r.load {
		t.resume()
	}
	return nil
}

// control shows that compare sees a loss: a missing message, a missing consumer.
func (r *rehearsal) control(ctx context.Context, before *state) error {
	s, err := r.js.Stream(ctx, "FINRA")
	if err != nil {
		return err
	}
	info, err := s.Info(ctx)
	if err != nil {
		return err
	}
	if err := s.DeleteMsg(ctx, info.State.LastSeq); err != nil {
		return err
	}
	if err := r.js.DeleteConsumer(ctx, "SCHWAB_MARKET", "market-store-options"); err != nil {
		return err
	}
	if err := r.settled(ctx); err != nil {
		return err
	}
	now, err := r.snapshot(ctx)
	if err != nil {
		return err
	}
	sent := map[string]uint64{}
	for _, t := range r.load {
		sent[t.stream] = t.sent.Load()
	}
	got := strings.Join(before.compare(now, sent, false), "\n")
	for _, want := range []string{fmt.Sprintf("FINRA message %d", info.State.LastSeq), "SCHWAB_MARKET/market-store-options"} {
		if !strings.Contains(got, want) {
			return fmt.Errorf("the checks do not see the loss of %s; they say: %q", want, got)
		}
	}
	fmt.Println("\nok   the checks see a deleted message and a deleted consumer")
	return nil
}

// ── Members ────────────────────────────────────────────────────────────────

func docker(args ...string) (string, error) {
	out, err := exec.Command("docker", args...).CombinedOutput()
	if err != nil {
		return "", fmt.Errorf("docker %s: %w: %s", args[0], err, bytes.TrimSpace(out))
	}
	return string(out), nil
}

func container(i int) string { return prefix + "-" + strconv.Itoa(i) }

func (r *rehearsal) read(side, file string) string {
	b, err := os.ReadFile(filepath.Join(r.work, side, file))
	if err != nil {
		panic(err)
	}
	return strings.TrimSpace(string(b))
}

func (r *rehearsal) image(side string) string { return r.read(side, "image") }

func (r *rehearsal) start(i int, side string) error {
	name := "nats-" + strconv.Itoa(i)
	_, err := docker("run", "-d", "--name", container(i), "--network", prefix,
		"--hostname", name, "--network-alias", name+".nats-headless",
		"--memory", r.read(side, "memory"), "--env-file", filepath.Join(r.work, side, "env"), "-e", "SERVER_NAME="+name,
		"-p", fmt.Sprintf("127.0.0.1:%d:4222", 14220+i), "-p", fmt.Sprintf("127.0.0.1:%d:8222", 18220+i),
		"-v", container(i)+":/data", "--tmpfs", "/var/run/nats",
		"-v", filepath.Join(r.work, side, "config")+":/etc/nats-config:ro",
		"-v", filepath.Join(r.work, side, "auth")+":/etc/nats-auth:ro",
		r.image(side), "--config", "/etc/nats-config/nats.conf")
	r.side[i] = side
	return err
}

// stop ends a member as its pod does: the preStop hook, then SIGTERM, then
// SIGKILL after terminationGracePeriodSeconds.
func (r *rehearsal) stop(i int) error {
	if _, err := docker("exec", container(i), "nats-server", "-sl=ldm=/var/run/nats/nats.pid"); err != nil {
		return err
	}
	if _, err := docker("stop", "-t", "60", container(i)); err != nil {
		return err
	}
	code, err := docker("inspect", "-f", "{{.State.ExitCode}} {{.State.OOMKilled}}", container(i))
	if err != nil {
		return err
	}
	if c := strings.TrimSpace(code); c != "0 false" {
		r.readLog(i)
		return fmt.Errorf("%s did not stop as it should: exit code and out-of-memory %s, not 0 false", container(i), c)
	}
	r.readLog(i)
	_, err = docker("rm", container(i))
	return err
}

var (
	logLine = regexp.MustCompile(`^\[\d+\] \S+ \S+ \[(WRN|ERR|FTL)\] (.*)$`)
	varying = regexp.MustCompile(`\d+(\.\d+)*`)
)

func (r *rehearsal) readLog(i int) {
	out, err := docker("logs", container(i))
	if err != nil {
		return
	}
	for line := range strings.SplitSeq(out, "\n") {
		if m := logLine.FindStringSubmatch(line); m != nil {
			r.logs[r.image(r.side[i])+" "+m[1]+" "+varying.ReplaceAllString(m[2], "N")]++
		}
	}
}

func (r *rehearsal) printLogs() {
	for i := range members {
		r.readLog(i)
	}
	fmt.Println("\nWarnings and errors the servers logged (numbers shown as N):")
	for _, line := range slices.Sorted(maps.Keys(r.logs)) {
		fmt.Printf("  %4d  %.220s\n", r.logs[line], line)
	}
	fmt.Println()
}

func (r *rehearsal) cleanUp() {
	for i := range members {
		_, _ = docker("rm", "-f", container(i))
		_, _ = docker("volume", "rm", container(i))
	}
	_, _ = docker("network", "rm", prefix)
}

func get(i int, path string, into any) error {
	c := http.Client{Timeout: 5 * time.Second}
	resp, err := c.Get(fmt.Sprintf("http://127.0.0.1:%d/%s", 18220+i, path))
	if err != nil {
		return err
	}
	defer func() { _ = resp.Body.Close() }()
	return json.NewDecoder(resp.Body).Decode(into)
}

func wait(ctx context.Context, what string, try func() error) error {
	return waitFor(ctx, settle, what, try)
}

func waitFor(ctx context.Context, limit time.Duration, what string, try func() error) error {
	ctx, cancel := context.WithTimeout(ctx, limit)
	defer cancel()
	for {
		err := try()
		if err == nil {
			return nil
		}
		select {
		case <-ctx.Done():
			return fmt.Errorf("%s not reached in %s: %w", what, limit, err)
		case <-time.After(500 * time.Millisecond):
		}
	}
}

// healthy waits until every member answers the pod's startup probe and runs the
// version of its side.
func (r *rehearsal) healthy(ctx context.Context) error {
	return wait(ctx, "health", func() error {
		for i := range members {
			var h struct{ Status, Error string }
			if err := get(i, "healthz", &h); err != nil {
				return err
			}
			if h.Status != "ok" {
				return fmt.Errorf("nats-%d: %s %s", i, h.Status, h.Error)
			}
			var v struct{ Version string }
			if err := get(i, "varz", &v); err != nil {
				return err
			}
			if !strings.Contains(r.image(r.side[i]), ":"+v.Version+"-") {
				return fmt.Errorf("nats-%d runs %s, not %s", i, v.Version, r.image(r.side[i]))
			}
		}
		return nil
	})
}

// ── What the members hold ──────────────────────────────────────────────────

type jsz struct {
	Meta struct {
		Size int `json:"cluster_size"`
	} `json:"meta_cluster"`
	Accounts []struct {
		Streams []struct {
			Name    string
			Cluster struct {
				Leader   string
				Replicas []struct {
					Current bool
					Lag     uint64
				}
			}
			State copyState
		} `json:"stream_detail"`
	} `json:"account_details"`
}

type copyState struct {
	Messages uint64
	FirstSeq uint64 `json:"first_seq"`
	LastSeq  uint64 `json:"last_seq"`
	Deleted  int    `json:"num_deleted"`
}

// copies reads each member's copy of every stream, by stream, and fails unless
// each stream has a leader, two current followers and three equal copies.
func (r *rehearsal) copies() (map[string]copyState, error) {
	out := map[string]copyState{}
	seen := map[string]int{}
	led := map[string]bool{}
	for i := range members {
		var z jsz
		if err := get(i, "jsz?accounts=true&streams=true", &z); err != nil {
			return nil, err
		}
		if z.Meta.Size != members {
			return nil, fmt.Errorf("nats-%d sees %d members", i, z.Meta.Size)
		}
		for _, a := range z.Accounts {
			for _, s := range a.Streams {
				if s.Cluster.Leader == "nats-"+strconv.Itoa(i) {
					led[s.Name] = true
					for _, f := range s.Cluster.Replicas {
						if !f.Current || f.Lag > 0 {
							return nil, fmt.Errorf("%s has a copy that is behind", s.Name)
						}
					}
					if len(s.Cluster.Replicas) != members-1 {
						return nil, fmt.Errorf("%s has %d followers", s.Name, len(s.Cluster.Replicas))
					}
				}
				if was, ok := out[s.Name]; ok && was != s.State && (!r.mixed() || !r.workQueue(s.Name) || was.LastSeq != s.State.LastSeq) {
					return nil, fmt.Errorf("%s: copies differ: %+v and, on nats-%d, %+v", s.Name, was, i, s.State)
				}
				out[s.Name] = s.State
				seen[s.Name]++
			}
		}
	}
	for _, d := range r.defs {
		if n := d.stream.Name; seen[n] != members || !led[n] {
			return nil, fmt.Errorf("%s has %d copies, leader known: %t", n, seen[n], led[n])
		}
	}
	return out, nil
}

// settled waits for three equal, current copies, and on one version for the work
// queues under load to be empty. With traffic on, the copies
// differ while messages are on their way, so it pauses the traffic to look.
func (r *rehearsal) settled(ctx context.Context) error {
	for _, t := range r.load {
		t.pause()
	}
	limit := settle
	if !r.mixed() {
		limit = cleanup
	}
	err := waitFor(ctx, limit, "three equal copies of every stream", func() error {
		copies, err := r.copies()
		if err != nil || r.mixed() {
			return err
		}
		for _, t := range r.load {
			if n := copies[t.stream].Messages; n > 0 && r.workQueue(t.stream) {
				return fmt.Errorf("%s still holds %d messages", t.stream, n)
			}
		}
		return nil
	})
	if err != nil {
		r.dump(ctx)
	}
	return err
}

// dump prints each member's view of the streams under load, and whether what
// they still hold was handled: a message handled and not removed is another
// matter than one nobody was given.
func (r *rehearsal) dump(ctx context.Context) {
	for _, t := range r.load {
		fmt.Printf("\n%s, %d sent:\n", t.stream, t.sent.Load())
		for i := range members {
			var z struct {
				Accounts []struct {
					Streams []struct {
						Name      string
						Cluster   json.RawMessage
						State     copyState
						Consumers []struct {
							Name          string
							Cluster       struct{ Leader string }
							Delivered     jetstream.SequenceInfo
							AckFloor      jetstream.SequenceInfo `json:"ack_floor"`
							NumAckPending int                    `json:"num_ack_pending"`
							NumPending    uint64                 `json:"num_pending"`
							NumWaiting    int                    `json:"num_waiting"`
						} `json:"consumer_detail"`
					} `json:"stream_detail"`
				} `json:"account_details"`
			}
			if err := get(i, "jsz?accounts=true&streams=true&consumers=true", &z); err != nil {
				fmt.Println(" ", err)
				continue
			}
			for _, a := range z.Accounts {
				for _, s := range a.Streams {
					if s.Name != t.stream {
						continue
					}
					fmt.Printf("  nats-%d (%s): %+v %s\n", i, r.image(r.side[i]), s.State, s.Cluster)
					for _, c := range s.Consumers {
						if c.Name == t.consumer {
							fmt.Printf("    %s: leader %s, delivered %d/%d, floor %d/%d, unacknowledged %d, pending %d, waiting %d\n", c.Name, c.Cluster.Leader,
								c.Delivered.Consumer, c.Delivered.Stream, c.AckFloor.Consumer, c.AckFloor.Stream, c.NumAckPending, c.NumPending, c.NumWaiting)
						}
					}
				}
			}
		}
		if !r.workQueue(t.stream) {
			continue
		}
		handled, not, err := r.left(ctx, t)
		if err != nil {
			fmt.Println(" ", err)
			continue
		}
		fmt.Printf("  the leader still holds %d messages that were handled and %d that were not\n", handled, not)
	}
}

// stream214: on this side the stream's leader deletes handled messages (2.14 and
// later), not the consumer's.
func (r *rehearsal) stream214(side string) bool {
	_, tag, _ := strings.Cut(r.image(side), ":")
	var major, minor int
	if _, err := fmt.Sscanf(tag, "%d.%d.", &major, &minor); err != nil {
		panic(fmt.Sprintf("%s: %v", r.image(side), err))
	}
	return major > 2 || major == 2 && minor >= 14
}

func (r *rehearsal) mixed() bool { return r.side[0] != r.side[1] || r.side[1] != r.side[2] }

func (r *rehearsal) workQueue(stream string) bool {
	return slices.ContainsFunc(r.defs, func(d *definition) bool {
		return d.stream.Name == stream && d.stream.Retention == jetstream.WorkQueuePolicy
	})
}

// left counts what a work queue under load still holds: handled, and not.
func (r *rehearsal) left(ctx context.Context, t *traffic) (handled, not int, err error) {
	s, err := r.js.Stream(ctx, t.stream)
	if err != nil {
		return 0, 0, err
	}
	st := s.CachedInfo().State
	for seq := st.FirstSeq; seq <= st.LastSeq; seq++ {
		m, err := s.GetMsg(ctx, seq)
		if errors.Is(err, jetstream.ErrMsgNotFound) {
			continue
		}
		if err != nil {
			return 0, 0, err
		}
		t.mu.Lock()
		if t.handled[m.Header.Get(nats.MsgIdHdr)] {
			handled++
		} else {
			not++
		}
		t.mu.Unlock()
	}
	return handled, not, nil
}

// queues runs queues.py, which is what an operator runs on the cluster.
func (r *rehearsal) queues(args ...string) (string, error) {
	args = append([]string{"queues.py", "--exec", "docker exec -i " + prefix + "-{n}"}, args...)
	out, err := exec.Command("python3", args...).CombinedOutput()
	if err != nil {
		return string(out), fmt.Errorf("%s: %w: %s", strings.Join(args[3:], " "), err, bytes.TrimSpace(out))
	}
	return string(out), nil
}

// check is queues.py check: whether no queue holds handled messages, on any
// member, and what it printed. Exit 1 is its "no", and 2 that it could not tell.
func (r *rehearsal) check() (clean bool, out string, err error) {
	out, err = r.queues("check")
	var exit *exec.ExitError
	if errors.As(err, &exit) && exit.ExitCode() == 1 && strings.Contains(out, "BAD  ") {
		return false, out, nil
	}
	return err == nil, out, err
}

// holders are the members that check says hold handled messages of a queue, or
// with no name of any queue.
func holders(out, queue string) []string {
	var on []string
	for line := range strings.Lines(out) {
		if _, members, ok := strings.Cut(strings.TrimSpace(line), "handled messages not deleted on "); ok && strings.HasPrefix(line, "BAD  "+queue) {
			on = append(on, strings.Split(members, ", ")...)
		}
	}
	return on
}

// restartHolders restarts, on the version it has, each member that check says
// still holds handled messages: a 2.14 server deletes them when it starts. why is
// what is wrong; without such messages it stays wrong. As in the runbook, each
// restart needs a check that finds nothing else.
func (r *rehearsal) restartHolders(ctx context.Context, why error) error {
	for range members {
		_, out, err := r.check()
		if err != nil {
			return err
		}
		for line := range strings.Lines(out) {
			if strings.HasPrefix(line, "BAD  ") && !strings.Contains(line, "handled messages not deleted on ") {
				return fmt.Errorf("%w; no restart, since queues.py check says: %s", why, line)
			}
		}
		on := holders(out, "")
		if len(on) == 0 {
			return why
		}
		i, err := strconv.Atoi(strings.TrimPrefix(on[0], "nats-"))
		if err != nil {
			return err
		}
		fmt.Printf("\nnats-%d still holds handled messages: restarting it\n", i)
		if err := r.stop(i); err != nil {
			return err
		}
		if err := r.start(i, r.side[i]); err != nil {
			return err
		}
		if err := r.healthy(ctx); err != nil {
			return err
		}
		r.again++
		if why = r.settled(ctx); why == nil {
			return nil
		}
	}
	return why
}

// everyCopy reads every message from each member's own copy, by giving it the
// lead of every stream, and compares it with now: a follower with the right
// counts could hold something else.
func (r *rehearsal) everyCopy(ctx context.Context, now *state) ([]string, error) {
	var out []string
	for i := members - 1; i >= 0; i-- {
		member := "nats-" + strconv.Itoa(i)
		for _, d := range r.defs {
			if err := wait(ctx, d.stream.Name+" led by "+member, func() error {
				s, err := r.js.Stream(ctx, d.stream.Name)
				if err != nil {
					return err
				}
				return r.moveLeader(s.CachedInfo().Cluster.Leader, member, "STREAM.LEADER.STEPDOWN."+d.stream.Name)
			}); err != nil {
				return nil, err
			}
		}
		if err := r.settled(ctx); err != nil {
			return nil, err
		}
		own, err := r.snapshot(ctx)
		if err != nil {
			return nil, err
		}
		for _, d := range r.defs {
			s, err := r.js.Stream(ctx, d.stream.Name)
			if err != nil {
				return nil, err
			}
			if l := s.CachedInfo().Cluster.Leader; l != member {
				return nil, fmt.Errorf("%s is led by %s after its copy on %s was read", d.stream.Name, l, member)
			}
		}
		for _, p := range now.compare(own, nil, false) {
			out = append(out, member+"'s own copy: "+p)
		}
	}
	return out, nil
}

// moveLeader asks for another leader, and fails until it leads.
func (r *rehearsal) moveLeader(have, want, api string) error {
	if have == want {
		return nil
	}
	m, err := r.nc.Request("$JS.API."+api, fmt.Appendf(nil, `{"placement":{"preferred":%q}}`, want), 3*time.Second)
	if err != nil {
		return err
	}
	return fmt.Errorf("%s led by %s, not %s: %s", api, have, want, m.Data)
}

// lead gives each work queue under load a stream leader on the old version and a
// consumer leader on the new one or, with -leaders best, a stream leader on the
// new version and a consumer leader on the old one.
func (r *rehearsal) lead(ctx context.Context) error {
	older, newer := "from", "to"
	if r.stream214("from") { // a rehearsal of the way back from 2.14
		older, newer = newer, older
	}
	ofStream := "nats-" + strconv.Itoa(slices.Index(r.side[:], older))
	ofConsumer := "nats-" + strconv.Itoa(slices.Index(r.side[:], newer))
	if r.best {
		// Members move in the order 2, 1, 0, so of those on one version the one
		// that stays on it longest is nats-2 or nats-0.
		ofStream, ofConsumer = "nats-2", ofStream
		if r.side[0] == newer {
			ofStream = "nats-0"
		}
		if _, err := r.queues("steer", ofStream); err != nil {
			return err
		}
	}
	for _, t := range r.load {
		if !r.workQueue(t.stream) {
			continue
		}
		if err := wait(ctx, t.stream+"'s leaders", func() error {
			c, err := r.js.Consumer(ctx, t.stream, t.consumer)
			if err != nil {
				return err
			}
			s, err := r.js.Stream(ctx, t.stream)
			if err != nil {
				return err
			}
			for _, l := range []struct{ have, want, api string }{
				{s.CachedInfo().Cluster.Leader, ofStream, "STREAM.LEADER.STEPDOWN." + t.stream},
				{c.CachedInfo().Cluster.Leader, ofConsumer, "CONSUMER.LEADER.STEPDOWN." + t.stream + "." + t.consumer},
			} {
				if err := r.moveLeader(l.have, l.want, l.api); err != nil {
					return err
				}
			}
			return nil
		}); err != nil {
			return err
		}
	}
	return nil
}

type state struct {
	streams   map[string]copyState
	consumers map[string]string   // position of each consumer that nothing pulls from
	messages  map[string][32]byte // "<stream> message <sequence>"
	last      map[string]uint64
}

func (r *rehearsal) snapshot(ctx context.Context) (*state, error) {
	copies, err := r.copies()
	if err != nil {
		return nil, err
	}
	st := &state{streams: copies, consumers: map[string]string{}, messages: map[string][32]byte{}, last: map[string]uint64{}}
	for _, d := range r.defs {
		name := d.stream.Name
		s, err := r.js.Stream(ctx, name)
		if err != nil {
			return nil, err
		}
		listed := map[string]bool{}
		names := s.ConsumerNames(ctx)
		for n := range names.Name() {
			listed[n] = true
		}
		if names.Err() != nil {
			return nil, names.Err()
		}
		for _, c := range d.consumers {
			key := name + "/" + c.Durable
			if !listed[c.Durable] {
				st.consumers[key] = "missing"
				continue
			}
			cons, err := s.Consumer(ctx, c.Durable)
			if err != nil {
				return nil, fmt.Errorf("%s: %w", key, err)
			}
			i := cons.CachedInfo()
			made := i.Created.UTC().Format(time.RFC3339Nano) // another time: lost, and declared again
			if busy[name].consumer == c.Durable {
				st.consumers[key] = "busy, made " + made
				continue
			}
			st.consumers[key] = "made " + made + ", " + fmt.Sprintf("delivered %d/%d, acknowledged to %d/%d, unacknowledged %d, pending %d",
				i.Delivered.Consumer, i.Delivered.Stream, i.AckFloor.Consumer, i.AckFloor.Stream, i.NumAckPending, i.NumPending)
		}
		if err := st.read(ctx, r.nc, name, copies[name]); err != nil {
			return nil, fmt.Errorf("%s: %w", name, err)
		}
	}
	return st, nil
}

// read hashes every message of a stream, from its leader's copy: the client's
// GetMsg may ask any member.
func (st *state) read(ctx context.Context, nc *natsconn.Conn, name string, c copyState) error {
	st.last[name] = c.LastSeq
	if c.Messages == 0 {
		return nil
	}
	var (
		mu   sync.Mutex
		wg   sync.WaitGroup
		errs []error
		next atomic.Uint64
	)
	next.Store(c.FirstSeq)
	for range 32 {
		wg.Go(func() {
			for seq := next.Add(1) - 1; seq <= c.LastSeq; seq = next.Add(1) - 1 {
				var got struct {
					Message struct {
						Subject    string
						Hdrs, Data []byte
						Time       time.Time
					}
					Error *jetstream.APIError
				}
				m, err := nc.RequestWithContext(ctx, "$JS.API.STREAM.MSG.GET."+name, fmt.Appendf(nil, `{"seq":%d}`, seq))
				if err == nil {
					err = json.Unmarshal(m.Data, &got)
				}
				if err == nil && got.Error != nil {
					if got.Error.ErrorCode == jetstream.JSErrCodeMessageNotFound {
						continue
					}
					err = got.Error
				}
				mu.Lock()
				if err != nil {
					errs = append(errs, err)
					mu.Unlock()
					return
				}
				st.messages[fmt.Sprintf("%s message %d", name, seq)] = sha256.Sum256(
					fmt.Appendf(nil, "%s\n%s\n%d\n%s", got.Message.Subject, got.Message.Hdrs, got.Message.Time.UnixNano(), got.Message.Data))
				mu.Unlock()
			}
		})
	}
	wg.Wait()
	return errors.Join(errs...)
}

// compare lists what differs, given how many messages the traffic has added.
// With two versions running, the work queues under load may hold handled messages.
func (st *state) compare(now *state, sent map[string]uint64, mixed bool) []string {
	var out []string
	for name, was := range st.streams {
		is := now.streams[name]
		if is.LastSeq != was.LastSeq+sent[name] {
			out = append(out, fmt.Sprintf("%s: last sequence %d, not %d + %d sent", name, is.LastSeq, was.LastSeq, sent[name]))
		}
		if mixed && (name == "EDGAR" || name == "SCHWAB_TOKENS") {
			continue
		}
		want := was.Messages
		if b := busy[name]; b.consumer != "" && (name == "SCHWAB_MARKET" || name == "EVENTS") {
			want += sent[name] // kept after they are handled
		}
		if is.Messages != want {
			out = append(out, fmt.Sprintf("%s: %d messages, not %d", name, is.Messages, want))
		}
	}
	for name, was := range st.consumers {
		if is := now.consumers[name]; is != was {
			out = append(out, fmt.Sprintf("%s: %s; it was: %s", name, is, was))
		}
	}
	lost := 0
	for key, was := range st.messages {
		if is, ok := now.messages[key]; !ok || is != was {
			if lost++; lost <= 10 {
				out = append(out, fmt.Sprintf("%s: gone or changed (there: %t)", key, ok))
			}
		}
	}
	if lost > 10 {
		out = append(out, fmt.Sprintf("and %d more messages", lost-10))
	}
	slices.Sort(out)
	return out
}

// declareAgain does what each service does when it starts. It reads each
// definition first, because declaring would put a changed one right.
func (r *rehearsal) declareAgain(ctx context.Context) []string {
	var out []string
	same := func(name string, want, have any) {
		if was, is := plain(want), plain(have); was != is {
			out = append(out, fmt.Sprintf("%s: definition changed from %s to %s", name, was, is))
		}
	}
	for _, d := range r.defs {
		s, err := r.js.Stream(ctx, d.stream.Name)
		if err != nil {
			out = append(out, fmt.Sprintf("reading %s: %v", d.stream.Name, err))
			continue
		}
		same(d.stream.Name, d.stream, s.CachedInfo().Config)
		for _, c := range d.consumers {
			have, err := s.Consumer(ctx, c.Durable)
			if err != nil {
				out = append(out, fmt.Sprintf("reading %s/%s: %v", d.stream.Name, c.Durable, err))
				continue
			}
			same(d.stream.Name+"/"+c.Durable, c, have.CachedInfo().Config)
		}
		s, err = r.js.CreateOrUpdateStream(ctx, d.stream)
		if err != nil {
			out = append(out, fmt.Sprintf("declaring %s again: %v", d.stream.Name, err))
			continue
		}
		same(d.stream.Name, d.stream, s.CachedInfo().Config)
		for _, c := range d.consumers {
			got, err := s.CreateOrUpdateConsumer(ctx, c)
			if err != nil {
				out = append(out, fmt.Sprintf("declaring %s/%s again: %v", d.stream.Name, c.Durable, err))
				continue
			}
			same(d.stream.Name+"/"+c.Durable, c, got.CachedInfo().Config)
		}
	}
	return out
}

// plain is a definition as JSON, without what the server adds to its metadata.
func plain(config any) string {
	b, _ := json.Marshal(config)
	var m map[string]any
	_ = json.Unmarshal(b, &m)
	if meta, ok := m["metadata"].(map[string]any); ok {
		maps.DeleteFunc(meta, func(k string, _ any) bool { return strings.HasPrefix(k, "_nats.") })
		if len(meta) == 0 {
			delete(m, "metadata")
		}
	}
	b, _ = json.Marshal(m)
	return string(b)
}

// ── Messages ───────────────────────────────────────────────────────────────

// fill creates every stream and consumer, publishes to each, and leaves each
// consumer partway.
func (r *rehearsal) fill(ctx context.Context) error {
	for _, d := range r.defs {
		name := d.stream.Name
		if err := wait(ctx, "stream "+name, func() error {
			_, err := r.js.CreateOrUpdateStream(ctx, d.stream)
			return err
		}); err != nil {
			return err
		}
		subjects := []string{}
		for _, c := range d.consumers {
			if _, err := r.js.CreateOrUpdateConsumer(ctx, name, c); err != nil {
				return fmt.Errorf("%s/%s: %w", name, c.Durable, err)
			}
			subjects = append(subjects, c.FilterSubjects...)
			if c.FilterSubject != "" {
				subjects = append(subjects, c.FilterSubject)
			}
		}
		if len(subjects) == 0 {
			subjects = d.stream.Subjects
		}
		count := 400
		if name == "EVENTS" || name == "SCHWAB_MARKET" {
			count = 4000
		}
		for i := range count {
			// A key-value bucket keeps one message a key: write some keys twice,
			// which leaves gaps.
			key := i
			if strings.HasPrefix(name, "KV_") {
				key = i % 300
			}
			subject := strings.Replace(subjects[i%len(subjects)], ">", "k"+strconv.Itoa(key), 1)
			msg := nats.NewMsg(subject)
			msg.Data = fmt.Appendf(nil, "%s %d %s", name, i, strings.Repeat("x", 100+i%900))
			if _, err := r.js.PublishMsgAsync(msg, jetstream.WithMsgID("fill-"+strconv.Itoa(i))); err != nil {
				return err
			}
		}
		select {
		case <-r.js.PublishAsyncComplete():
		case <-time.After(time.Minute):
			return fmt.Errorf("%s: %d publishes not acknowledged", name, r.js.PublishAsyncPending())
		}
		s, err := r.js.Stream(ctx, name)
		if err != nil {
			return err
		}
		if got := s.CachedInfo().State.LastSeq; got != uint64(count) {
			return fmt.Errorf("%s: %d messages stored of %d", name, got, count)
		}
		for _, c := range d.consumers {
			if busy[name].consumer == c.Durable {
				continue // the traffic's consumer handles them all
			}
			if err := partway(ctx, s, c); err != nil {
				return fmt.Errorf("%s/%s: %w", name, c.Durable, err)
			}
		}
	}
	return nil
}

// partway acknowledges 12 messages and leaves up to 8 more delivered only.
func partway(ctx context.Context, s jetstream.Stream, c jetstream.ConsumerConfig) error {
	cons, err := s.Consumer(ctx, c.Durable)
	if err != nil {
		return err
	}
	for range 12 {
		m, err := cons.Next(jetstream.FetchMaxWait(10 * time.Second))
		if err != nil {
			return err
		}
		if err := m.DoubleAck(ctx); err != nil {
			return err
		}
	}
	left := 8
	if c.MaxAckPending > 0 {
		left = min(left, c.MaxAckPending)
	}
	batch, err := cons.Fetch(left, jetstream.FetchMaxWait(10*time.Second))
	if err != nil {
		return err
	}
	got := 0
	for range batch.Messages() {
		got++
	}
	if got != left {
		return fmt.Errorf("fetched %d of %d: %w", got, left, batch.Error())
	}
	return nil
}

// traffic publishes to one stream without end, and handles what it reads. It
// starts paused.
type traffic struct {
	js       jetstream.JetStream
	stream   string
	consumer string

	sent   atomic.Uint64
	failed atomic.Pointer[error]
	gate   sync.RWMutex // held for reading while one message is published
	paused bool

	mu      sync.Mutex
	handled map[string]bool
	stored  map[string]time.Time // until it is handled
	slowest time.Duration        // from stored to handled, since the last step
}

func (r *rehearsal) startTraffic(ctx context.Context, stream, consumer, subject string, log *slog.Logger) (*traffic, error) {
	t := &traffic{js: r.js, stream: stream, consumer: consumer, handled: map[string]bool{}, stored: map[string]time.Time{}}
	t.pause()
	var cfg jetstream.ConsumerConfig
	for _, d := range r.defs {
		for _, c := range d.consumers {
			if d.stream.Name == stream && c.Durable == consumer {
				cfg = c
			}
		}
	}
	if cfg.Durable == "" {
		return nil, fmt.Errorf("no consumer %s/%s", stream, consumer)
	}
	go func() {
		err := natsconn.Run(ctx, r.js, natsconn.RunnerConfig{
			Stream: stream, Consumer: cfg, Logger: log,
			Process: func(_ context.Context, msg jetstream.Msg) natsconn.Outcome {
				t.mu.Lock()
				defer t.mu.Unlock()
				id := msg.Headers().Get(nats.MsgIdHdr)
				t.handled[id] = true
				if at, ok := t.stored[id]; ok {
					t.slowest = max(t.slowest, time.Since(at))
					delete(t.stored, id)
				}
				return natsconn.Written()
			},
		})
		if ctx.Err() == nil {
			if err == nil {
				err = errors.New("no error given")
			}
			t.failed.Store(&err)
		}
	}()
	go func() {
		for ctx.Err() == nil {
			t.gate.RLock()
			id := "load-" + strconv.FormatUint(t.sent.Load(), 10)
			// As our publishers do: the same id until the stream has it.
			for ctx.Err() == nil {
				pctx, cancel := context.WithTimeout(ctx, 2*time.Second)
				_, err := r.js.Publish(pctx, subject, []byte(id), jetstream.WithMsgID(id))
				cancel()
				if err == nil {
					t.sent.Add(1)
					t.mu.Lock()
					if !t.handled[id] {
						t.stored[id] = time.Now()
					}
					t.mu.Unlock()
					break
				}
				time.Sleep(100 * time.Millisecond)
			}
			t.gate.RUnlock()
			time.Sleep(20 * time.Millisecond)
		}
	}()
	return t, nil
}

// pause returns once no publish is under way; the publisher then waits.
func (t *traffic) pause() {
	if !t.paused {
		t.gate.Lock()
		t.paused = true
	}
}

func (t *traffic) resume() {
	if t.paused {
		t.paused = false
		t.gate.Unlock()
	}
}

// drained waits until every message sent was handled and the consumer has
// nothing left.
func (t *traffic) drained(ctx context.Context) (sent uint64, err error) {
	sent = t.sent.Load()
	return sent, wait(ctx, "handling", func() error {
		c, err := t.js.Consumer(ctx, t.stream, t.consumer)
		if err != nil {
			return err
		}
		if i := c.CachedInfo(); i.NumPending > 0 || i.NumAckPending > 0 {
			return fmt.Errorf("%d to deliver, %d to acknowledge", i.NumPending, i.NumAckPending)
		}
		t.mu.Lock()
		defer t.mu.Unlock()
		missing := 0
		for i := range sent {
			if !t.handled["load-"+strconv.FormatUint(i, 10)] {
				missing++
			}
		}
		if missing > 0 {
			return fmt.Errorf("%d were never handled", missing)
		}
		return nil
	})
}

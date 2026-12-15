package source

import (
	"errors"
	"os/exec"
	"strings"
	"testing"
	"time"
)

// Every call is bounded in time and size (P9): findings e2#31, e2#49.
func TestKubectlIsBounded(t *testing.T) {
	for _, bin := range []string{"sleep", "yes"} {
		if _, err := exec.LookPath(bin); err != nil {
			t.Skipf("%s not on PATH", bin)
		}
	}
	start := time.Now()
	if _, err := (Kubectl{Bin: "sleep", Timeout: 200 * time.Millisecond}).Kubectl("5"); err == nil {
		t.Error("a call that never answers returned")
	}
	if d := time.Since(start); d > 3*time.Second {
		t.Errorf("the deadline did not stop the call: %s", d)
	}
	// the deadline is far off, so only the size cap can stop this one
	start = time.Now()
	if _, err := (Kubectl{Bin: "yes", MaxBytes: 1 << 16, Timeout: 20 * time.Second}).Kubectl(); err == nil {
		t.Error("an endless body returned")
	} else if !errors.Is(err, errTooLarge) {
		t.Errorf("an endless body stopped, but not by the size cap: %v", err)
	}
	if d := time.Since(start); d > 3*time.Second {
		t.Errorf("the size cap did not stop the call: %s", d)
	}
	// One two-byte write against a one-byte cap: the write is refused whole, the buffer stays
	// empty, and the command's own failure is what Run reports, so only the writer can say why.
	if _, err := (Kubectl{Bin: "sh", MaxBytes: 1}).Kubectl("-c", "printf ab; exit 3"); !errors.Is(err, errTooLarge) {
		t.Errorf("a write over the cap stopped, but not by the size cap: %v", err)
	}
	// An answer exactly at the cap is whole, not too large.
	if out, err := (Kubectl{Bin: "sh", MaxBytes: 1}).Kubectl("-c", "printf a"); err != nil || string(out) != "a" {
		t.Errorf("an answer exactly at the cap: %q %v", out, err)
	}
	out, err := (Kubectl{Bin: "echo", MaxBytes: 1 << 16}).Kubectl("hello")
	if err != nil || string(out) != "hello\n" {
		t.Errorf("a small answer: %q %v", out, err)
	}
}

// Which cause a failed call reports, without a subprocess's timing.
func TestClassify(t *testing.T) {
	exit := errors.New("signal: broken pipe")
	if err := classify(exit, true, true, time.Second); !errors.Is(err, errTooLarge) {
		t.Errorf("a refused write and a passed deadline: %v", err)
	}
	if err := classify(exit, true, false, time.Second); !errors.Is(err, errTooLarge) {
		t.Errorf("a refused write: %v", err)
	}
	if err := classify(exit, false, true, time.Second); err == nil || errors.Is(err, errTooLarge) || err.Error() != "no answer within 1s" {
		t.Errorf("a passed deadline: %v", err)
	}
	if err := classify(exit, false, false, time.Second); err != exit {
		t.Errorf("a plain failure: %v", err)
	}
	if err := classify(nil, false, false, time.Second); err != nil {
		t.Errorf("success: %v", err)
	}
}

// Codex review 345 #13: a command that floods stderr does not grow the
// collector: stderr is kept to its first 64 KiB, for the log only.
func TestKubectlStderrIsCapped(t *testing.T) {
	if _, err := exec.LookPath("sh"); err != nil {
		t.Skip("sh not on PATH")
	}
	var log strings.Builder
	_, err := (Kubectl{Bin: "sh", Log: &log}).Kubectl("-c", "yes 0123456789 | head -c 4000000 >&2; exit 3")
	if err == nil {
		t.Fatal("a failed call returned")
	}
	if n := log.Len(); n > 70<<10 || n < 60<<10 {
		t.Errorf("the log of a call that wrote 4 MB to stderr holds %d bytes", n)
	}
}

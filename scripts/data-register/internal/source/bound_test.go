package source

import (
	"errors"
	"os/exec"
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
	// Over the cap, then past the deadline while the shell sleeps: the size cap is still the cause.
	if _, err := (Kubectl{Bin: "sh", MaxBytes: 1, Timeout: 300 * time.Millisecond}).Kubectl("-c", "printf ab; sleep 5"); !errors.Is(err, errTooLarge) {
		t.Errorf("an overflow followed by the deadline: %v", err)
	}
	out, err := (Kubectl{Bin: "echo", MaxBytes: 1 << 16}).Kubectl("hello")
	if err != nil || string(out) != "hello\n" {
		t.Errorf("a small answer: %q %v", out, err)
	}
}

package collect

import (
	"encoding/json"
	"os"
	"testing"
)

func TestHealthyWorld(t *testing.T) {
	w := &world{}
	s, err := collector(w).Collect()
	if err != nil {
		t.Fatal(err)
	}
	if len(s.Warnings) > 0 {
		t.Errorf("warnings: %v", s.Warnings)
	}
	for id, d := range s.Datasets {
		if len(d.Problems) > 0 {
			t.Errorf("%s: problems %v", id, d.Problems)
		}
	}
	for _, c := range w.calls {
		if len(c) > 7 && c[:7] == "unknown" {
			t.Errorf("unanswered call %s", c)
		}
	}
	if os.Getenv("DUMP") != "" {
		b, _ := json.MarshalIndent(s, "", " ")
		os.WriteFile(os.Getenv("DUMP"), b, 0o644)
	}
}

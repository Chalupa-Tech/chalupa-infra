package strict

import (
	"strings"
	"testing"
)

func TestYAMLWholeFileOnly(t *testing.T) {
	type doc struct {
		A int `yaml:"a"`
	}
	var d doc
	if err := YAML([]byte("a: 1\n"), &d, true); err != nil || d.A != 1 {
		t.Fatalf("one document: %v %v", d, err)
	}
	for name, in := range map[string]string{
		"a second document": "a: 1\n---\na: 2\n",
		"malformed after":   "a: 1\n---\n: : [\n",
	} {
		if err := YAML([]byte(in), &doc{}, true); err == nil || !strings.Contains(err.Error(), "more than one YAML document") {
			t.Errorf("%s: %v", name, err)
		}
	}
	if err := YAML([]byte("a: 1\nb: 2\n"), &doc{}, true); err == nil {
		t.Error("an unknown key was accepted with knownFields")
	}
	if err := YAML([]byte("a: 1\nb: 2\n"), &doc{}, false); err != nil {
		t.Errorf("an unknown key without knownFields: %v", err)
	}
}

func TestJSONWholeFileOnly(t *testing.T) {
	type doc struct {
		A int `json:"a"`
	}
	var d doc
	if err := JSON([]byte(`{"a":1}`+"\n"), &d, true); err != nil || d.A != 1 {
		t.Fatalf("one value: %v %v", d, err)
	}
	for name, in := range map[string]string{
		"a second value":  `{"a":1}{"a":2}`,
		"junk after":      `{"a":1} x`,
		"a trailing list": `{"a":1} [`,
	} {
		if err := JSON([]byte(in), &doc{}, true); err == nil || !strings.Contains(err.Error(), "more than one JSON value") {
			t.Errorf("%s: %v", name, err)
		}
	}
	if err := JSON([]byte(`{"a":1,"b":2}`), &doc{}, true); err == nil {
		t.Error("an unknown key was accepted with disallowUnknown")
	}
}

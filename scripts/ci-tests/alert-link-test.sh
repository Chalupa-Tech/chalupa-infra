#!/usr/bin/env bash
# Runs vmalert's link template (observability values.yaml,
# external.alert.source) as vmalert does, and fails when any query could make a
# link Discord refuses. alertmanager-discord answers Alertmanager 200 either
# way, so a refused message is lost without a trace in Alertmanager
# (alert-triage phase-27).
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/alert-link.XXXXXX")"
trap 'rm -rf "$work"' EXIT

python3 - "$root/k8s/platform/observability/values.yaml" "$work/source.tpl" <<'PY'
import sys
import yaml

values = yaml.safe_load(open(sys.argv[1]))
args = values["victoria-metrics-k8s-stack"]["vmalert"]["spec"]["extraArgs"]
tpl = args.get("external.alert.source", "")
# The chart runs the value through Helm's tpl: a raw string keeps it whole.
assert tpl.startswith("{{`") and tpl.endswith("`}}"), \
    "external.alert.source is missing or not a Helm raw string: the chart's own link carries the whole query"
open(sys.argv[2], "w").write(tpl[3:-3])
PY

cat >"$work/main.go" <<'GO'
package main

import (
	"encoding/json"
	"fmt"
	"net/url"
	"os"
	"strings"
	"text/template"
	"time"
)

// Discord's limit on a link in a message.
const limit = 2048

func main() {
	text, err := os.ReadFile(os.Args[1])
	if err != nil {
		panic(err)
	}
	// Stand-ins for vmalert's functions of these names. The template measures
	// what they return, so the bound does not depend on how they escape.
	tpl := template.Must(template.New("tpl").Funcs(template.FuncMap{
		"jsonEscape": func(s string) string {
			b, err := json.Marshal(s)
			if err != nil {
				panic(err)
			}
			return string(b)
		},
		"queryEscape": url.QueryEscape,
	}).Parse(string(text)))

	link := func(name, expr string) (string, string) {
		var out strings.Builder
		data := map[string]any{
			"Expr": expr, "Labels": map[string]string{"alertname": name}, "ActiveAt": time.Unix(1798050860, 0),
		}
		if err := tpl.Execute(&out, data); err != nil {
			fail("%v", err)
		}
		full := "https://grafana.chalupatech.com/" + out.String()
		start := strings.Index(full, `"expr":`) + len(`"expr":`)
		end := strings.Index(full, `,"refId"`)
		var shown string
		decoded, err := url.QueryUnescape(full[start:end])
		if err != nil || json.Unmarshal([]byte(decoded), &shown) != nil {
			fail("the link's query does not decode: %s", full)
		}
		return full, shown
	}

	name := "LongestAlertNameInTheRulesOrLongerStillSoItIsCovered"
	// One byte each, and the characters that escaping grows the most.
	for _, unit := range []string{"a", " ", "\"", "\n", "é"} {
		for n := 1; n <= 4000; n++ {
			expr := strings.Repeat(unit, n)
			full, shown := link(name, expr)
			if len(full) > limit {
				fail("%d times %q makes a link of %d characters", n, unit, len(full))
			}
			if shown != expr && shown != fmt.Sprintf("ALERTS{alertname=%q}", name) {
				fail("%d times %q links to %q", n, unit, shown)
			}
		}
	}
	if _, shown := link("KubePodCrashLooping", `up{job="x"} == 0`); shown != `up{job="x"} == 0` {
		fail("a short query links to %q", shown)
	}
	if _, shown := link("CronJobFailed", strings.Repeat(`kube_job_owner{namespace="x"} or `, 100)); shown != `ALERTS{alertname="CronJobFailed"}` {
		fail("a long query links to %q", shown)
	}
}

func fail(format string, args ...any) {
	fmt.Fprintf(os.Stderr, "FAIL: "+format+"\n", args...)
	os.Exit(1)
}
GO

(cd "$work" && GO111MODULE=off go run main.go source.tpl)
echo "PASS: alert links fit Discord"

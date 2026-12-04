// Command nats-jetstream emits the canonical JSON for the NATS JetStream
// Grafana dashboard (alert-triage phase-21). build.sh writes it to
// k8s/platform/observability/files/nats-jetstream.json.
package main

import (
	"fmt"
	"os"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/dashboards/internal/natsjetstream"
)

func main() {
	out, err := natsjetstream.Render()
	if err != nil {
		fmt.Fprintf(os.Stderr, "nats-jetstream: %v\n", err)
		os.Exit(1)
	}
	if _, err := os.Stdout.Write(out); err != nil {
		fmt.Fprintf(os.Stderr, "nats-jetstream: write stdout: %v\n", err)
		os.Exit(1)
	}
}

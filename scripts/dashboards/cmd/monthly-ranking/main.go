// Command monthly-ranking emits the canonical JSON for the private
// monthly ranking Grafana dashboard. CI invokes it via
// `go run ./cmd/monthly-ranking > k8s/platform/observability/files/private-orgs/monthly-ranking.json`.
package main

import (
	"fmt"
	"os"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/dashboards/internal/monthlyranking"
)

func main() {
	out, err := monthlyranking.Render()
	if err != nil {
		fmt.Fprintf(os.Stderr, "monthly-ranking: %v\n", err)
		os.Exit(1)
	}
	if _, err := os.Stdout.Write(out); err != nil {
		fmt.Fprintf(os.Stderr, "monthly-ranking: write stdout: %v\n", err)
		os.Exit(1)
	}
}

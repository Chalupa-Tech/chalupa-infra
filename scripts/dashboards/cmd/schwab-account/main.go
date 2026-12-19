// Command schwab-account emits the canonical JSON for the private
// live-account Grafana dashboard. CI invokes it via
// `go run ./cmd/schwab-account > k8s/platform/observability/files/private-orgs/schwab-account.json`.
package main

import (
	"fmt"
	"os"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/dashboards/internal/schwabaccount"
)

func main() {
	out, err := schwabaccount.Render()
	if err != nil {
		fmt.Fprintf(os.Stderr, "schwab-account: %v\n", err)
		os.Exit(1)
	}
	if _, err := os.Stdout.Write(out); err != nil {
		fmt.Fprintf(os.Stderr, "schwab-account: write stdout: %v\n", err)
		os.Exit(1)
	}
}

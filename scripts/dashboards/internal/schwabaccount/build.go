// Package schwabaccount composes the live account's dashboard, which is
// served only in the tenant's private Grafana organization
// (docs/runbooks/grafana-private-organization.md), with the market data that
// belongs beside it. That organization has two datasources: its own database
// login (datasources.SchwabAccount) and the metrics store under the name it
// has in the main organization (datasources.Victoria). No other exists there.
package schwabaccount

import (
	"bytes"
	"encoding/json"
	"fmt"

	"github.com/grafana/grafana-foundation-sdk/go/dashboard"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/dashboards/internal/common/datasources"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/dashboards/internal/common/layout"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/dashboards/internal/common/normalize"
)

const (
	dashboardTitle = "Schwab Account"
	dashboardUID   = "schwab-account"

	// accountQuery lists the accounts with a recent snapshot.
	accountQuery = "SELECT DISTINCT source FROM account_snapshots WHERE time > now() - INTERVAL '7 days' ORDER BY source"
)

func accountVar() *dashboard.QueryVariableBuilder {
	query := accountQuery
	return dashboard.NewQueryVariableBuilder("account").
		Label("Account").
		Datasource(datasources.SchwabAccount()).
		Query(dashboard.StringOrMap{String: &query}).
		Refresh(dashboard.VariableRefreshOnDashboardLoad)
}

func compose() (dashboard.Dashboard, error) {
	return dashboard.NewDashboardBuilder(dashboardTitle).
		Uid(dashboardUID).
		Description("The live account, from its 15-minute snapshots, and its market data. Private to this organization.").
		Tooltip(dashboard.DashboardCursorSyncCrosshair).
		Tags([]string{"schwab", "account"}).
		Refresh("5m").
		Time("now-30d", "now").
		WithVariable(accountVar()).
		WithVariable(symbolVar()).
		WithRow(layout.Row(100, 0, "Summary")).
		WithPanel(accountValue(1)).
		WithPanel(dayPnL(1)).
		WithPanel(buyingPower(1)).
		WithPanel(unrealizedPnL(1)).
		WithPanel(snapshotAge(1)).
		WithPanel(valueOverTime(5)).
		WithRow(layout.Row(200, 14, "Positions")).
		WithPanel(positions(15)).
		WithPanel(allocation(29)).
		WithPanel(dayPnLByPosition(29)).
		WithRow(layout.Row(400, 39, "Market")).
		WithPanel(priceChart(40)).
		WithPanel(quoteDetails(40)).
		WithPanel(marketOverview(54)).
		WithPanel(topMovers(64)).
		WithRow(layout.Row(300, 72, "Orders")).
		WithPanel(recentOrders(73)).
		Build()
}

// Render returns the canonical, committable JSON. It builds twice and fails
// if the two differ, so non-determinism shows here before the CI gate.
func Render() ([]byte, error) {
	first, err := encode()
	if err != nil {
		return nil, err
	}
	second, err := encode()
	if err != nil {
		return nil, err
	}
	if !bytes.Equal(first, second) {
		return nil, fmt.Errorf("non-deterministic build: two consecutive renders produced different JSON")
	}
	return first, nil
}

func encode() ([]byte, error) {
	model, err := compose()
	if err != nil {
		return nil, fmt.Errorf("compose: %w", err)
	}
	raw, err := json.Marshal(model)
	if err != nil {
		return nil, fmt.Errorf("marshal SDK output: %w", err)
	}
	return normalize.Render(raw)
}

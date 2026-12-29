// universe_quotes.go: the quote of every listed stock (market-data phase 60).
// Row 300, panels 301-302. Empty while the feed's UNIVERSE_QUOTES_INTERVAL is off.
package rows

import (
	"github.com/grafana/grafana-foundation-sdk/go/common"
	"github.com/grafana/grafana-foundation-sdk/go/dashboard"
	"github.com/grafana/grafana-foundation-sdk/go/prometheus"
	"github.com/grafana/grafana-foundation-sdk/go/stat"
	"github.com/grafana/grafana-foundation-sdk/go/timeseries"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/dashboards/internal/common/datasources"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/dashboards/internal/common/layout"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/dashboards/internal/common/thresholds"
)

const universeQuotesHeight = 7 // 1 (row) + 6 (panels)

// UniverseQuotes shows whether every listed stock's quote is being kept.
func UniverseQuotes(db *dashboard.DashboardBuilder, yBase int) int {
	db.WithRow(layout.Row(300, yBase, "Quotes of Every Listed Stock"))
	db.WithPanel(universePassesLost(yBase + 1))
	db.WithPanel(universeQuotesLatestPass(yBase + 1))
	return universeQuotesHeight
}

func universePassesLost(y int) *stat.PanelBuilder {
	return stat.NewPanelBuilder().
		Id(301).
		Title("Passes Lost / 24h").
		Description("Partial: a request failed twice (500 stocks each) or its quotes could not be sent to the store. Missed: the pass was not taken. Passes due while the feed was down are not counted.").
		GridPos(layout.Pos(0, y, 6, 6)).
		Datasource(datasources.Victoria()).
		WithTarget(prometheus.NewDataqueryBuilder().
			RefId("A").
			Expr(`sum by (outcome) (increase(schwab_feed_universe_quote_passes_total{registration=~"$registration", outcome!="whole"}[24h]))`).
			LegendFormat("{{outcome}}")).
		Decimals(0).
		Thresholds(thresholds.Build([]thresholds.Step{
			{Color: "green", Value: nil},
			{Color: "yellow", Value: pp(1)},
			{Color: "red", Value: pp(5)},
		})).
		ColorMode(common.BigValueColorModeBackground).
		GraphMode(common.BigValueGraphModeNone).
		ReduceOptions(common.NewReduceDataOptionsBuilder().
			Calcs([]string{"lastNotNull"}))
}

func universeQuotesLatestPass(y int) *timeseries.PanelBuilder {
	return timeseries.NewPanelBuilder().
		Id(302).
		Title("Stocks in the Latest Pass").
		Description("Stocks asked for, and quotes sent to the store, in the latest pass").
		GridPos(layout.Pos(6, y, 18, 6)).
		Datasource(datasources.Victoria()).
		WithTarget(prometheus.NewDataqueryBuilder().
			RefId("A").
			Expr(`max(schwab_feed_universe_quotes_asked{registration=~"$registration"})`).
			LegendFormat("asked for")).
		WithTarget(prometheus.NewDataqueryBuilder().
			RefId("B").
			Expr(`max(schwab_feed_universe_quotes_published{registration=~"$registration"})`).
			LegendFormat("quotes sent")).
		LineWidth(2).
		ColorScheme(dashboard.NewFieldColorBuilder().Mode(dashboard.FieldColorModeIdPaletteClassic))
}

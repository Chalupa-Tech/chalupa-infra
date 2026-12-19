// market_data.go — quotes and change %: row 200, panels 202 and 203.
// 201, 204 and 205 showed the live account. Account data belongs in the
// private Grafana organization (internal/schwabaccount), never here.
// Pre-port hand-written ids did not exist (panels were anonymous).
package rows

import (
	"github.com/grafana/grafana-foundation-sdk/go/common"
	"github.com/grafana/grafana-foundation-sdk/go/dashboard"
	"github.com/grafana/grafana-foundation-sdk/go/prometheus"
	"github.com/grafana/grafana-foundation-sdk/go/table"
	"github.com/grafana/grafana-foundation-sdk/go/timeseries"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/dashboards/internal/common/datasources"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/dashboards/internal/common/layout"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/dashboards/internal/common/thresholds"
)

const (
	marketDataRowID    = 200
	marketDataRowTitle = "Market Data"
	marketDataHeight   = 19 // 1 (row) + 10 (table) + 8 (ts)
)

func MarketData(db *dashboard.DashboardBuilder, yBase int) int {
	db.WithRow(layout.Row(marketDataRowID, yBase, marketDataRowTitle))
	db.WithPanel(quotePrices(yBase + 1))
	db.WithPanel(priceChangeRolling(yBase + 11))
	return marketDataHeight
}

// quotePrices — id 202. The widest panel on the dashboard: a 3-query
// instant-table join (price / change% / volume) keyed on `symbol`,
// with field-level overrides for unit + cell coloring on Change %.
//
// The seriesToColumns transformation merges three Prometheus instant
// frames (one per query) into a single row-per-symbol view; organize
// drops the per-query Time columns and renames the Value #A/B/C
// outputs to human-readable column titles. Overrides give Price a $
// unit, Volume a short unit, and Change % a percent unit + red→green
// color-background threshold.
func quotePrices(y int) *table.PanelBuilder {
	pricePromQL := `max by (symbol) (schwab_quote_price{registration=~"$registration", symbol=~"$symbol"})`
	changePromQL := `max by (symbol) (schwab_quote_change_pct{registration=~"$registration", symbol=~"$symbol"})`
	volumePromQL := `max by (symbol) (schwab_quote_volume{registration=~"$registration", symbol=~"$symbol"})`

	seriesToColumns := dashboard.DataTransformerConfig{
		Id:      "seriesToColumns",
		Options: map[string]any{"byField": "symbol"},
	}
	organize := dashboard.DataTransformerConfig{
		Id: "organize",
		Options: map[string]any{
			"renameByName": map[string]any{
				"Value #A": "Price",
				"Value #B": "Change %",
				"Value #C": "Volume",
			},
			"excludeByName": map[string]any{
				"Time":   true,
				"Time 1": true,
				"Time 2": true,
				"Time 3": true,
			},
		},
	}

	return table.NewPanelBuilder().
		Id(202).
		Title("Quote Prices").
		Description("Latest price for each symbol").
		GridPos(layout.Pos(0, y, 24, 10)).
		Datasource(datasources.Victoria()).
		WithTarget(prometheus.NewDataqueryBuilder().
			RefId("A").
			Expr(pricePromQL).
			LegendFormat("{{symbol}}").
			Instant().
			Format(prometheus.PromQueryFormatTable)).
		WithTarget(prometheus.NewDataqueryBuilder().
			RefId("B").
			Expr(changePromQL).
			LegendFormat("{{symbol}}").
			Instant().
			Format(prometheus.PromQueryFormatTable)).
		WithTarget(prometheus.NewDataqueryBuilder().
			RefId("C").
			Expr(volumePromQL).
			LegendFormat("{{symbol}}").
			Instant().
			Format(prometheus.PromQueryFormatTable)).
		WithTransformation(seriesToColumns).
		WithTransformation(organize).
		OverrideByName("Price", []dashboard.DynamicConfigValue{
			{Id: "unit", Value: "currencyUSD"},
			{Id: "decimals", Value: 2},
		}).
		OverrideByName("Change %", []dashboard.DynamicConfigValue{
			{Id: "unit", Value: "percent"},
			{Id: "decimals", Value: 2},
			{Id: "thresholds", Value: map[string]any{
				"mode": "absolute",
				"steps": []map[string]any{
					{"color": "red", "value": nil},
					{"color": "green", "value": 0},
				},
			}},
			{Id: "custom.cellOptions", Value: map[string]any{"type": "color-background"}},
		}).
		OverrideByName("Volume", []dashboard.DynamicConfigValue{
			{Id: "unit", Value: "short"},
			{Id: "decimals", Value: 0},
		})
}

// priceChangeRolling — id 203. 15-minute price drift, multi-symbol.
// palette-classic mandatory by feedback memory
// `reference_grafana_multi_series_coloring`: panels iterating over
// `$symbol` must use it, otherwise every series collides on the same
// hash color.
func priceChangeRolling(y int) *timeseries.PanelBuilder {
	steps := thresholds.Build([]thresholds.Step{
		{Color: "red", Value: nil},
		{Color: "green", Value: pp(0)},
	})
	return timeseries.NewPanelBuilder().
		Id(203).
		Title("Price Change % (15m rolling)").
		Description("Percentage price change over a rolling 15-minute window").
		GridPos(layout.Pos(0, y, 24, 8)).
		Datasource(datasources.Victoria()).
		WithTarget(prometheus.NewDataqueryBuilder().
			RefId("A").
			Expr(`100 * (max by (symbol) (schwab_quote_price{registration=~"$registration", symbol=~"$symbol"}) / max by (symbol) (schwab_quote_price{registration=~"$registration", symbol=~"$symbol"} offset 15m) - 1)`).
			LegendFormat("{{symbol}}")).
		Unit("percent").
		Decimals(2).
		LineWidth(2).
		FillOpacity(0).
		PointSize(4).
		ShowPoints(common.VisibilityModeAlways).
		Thresholds(steps).
		ColorScheme(dashboard.NewFieldColorBuilder().Mode(dashboard.FieldColorModeIdPaletteClassic)).
		Tooltip(common.NewVizTooltipOptionsBuilder().
			Mode(common.TooltipDisplayModeMulti).
			Sort(common.SortOrderDescending))
}

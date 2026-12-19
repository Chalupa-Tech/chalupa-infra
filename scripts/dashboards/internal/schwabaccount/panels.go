package schwabaccount

import (
	"github.com/grafana/grafana-foundation-sdk/go/bargauge"
	"github.com/grafana/grafana-foundation-sdk/go/common"
	"github.com/grafana/grafana-foundation-sdk/go/dashboard"
	"github.com/grafana/grafana-foundation-sdk/go/piechart"
	"github.com/grafana/grafana-foundation-sdk/go/stat"
	"github.com/grafana/grafana-foundation-sdk/go/table"
	"github.com/grafana/grafana-foundation-sdk/go/timeseries"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/dashboards/internal/common/datasources"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/dashboards/internal/common/layout"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/dashboards/internal/common/sql"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/dashboards/internal/common/thresholds"
)

const (
	// latestTime is the newest account message. Positions are matched to it,
	// not to their own newest row, so an account that has sold everything
	// shows no positions instead of its last ones. The 7-day bound keeps the
	// read to the uncompressed chunks and covers any market closure.
	latestTime = "(SELECT max(time) FROM account_snapshots WHERE source = '$account' AND time > now() - INTERVAL '7 days')"

	fromLatestAccount = " FROM account_snapshots WHERE source = '$account' AND time = " + latestTime

	fromLatestPositions = " FROM position_snapshots WHERE source = '$account' AND time = " + latestTime +
		" AND time > now() - INTERVAL '7 days'"

	// unrealized is market value less cost. A short position's market value
	// is negative and so is its signed quantity. An option's average price is
	// per share and its contract is 100 shares.
	unrealized = "market_value - average_price * (coalesce(long_quantity, 0) - coalesce(short_quantity, 0))" +
		" * CASE WHEN asset_type = 'OPTION' THEN 100 ELSE 1 END"
)

func zero() *float64 { z := 0.0; return &z }

// redGreen colours a gain or loss: red below zero, green from zero up.
func redGreen() *dashboard.ThresholdsConfigBuilder {
	return thresholds.Build([]thresholds.Step{{Color: "red", Value: nil}, {Color: "green", Value: zero()}})
}

func single(color string) *dashboard.ThresholdsConfigBuilder {
	return thresholds.Build([]thresholds.Step{{Color: color, Value: nil}})
}

func tile(id uint32, title, query string, x, y, w int, steps *dashboard.ThresholdsConfigBuilder) *stat.PanelBuilder {
	return stat.NewPanelBuilder().
		Id(id).
		Title(title).
		GridPos(layout.Pos(x, y, w, 4)).
		Datasource(datasources.SchwabAccount()).
		WithTarget(sql.Table("A", query)).
		Unit("currencyUSD").
		Decimals(2).
		Thresholds(steps).
		ColorMode(common.BigValueColorModeBackground).
		GraphMode(common.BigValueGraphModeNone).
		ReduceOptions(common.NewReduceDataOptionsBuilder().Calcs([]string{"lastNotNull"}))
}

func accountValue(y int) *stat.PanelBuilder {
	return tile(101, "Account Value", "SELECT total_value"+fromLatestAccount, 0, y, 5, single("blue"))
}

func dayPnL(y int) *stat.PanelBuilder {
	return tile(102, "Day P&L", "SELECT day_gain_loss"+fromLatestAccount, 5, y, 5, redGreen())
}

func buyingPower(y int) *stat.PanelBuilder {
	return tile(103, "Buying Power", "SELECT buying_power"+fromLatestAccount, 10, y, 5, single("purple"))
}

func unrealizedPnL(y int) *stat.PanelBuilder {
	return tile(104, "Unrealized P&L", "SELECT sum("+unrealized+") AS unrealized"+fromLatestPositions, 15, y, 5, redGreen())
}

// lastSnapshot dates the other panels: they keep showing the last snapshot
// for up to 7 days after the feed stops.
func lastSnapshot(y int) *stat.PanelBuilder {
	return tile(105, "Last Snapshot", "SELECT extract(epoch FROM "+latestTime+") * 1000 AS snapshot", 20, y, 4, single("text")).
		Description("When the values here were read from Schwab. A snapshot arrives about every 15 minutes.").
		Unit("dateTimeFromNow").
		ColorMode(common.BigValueColorModeNone)
}

// valueOverTime skips a stored 0: before 2026-12-12 a value Schwab did not
// send was written as 0 (data-contracts account_snapshots, limitations).
func valueOverTime(y int) *timeseries.PanelBuilder {
	return timeseries.NewPanelBuilder().
		Id(106).
		Title("Account Value Over Time").
		GridPos(layout.Pos(0, y, 24, 9)).
		Datasource(datasources.SchwabAccount()).
		WithTarget(sql.TimeSeries("A", "SELECT time, total_value AS \"Account Value\" FROM account_snapshots"+
			" WHERE $__timeFilter(time) AND source = '$account' AND total_value <> 0 ORDER BY time")).
		Unit("currencyUSD").
		LineWidth(2).
		FillOpacity(10).
		ShowPoints(common.VisibilityModeNever)
}

func positions(y int) *table.PanelBuilder {
	gainLoss := []dashboard.DynamicConfigValue{
		{Id: "thresholds", Value: map[string]any{
			"mode": "absolute",
			"steps": []map[string]any{
				{"color": "red", "value": nil},
				{"color": "green", "value": 0},
			},
		}},
		{Id: "custom.cellOptions", Value: map[string]any{"type": "color-text"}},
	}
	return table.NewPanelBuilder().
		Id(201).
		Title("Positions").
		GridPos(layout.Pos(0, y, 24, 10)).
		Datasource(datasources.SchwabAccount()).
		WithTarget(sql.Table("A", "SELECT symbol AS \"Symbol\","+
			" coalesce(long_quantity, 0) - coalesce(short_quantity, 0) AS \"Quantity\","+
			" average_price AS \"Avg Cost\", market_value AS \"Market Value\","+
			" "+unrealized+" AS \"Unrealized P&L\", day_gain_loss AS \"Day P&L\""+
			fromLatestPositions+" ORDER BY market_value DESC NULLS LAST")).
		Unit("currencyUSD").
		OverrideByName("Quantity", []dashboard.DynamicConfigValue{{Id: "unit", Value: "none"}}).
		OverrideByName("Unrealized P&L", gainLoss).
		OverrideByName("Day P&L", gainLoss)
}

// everyRow shows one value per row of a table result, named by its symbol.
func everyRow() *common.ReduceDataOptionsBuilder {
	return common.NewReduceDataOptionsBuilder().Values(true).Calcs([]string{"lastNotNull"})
}

func allocation(y int) *piechart.PanelBuilder {
	return piechart.NewPanelBuilder().
		Id(202).
		Title("Position Allocation").
		GridPos(layout.Pos(0, y, 12, 10)).
		Datasource(datasources.SchwabAccount()).
		WithTarget(sql.Table("A", "SELECT symbol, market_value"+fromLatestPositions+
			" AND market_value > 0 ORDER BY market_value DESC")).
		Unit("currencyUSD").
		Decimals(0).
		ColorScheme(dashboard.NewFieldColorBuilder().Mode(dashboard.FieldColorModeIdPaletteClassic)).
		PieType(piechart.PieChartTypeDonut).
		Legend(piechart.NewPieChartLegendOptionsBuilder().
			ShowLegend(true).
			DisplayMode(common.LegendDisplayModeTable).
			Placement(common.LegendPlacementRight).
			Values([]piechart.PieChartLegendValues{piechart.PieChartLegendValuesValue, piechart.PieChartLegendValuesPercent})).
		ReduceOptions(everyRow())
}

func dayPnLByPosition(y int) *bargauge.PanelBuilder {
	return bargauge.NewPanelBuilder().
		Id(203).
		Title("Day P&L by Position").
		GridPos(layout.Pos(12, y, 12, 10)).
		Datasource(datasources.SchwabAccount()).
		WithTarget(sql.Table("A", "SELECT symbol, day_gain_loss"+fromLatestPositions+
			" AND day_gain_loss IS NOT NULL ORDER BY day_gain_loss DESC")).
		Unit("currencyUSD").
		Decimals(2).
		Thresholds(redGreen()).
		Orientation(common.VizOrientationHorizontal).
		DisplayMode(common.BarGaugeDisplayModeGradient).
		ReduceOptions(everyRow())
}

// recentOrders shows each order's newest state.
func recentOrders(y int) *table.PanelBuilder {
	return table.NewPanelBuilder().
		Id(301).
		Title("Recent Orders").
		Description("Each order's latest state, recorded when a change is seen. Empty until the feed sees an order.").
		GridPos(layout.Pos(0, y, 24, 8)).
		Datasource(datasources.SchwabAccount()).
		WithTarget(sql.Table("A", "SELECT entered_time AS \"Entered\", symbol AS \"Symbol\", side AS \"Side\","+
			" order_type AS \"Type\", status AS \"Status\", quantity AS \"Qty\", filled_qty AS \"Filled\","+
			" price AS \"Price\", filled_price AS \"Fill Price\", observed_at AS \"Last Change\""+
			" FROM (SELECT DISTINCT ON (order_id) * FROM order_status_history"+
			" WHERE source = '$account' AND $__timeFilter(observed_at) ORDER BY order_id, observed_at DESC) latest"+
			" ORDER BY entered_time DESC NULLS LAST LIMIT 50"))
}

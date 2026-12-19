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
	// latestTime is the newest account message of the last day. Positions are
	// matched to it, not to their own newest row, so an account that has sold
	// everything shows no positions instead of its last ones. Snapshots arrive
	// every 15 minutes, weekends included, so past a day the tiles say "No
	// data" instead of showing an old balance as the current one. A row dated
	// in the future is no snapshot of now: it would hide that the feed stopped.
	latestTime = "(SELECT max(time) FROM account_snapshots WHERE source = '$account' AND time > now() - INTERVAL '1 day' AND time <= now())"

	fromLatestAccount = " FROM account_snapshots WHERE source = '$account' AND time = " + latestTime

	fromLatestPositions = " FROM position_snapshots WHERE source = '$account' AND time = " + latestTime +
		" AND time > now() - INTERVAL '1 day'"

	// unrealized is market value less cost, and NULL when any part of it is
	// missing. A short position's market value is negative and so is its
	// signed quantity. An option's average price is per share and its contract
	// is taken as 100 shares: the snapshot does not record another multiplier.
	unrealized = "market_value - average_price * (long_quantity - short_quantity)" +
		" * CASE WHEN asset_type = 'OPTION' THEN 100 WHEN asset_type <> '' THEN 1 END"

	// unrealizedTotal is 0 for an account with no positions, and NULL ("No
	// data") when there is no snapshot or one position cannot be valued: a sum
	// would skip that position and show the rest as the account's total.
	unrealizedTotal = "SELECT CASE WHEN " + latestTime + " IS NOT NULL AND count(*) = count(" + unrealized + ")" +
		" THEN coalesce(sum(" + unrealized + "), 0) END AS unrealized" + fromLatestPositions

	optionNote = "An option is counted as 100 shares a contract."

	// dayTime is the snapshot to read the day's gain or loss from. Schwab sets
	// it back to zero at about 3:30 in the morning, New York time, weekends
	// included, so the newest snapshot says $0 until trading starts again.
	// This is the newest one that says more than a cent. Seven days cover the
	// longest market closure of a normal year.
	dayTime = "(SELECT max(time) FROM account_snapshots WHERE source = '$account' AND abs(day_gain_loss) >= 0.01" +
		" AND time > now() - INTERVAL '7 days' AND time <= now())"

	dayNote = "The last trading day's result until the next one starts; the Day P&L tile at the top names the day."

	// dollars writes the whole amount, $2,881.50 and not $2.88K.
	dollars = "currency:financial:$"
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
		Unit(dollars).
		Decimals(2).
		Thresholds(steps).
		ColorMode(common.BigValueColorModeBackground).
		GraphMode(common.BigValueGraphModeNone).
		ReduceOptions(common.NewReduceDataOptionsBuilder().Calcs([]string{"lastNotNull"}))
}

func accountValue(y int) *stat.PanelBuilder {
	return tile(101, "Account Value", "SELECT total_value"+fromLatestAccount, 0, y, 5, single("blue"))
}

// dayPnL names the trading day above the amount. A day's last snapshots are
// taken after midnight, up to the reset, so the date is that of 4 hours before.
func dayPnL(y int) *stat.PanelBuilder {
	return tile(102, "Day P&L", "SELECT to_char(time AT TIME ZONE 'America/New_York' - INTERVAL '4 hours', 'Dy Mon DD') AS day,"+
		" day_gain_loss FROM account_snapshots WHERE source = '$account' AND time = "+dayTime, 5, y, 5, redGreen()).
		Description("The last trading day's result, until the next one starts.").
		TextMode(common.BigValueTextModeValueAndName).
		ReduceOptions(everyRow())
}

func buyingPower(y int) *stat.PanelBuilder {
	return tile(103, "Buying Power", "SELECT buying_power"+fromLatestAccount, 10, y, 5, single("purple"))
}

func unrealizedPnL(y int) *stat.PanelBuilder {
	return tile(104, "Unrealized P&L", unrealizedTotal, 15, y, 5, redGreen()).Description(optionNote)
}

// snapshotAge turns red when the values beside it are old. The longest gap
// between two snapshots in the two weeks to 2026-12-19 was 75 minutes.
func snapshotAge(y int) *stat.PanelBuilder {
	hour, twoHours := 3600.0, 7200.0
	steps := thresholds.Build([]thresholds.Step{
		{Color: "green", Value: nil}, {Color: "orange", Value: &hour}, {Color: "red", Value: &twoHours}})
	return tile(105, "Snapshot Age", "SELECT extract(epoch FROM now() - max(time))::float8 AS age FROM account_snapshots"+
		" WHERE source = '$account' AND time > now() - INTERVAL '7 days' AND time <= now()", 20, y, 4, steps).
		Description("How old the values on this page are. A snapshot arrives about every 15 minutes; after a day without one the tiles show no data.").
		Unit("s").
		Decimals(0)
}

func valueOverTime(y int) *timeseries.PanelBuilder {
	return timeseries.NewPanelBuilder().
		Id(106).
		Title("Account Value Over Time").
		GridPos(layout.Pos(0, y, 24, 9)).
		Datasource(datasources.SchwabAccount()).
		WithTarget(sql.TimeSeries("A", "SELECT time, total_value AS \"Account Value\" FROM account_snapshots"+
			" WHERE $__timeFilter(time) AND source = '$account' ORDER BY time")).
		Unit(dollars).
		LineWidth(2).
		FillOpacity(10).
		ShowPoints(common.VisibilityModeNever)
}

// redGreenText colours a table cell's text: red below zero, green from zero up.
func redGreenText() []dashboard.DynamicConfigValue {
	return []dashboard.DynamicConfigValue{
		{Id: "thresholds", Value: map[string]any{
			"mode": "absolute",
			"steps": []map[string]any{
				{"color": "red", "value": nil},
				{"color": "green", "value": 0},
			},
		}},
		{Id: "custom.cellOptions", Value: map[string]any{"type": "color-text"}},
	}
}

// showChart links a symbol to this page with the price chart on it.
func showChart() []dashboard.DynamicConfigValue {
	return []dashboard.DynamicConfigValue{{Id: "links", Value: []map[string]any{{
		"title": "Show its price chart",
		"url":   "/d/" + dashboardUID + "?${__url_time_range}&${account:queryparam}&var-symbol=${__value.raw:percentencode}",
	}}}}
}

func positions(y int) *table.PanelBuilder {
	return table.NewPanelBuilder().
		Id(201).
		Title("Positions").
		Description("Click a symbol for its price chart. Day P&L: "+dayNote+" "+optionNote).
		GridPos(layout.Pos(0, y, 24, 14)).
		Datasource(datasources.SchwabAccount()).
		WithTarget(sql.Table("A", "SELECT symbol AS \"Symbol\","+
			" long_quantity - short_quantity AS \"Quantity\","+
			" average_price AS \"Avg Cost\", current_price AS \"Price\", market_value AS \"Market Value\","+
			" "+unrealized+" AS \"Unrealized P&L\", day_pl AS \"Day P&L\", day_pct AS \"Day P&L %\""+
			" FROM (SELECT *"+fromLatestPositions+") p"+
			" LEFT JOIN (SELECT symbol, day_gain_loss AS day_pl, day_gain_loss_pct AS day_pct FROM position_snapshots"+
			" WHERE source = '$account' AND time = "+dayTime+") d USING (symbol)"+
			" ORDER BY market_value DESC NULLS LAST")).
		Unit(dollars).
		Decimals(2).
		OverrideByName("Symbol", showChart()).
		OverrideByName("Quantity", []dashboard.DynamicConfigValue{{Id: "unit", Value: "locale"}, {Id: "decimals", Value: 4}}).
		OverrideByName("Unrealized P&L", redGreenText()).
		OverrideByName("Day P&L", redGreenText()).
		OverrideByName("Day P&L %", append(redGreenText(), dashboard.DynamicConfigValue{Id: "unit", Value: "percent"}))
}

// everyRow shows one value per row of a table result, named by its symbol.
// Without a limit Grafana stops at 25 rows, and the last holding is missing.
func everyRow() *common.ReduceDataOptionsBuilder {
	return common.NewReduceDataOptionsBuilder().Values(true).Limit(1000).Calcs([]string{"lastNotNull"})
}

func allocation(y int) *piechart.PanelBuilder {
	return piechart.NewPanelBuilder().
		Id(202).
		Title("Position Allocation").
		GridPos(layout.Pos(0, y, 12, 10)).
		Datasource(datasources.SchwabAccount()).
		WithTarget(sql.Table("A", "SELECT symbol, market_value"+fromLatestPositions+
			" AND market_value > 0 ORDER BY market_value DESC")).
		Unit(dollars).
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
		Description(dayNote).
		GridPos(layout.Pos(12, y, 12, 10)).
		Datasource(datasources.SchwabAccount()).
		WithTarget(sql.Table("A", "SELECT symbol, day_gain_loss FROM position_snapshots WHERE source = '$account' AND time = "+dayTime+
			" AND day_gain_loss IS NOT NULL ORDER BY day_gain_loss DESC")).
		Unit(dollars).
		Decimals(2).
		Thresholds(redGreen()).
		Orientation(common.VizOrientationHorizontal).
		DisplayMode(common.BarGaugeDisplayModeGradient).
		ReduceOptions(everyRow())
}

// recentOrders shows each order's newest state. It ignores the dashboard's time
// range: an order still open, last changed before the range, must not vanish.
func recentOrders(y int) *table.PanelBuilder {
	return table.NewPanelBuilder().
		Id(301).
		Title("Recent Orders").
		Description("The 50 newest orders, each in its latest state, whatever time range is selected. Empty until the feed sees an order.").
		GridPos(layout.Pos(0, y, 24, 8)).
		Datasource(datasources.SchwabAccount()).
		WithTarget(sql.Table("A", "SELECT entered_time AS \"Entered\", symbol AS \"Symbol\", side AS \"Side\","+
			" order_type AS \"Type\", status AS \"Status\", quantity AS \"Qty\", filled_qty AS \"Filled\","+
			" price AS \"Price\", filled_price AS \"Fill Price\", observed_at AS \"Last Change\""+
			" FROM (SELECT DISTINCT ON (order_id) * FROM order_status_history"+
			" WHERE source = '$account' ORDER BY order_id, observed_at DESC) latest"+
			" ORDER BY entered_time DESC NULLS LAST LIMIT 50"))
}

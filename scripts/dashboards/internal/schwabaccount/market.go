package schwabaccount

import (
	"github.com/grafana/grafana-foundation-sdk/go/candlestick"
	"github.com/grafana/grafana-foundation-sdk/go/common"
	"github.com/grafana/grafana-foundation-sdk/go/dashboard"
	"github.com/grafana/grafana-foundation-sdk/go/prometheus"
	"github.com/grafana/grafana-foundation-sdk/go/stat"
	"github.com/grafana/grafana-foundation-sdk/go/table"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/dashboards/internal/common/datasources"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/dashboards/internal/common/layout"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/dashboards/internal/common/sql"
)

const (
	// symbolQuery lists the symbols with a recent daily bar, the largest
	// holding first, so the page opens on it.
	symbolQuery = "SELECT c.symbol FROM (SELECT DISTINCT symbol FROM candles WHERE frequency = '1d' AND time > now() - INTERVAL '14 days') c" +
		" LEFT JOIN (SELECT symbol, sum(market_value) AS held" + fromLatestPositions + " GROUP BY symbol) p USING (symbol)" +
		" ORDER BY p.held DESC NULLS LAST, c.symbol"

	// fineBars is true when a point on the chart is ten minutes or less.
	fineBars = "($__interval_ms <= 600000)"

	// wholeBar is a bar that can be drawn: all four prices, none of them the
	// zero old rows may hold for a missing one, and volume, which a quote bar
	// of closed hours does not have.
	wholeBar = "symbol = '$symbol' AND num_nulls(open, high, low, close) = 0 AND least(open, high, low, close) > 0 AND volume > 0" +
		" AND time >= $__timeFrom()::timestamptz - CASE WHEN " + fineBars + " THEN INTERVAL '5 days' ELSE INTERVAL '45 days' END" +
		" AND time <= $__timeTo()::timestamptz"

	// barsQuery draws one bar per time: Schwab's, or one built from quotes
	// until it arrives. A quote day is built here from the regular session's
	// 5-minute bars, because the stored one also covers the night: over 441
	// bars to 2026-12-18 its open was off by a median of 81 basis points, and
	// this one by 27. A day is drawn at noon UTC, the same date in New York.
	// Of two Schwab bars for one day the later start is the kept one
	// (data-contracts, candles: uniqueness). The averages start before the
	// visible range, so they are whole from its first bar.
	barsQuery = "WITH found AS (" +
		"SELECT time AS bar, time, source = 'quote' AS quoted, open, high, low, close, volume FROM candles" +
		" WHERE " + fineBars + " AND frequency = '5m' AND " + wholeBar +
		" UNION ALL SELECT time_bucket('1 day', time) + INTERVAL '12 hours', time, false, open, high, low, close, volume FROM candles" +
		" WHERE NOT " + fineBars + " AND frequency = '1d' AND source <> 'quote' AND " + wholeBar +
		" UNION ALL SELECT ((time AT TIME ZONE 'America/New_York')::date + TIME '12:00') AT TIME ZONE 'UTC', min(time), true," +
		" first(open, time), max(high), min(low), last(close, time), sum(volume)::bigint FROM candles" +
		" WHERE NOT " + fineBars + " AND frequency = '5m' AND source = 'quote' AND " + regularHours + " AND " + wholeBar + " GROUP BY 1)," +
		" bars AS (SELECT DISTINCT ON (bar) bar, open, high, low, close, volume FROM found ORDER BY bar, quoted, time DESC)," +
		" averaged AS (SELECT *, count(*) OVER w AS n, avg(close) OVER w AS mean, stddev(close) OVER w AS dev FROM bars" +
		" WINDOW w AS (ORDER BY bar ROWS BETWEEN 19 PRECEDING AND CURRENT ROW))" +
		" SELECT bar AS time, open, high, low, close, volume, CASE WHEN n = 20 THEN mean END AS sma20," +
		" CASE WHEN n = 20 THEN mean + 2 * dev END AS bb_upper, CASE WHEN n = 20 THEN mean - 2 * dev END AS bb_lower" +
		" FROM averaged WHERE $__timeFilter(bar) ORDER BY bar"
)

func symbolVar() *dashboard.QueryVariableBuilder {
	query := symbolQuery
	return dashboard.NewQueryVariableBuilder("symbol").
		Label("Symbol").
		Datasource(datasources.SchwabAccount()).
		Query(dashboard.StringOrMap{String: &query}).
		Refresh(dashboard.VariableRefreshOnDashboardLoad)
}

func priceChart(y int) *candlestick.PanelBuilder {
	fixed := func(color string, more ...dashboard.DynamicConfigValue) []dashboard.DynamicConfigValue {
		return append([]dashboard.DynamicConfigValue{
			{Id: "color", Value: map[string]any{"mode": "fixed", "fixedColor": color}}}, more...)
	}
	dash := dashboard.DynamicConfigValue{Id: "custom.lineStyle", Value: map[string]any{"fill": "dash"}}
	return candlestick.NewPanelBuilder().
		Id(401).
		Title("$symbol Price, 20-bar Average and Bollinger Bands").
		Description("Daily bars, or 5-minute bars for a range of about a week or less. Until Schwab's own bars arrive the newest come from quotes: their volume reads low, by about a quarter for a day.").
		GridPos(layout.Pos(0, y, 18, 14)).
		Datasource(datasources.SchwabAccount()).
		WithTarget(sql.Table("A", barsQuery)).
		Unit(dollars).
		Decimals(2).
		Mode(candlestick.VizDisplayModeCandlesVolume).
		CandleStyle(candlestick.CandleStyleCandles).
		ColorStrategy(candlestick.ColorStrategyOpenClose).
		IncludeAllFields(true).
		OverrideByName("sma20", fixed("blue", dashboard.DynamicConfigValue{Id: "custom.lineWidth", Value: 2})).
		OverrideByName("bb_upper", fixed("gray", dash)).
		OverrideByName("bb_lower", fixed("gray", dash)).
		OverrideByName("volume", []dashboard.DynamicConfigValue{{Id: "unit", Value: "short"}})
}

func quoteNow(refID, legend, metric string) *prometheus.DataqueryBuilder {
	return prometheus.NewDataqueryBuilder().
		RefId(refID).
		Expr("max(" + metric + `{symbol="$symbol"})`).
		LegendFormat(legend).
		Instant()
}

func quoteDetails(y int) *stat.PanelBuilder {
	return stat.NewPanelBuilder().
		Id(402).
		Title("$symbol Quote").
		Description("Last Fetched is how long ago the feed last got quotes from Schwab, not when the last trade was. It turns orange at 20 minutes.").
		GridPos(layout.Pos(18, y, 6, 14)).
		Datasource(datasources.Victoria()).
		WithTarget(quoteNow("A", "Last", "schwab_quote_price")).
		WithTarget(quoteNow("B", "Change %", "schwab_quote_change_pct")).
		WithTarget(quoteNow("C", "Open", "schwab_quote_open")).
		WithTarget(quoteNow("D", "High", "schwab_quote_high")).
		WithTarget(quoteNow("E", "Low", "schwab_quote_low")).
		WithTarget(quoteNow("F", "Volume", "schwab_quote_volume")).
		WithTarget(quoteNow("G", "52-week High", "schwab_quote_52wk_high")).
		WithTarget(quoteNow("H", "52-week Low", "schwab_quote_52wk_low")).
		WithTarget(prometheus.NewDataqueryBuilder().RefId("I").LegendFormat("Last Fetched").Instant().
			Expr(`time() - max(schwab_feed_last_poll_timestamp{type="quote"})`)).
		Unit(dollars).
		Decimals(2).
		Thresholds(single("text")).
		OverrideByName("Change %", append([]dashboard.DynamicConfigValue{{Id: "unit", Value: "percent"}}, redGreenText()[0])).
		OverrideByName("Volume", []dashboard.DynamicConfigValue{{Id: "unit", Value: "locale"}, {Id: "decimals", Value: 0}}).
		// The gauges keep their last value when a poll fails, so an old price looks like a new one without this.
		// The longest gap between two polls in the two weeks to 2026-12-19 was 15 minutes.
		OverrideByName("Last Fetched", []dashboard.DynamicConfigValue{{Id: "unit", Value: "s"}, {Id: "decimals", Value: 0}, {Id: "thresholds", Value: map[string]any{
			"mode": "absolute", "steps": []map[string]any{{"color": "green", "value": nil}, {"color": "orange", "value": 1200}, {"color": "red", "value": 3600}}}}}).
		Orientation(common.VizOrientationHorizontal).
		TextMode(common.BigValueTextModeValueAndName).
		ColorMode(common.BigValueColorModeValue).
		GraphMode(common.BigValueGraphModeNone).
		ReduceOptions(common.NewReduceDataOptionsBuilder().Calcs([]string{"lastNotNull"}))
}

func marketOverview(y int) *table.PanelBuilder {
	quotes := func(refID, metric string) *prometheus.DataqueryBuilder {
		return prometheus.NewDataqueryBuilder().
			RefId(refID).
			Expr("max by (symbol) (" + metric + ")").
			Format(prometheus.PromQueryFormatTable).
			Instant()
	}
	return table.NewPanelBuilder().
		Id(403).
		Title("Market Overview").
		Description("Every symbol the feed quotes. The quote panel above shows how long ago they were fetched.").
		GridPos(layout.Pos(0, y, 24, 10)).
		Datasource(datasources.Victoria()).
		WithTarget(quotes("price", "schwab_quote_price")).
		WithTarget(quotes("changePct", "schwab_quote_change_pct")).
		WithTarget(quotes("volume", "schwab_quote_volume")).
		WithTarget(quotes("high52", "schwab_quote_52wk_high")).
		WithTarget(quotes("low52", "schwab_quote_52wk_low")).
		WithTransformation(dashboard.DataTransformerConfig{Id: "merge", Options: map[string]any{}}).
		WithTransformation(dashboard.DataTransformerConfig{Id: "organize", Options: map[string]any{
			"excludeByName": map[string]any{"Time": true},
			"indexByName": map[string]any{"symbol": 0, "Value #price": 1, "Value #changePct": 2, "Value #volume": 3,
				"Value #high52": 4, "Value #low52": 5},
			"renameByName": map[string]any{"symbol": "Symbol", "Value #price": "Price", "Value #changePct": "Change %",
				"Value #volume": "Volume", "Value #high52": "52-week High", "Value #low52": "52-week Low"},
		}}).
		Unit(dollars).
		Decimals(2).
		OverrideByName("Symbol", showChart()).
		OverrideByName("Change %", append(redGreenText(), dashboard.DynamicConfigValue{Id: "unit", Value: "percent"})).
		OverrideByName("Volume", []dashboard.DynamicConfigValue{{Id: "unit", Value: "locale"}, {Id: "decimals", Value: 0}})
}

func topMovers(y int) *table.PanelBuilder {
	return table.NewPanelBuilder().
		Id(404).
		Title("Top Movers").
		Description("The 50 newest rows of Schwab's movers lists in the selected time range.").
		GridPos(layout.Pos(0, y, 24, 8)).
		Datasource(datasources.SchwabAccount()).
		WithTarget(sql.Table("A", "SELECT time AS \"Time\", index_symbol AS \"Index\", symbol AS \"Symbol\", description AS \"Description\","+
			" direction AS \"Direction\", change AS \"Change\", change_pct AS \"Change %\", volume AS \"Volume\""+
			" FROM movers WHERE $__timeFilter(time) ORDER BY time DESC, abs(change_pct) DESC LIMIT 50")).
		OverrideByName("Change", append(redGreenText(), dashboard.DynamicConfigValue{Id: "unit", Value: dollars},
			dashboard.DynamicConfigValue{Id: "decimals", Value: 2})).
		OverrideByName("Change %", append(redGreenText(), dashboard.DynamicConfigValue{Id: "unit", Value: "percent"},
			dashboard.DynamicConfigValue{Id: "decimals", Value: 2})).
		OverrideByName("Volume", []dashboard.DynamicConfigValue{{Id: "unit", Value: "locale"}, {Id: "decimals", Value: 0}})
}

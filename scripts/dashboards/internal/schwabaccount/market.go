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
	fineBars = "$__interval_ms <= 600000"

	// barsQuery draws one bar per time. The table holds two series, Schwab's
	// bars and those built from quotes; Schwab's wins, and a quote bar fills
	// in until it arrives. Quote bars without volume are closed hours. A day's
	// two bars start at different hours, so days are matched by date and drawn
	// at noon UTC, which is the same date in New York. Of two Schwab bars for
	// one day the later start is the kept one (data-contracts, candles:
	// uniqueness). The averages start before the visible range, so they are
	// whole from its first bar, and need 20 bars with a close.
	barsQuery = "WITH bars AS (SELECT DISTINCT ON (bar) CASE WHEN frequency = '1d' THEN time_bucket('1 day', time) + INTERVAL '12 hours' ELSE time END AS bar," +
		" open, high, low, close, volume FROM candles" +
		" WHERE symbol = '$symbol' AND frequency = CASE WHEN " + fineBars + " THEN '5m' ELSE '1d' END AND volume > 0 AND close IS NOT NULL" +
		" AND time >= $__timeFrom()::timestamptz - CASE WHEN " + fineBars + " THEN INTERVAL '5 days' ELSE INTERVAL '45 days' END" +
		" AND time <= $__timeTo()::timestamptz ORDER BY bar, (source = 'quote'), time DESC)," +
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
		Description("Daily bars, or 5-minute bars for a range of about a week or less. The newest bars come from quotes until Schwab's own arrive.").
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
		Unit(dollars).
		Decimals(2).
		Thresholds(single("text")).
		OverrideByName("Change %", append([]dashboard.DynamicConfigValue{{Id: "unit", Value: "percent"}}, redGreenText()[0])).
		OverrideByName("Volume", []dashboard.DynamicConfigValue{{Id: "unit", Value: "locale"}, {Id: "decimals", Value: 0}}).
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
		Description("Every symbol the feed quotes.").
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

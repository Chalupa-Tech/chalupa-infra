// Package monthlyranking composes the page the monthly message links to: why
// each model placed its picks where it did and how stocks as volatile turned
// out, a month's whole ranking per model, every model's record against the
// S&P 500 fund, and the forward log's newest hash. It is served only in the
// tenant's private Grafana organization
// (docs/runbooks/grafana-private-organization.md) and reads the forward log's
// page views (migrations 052 and 068) and the table of that history (067),
// nothing of the account and nothing of the operator's own picks.
//
// The page follows the message's wording rules: it says what was recorded and
// never tells anyone to trade.
package monthlyranking

import (
	"bytes"
	"encoding/json"
	"fmt"
	"maps"
	"slices"

	"github.com/grafana/grafana-foundation-sdk/go/dashboard"
	"github.com/grafana/grafana-foundation-sdk/go/table"
	"github.com/grafana/grafana-foundation-sdk/go/text"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/dashboards/internal/common/datasources"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/dashboards/internal/common/layout"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/dashboards/internal/common/normalize"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/dashboards/internal/common/sql"
)

const (
	dashboardTitle = "Monthly Ranking"
	// dashboardUID and the variable's name are in go-notify's link
	// (NOTIFY_MONTHLY_PAGE_URL): change them together.
	dashboardUID = "monthly-ranking"

	// periodQuery lists the recorded months and always the current one, so
	// the page opens on the newest of them and says so when it has nothing.
	periodQuery = "SELECT to_char(now() AT TIME ZONE 'America/New_York', 'YYYY-MM') AS period" +
		" UNION SELECT period FROM forward_log_models_v ORDER BY period DESC"

	intro = "Rankings recorded before the month's first open. **Untested** until a model's stage says otherwise. The app places no orders.\n\n" +
		"Evidence so far: about 1 chance in 10 to 1 in 5 that a model like this beats the index after tax (a judgement); " +
		"the AI-run funds on record trailed or matched the index."

	// modelsQuery has a row for a book with nothing recorded.
	modelsQuery = "SELECT b.title AS \"Book\", coalesce(m.name, 'no ranking recorded for this month') AS \"Model\", m.stage AS \"Stage\"," +
		" m.counted AS \"Counted trial\", m.picks AS \"Picks\", m.ranked AS \"Ranked\"," +
		" CASE WHEN NOT m.names_shown THEN 'withheld by the data''s licence' END AS \"Names\"," +
		" m.recorded_at AS \"Recorded\", m.model_id AS \"Model id\"" +
		" FROM (VALUES (1, 'contribution', 'New money'), (2, 'roth_monthly', 'Roth')) AS b(sort, book, title)" +
		" LEFT JOIN forward_log_models_v m ON m.book = b.book AND m.period = '$period' ORDER BY b.sort, m.number"

	// recordQuery reads the record once: it works out every score each time.
	// A model is named as in its newest month. A horizon with a close missing
	// has no figure and is named under Gap. A model replaced by another of its
	// kind can share its name: the newest month and the id tell them apart.
	recordQuery = "SELECT CASE r.book WHEN 'contribution' THEN 'New money' WHEN 'roth_monthly' THEN 'Roth' ELSE 'Fund' END AS \"Book\"," +
		" coalesce(m.name, r.label) AS \"Model or fund\", r.stage AS \"Stage\"," +
		" max(r.points) FILTER (WHERE r.horizon_months = 1) AS \"1m\"," +
		" max(r.points) FILTER (WHERE r.horizon_months = 3) AS \"3m\"," +
		" max(r.points) FILTER (WHERE r.horizon_months = 6) AS \"6m\"," +
		" max(r.points) FILTER (WHERE r.horizon_months = 12) AS \"12m\"," +
		" max(r.points) FILTER (WHERE r.horizon_months = 24) AS \"24m\"," +
		" max(r.points) FILTER (WHERE r.horizon_months = 36) AS \"36m\"," +
		" string_agg(r.horizon_months || 'm', ', ' ORDER BY r.horizon_months) FILTER (WHERE r.status = 'incomplete') AS \"Gap\"," +
		" string_agg(r.horizon_months || 'm: ' || r.entries, ', ' ORDER BY r.horizon_months) FILTER (WHERE r.entries > 0) AS \"Months counted\"," +
		" max(r.note) AS \"Note\", m.period AS \"Newest month\", m.model_id AS \"Model id\"" +
		" FROM forward_log_record_v r" +
		" LEFT JOIN (SELECT DISTINCT ON (book, model_id) book, model_id, name, period FROM forward_log_models_v ORDER BY book, model_id, period DESC) m" +
		" ON m.book = r.book AND m.model_id = r.label" +
		" GROUP BY r.book, r.label, r.stage, m.name, m.period, m.model_id" +
		" ORDER BY array_position(ARRAY['contribution', 'roth_monthly', 'comparator'], r.book), 2"

	// whyText stands above the picks. Its first line and the line on the history
	// were agreed with the operator (data-estate phase 3zza): change neither alone.
	whyText = "**Why the model placed it here.** These are patterns it learned from past prices and trading, not causes. " +
		"It is not a forecast, and the model does not read news.\n\n" +
		"**How stocks this volatile turned out from 1998 to 2019.** It is history of the group, not a forecast for this stock.\n\n" +
		"*Counted for it* raised the stock's score and *Counted against it* lowered it. The same words can stand in either: " +
		"a model may have learned that a weak last month counts for a stock. The past year leaves out the latest month.\n\n" +
		"In the industry's words: the past year is momentum (relative strength), the 12-month high is the 52-week high, last month is short-term reversal, " +
		"how much a stock swung is volatility, and how easy it is to trade and how much is traded are liquidity."

	headQuery = "SELECT entries AS \"Entries\", newest AS \"Newest\", coalesce(head, 'no entries yet') AS \"Log head\" FROM forward_log_head_v"
)

func periodVar() *dashboard.QueryVariableBuilder {
	query := periodQuery
	return dashboard.NewQueryVariableBuilder("period").
		Label("Month").
		Datasource(datasources.SchwabAccount()).
		Query(dashboard.StringOrMap{String: &query}).
		Refresh(dashboard.VariableRefreshOnDashboardLoad)
}

func grid(id uint32, title, query string, y, h int) *table.PanelBuilder {
	return table.NewPanelBuilder().
		Id(id).
		Title(title).
		GridPos(layout.Pos(0, y, layout.GridWidth, h)).
		Datasource(datasources.SchwabAccount()).
		WithTarget(sql.Table("A", query)).
		Inspect(true) // a cell opens to its whole text, however long
}

// wide gives each named column its own width and wraps its text: a table shares
// its width equally among the others, which cut "no ranking recorded for this
// month".
func wide(p *table.PanelBuilder, columns map[string]int) *table.PanelBuilder {
	for _, column := range slices.Sorted(maps.Keys(columns)) {
		p = p.OverrideByName(column, []dashboard.DynamicConfigValue{
			{Id: "custom.width", Value: columns[column]},
			{Id: "custom.cellOptions", Value: map[string]any{"type": "auto", "wrapText": true}},
		})
	}
	return p
}

// ranking puts the models of one book side by side: a row per place, a column
// per model, the symbol in the cell. The model's number keeps two models of
// one kind and horizon apart.
func ranking(id uint32, title, book string, y int) *table.PanelBuilder {
	return grid(id, title, "SELECT rank AS \"Place\", name, symbol FROM forward_log_ranking_v"+
		" WHERE period = '$period' AND book = '"+book+"' ORDER BY rank, number", y, 16).
		Description("Every name each model ranked, best first. The filter in a column's heading finds a symbol.").
		WithTransformation(dashboard.DataTransformerConfig{Id: "groupingToMatrix", Options: map[string]any{
			"rowField": "Place", "columnField": "name", "valueField": "symbol", "emptyValue": "empty",
		}}).
		OverrideByName("Place\\name", []dashboard.DynamicConfigValue{{Id: "displayName", Value: "Place"}, {Id: "custom.width", Value: 80}}).
		OverrideByRegexp("/^\\d+: /", []dashboard.DynamicConfigValue{{Id: "custom.wrapHeaderText", Value: true}, {Id: "custom.minWidth", Value: 180}}).
		Filterable(true).
		// A model that ranked fewer names than another has blank places at the
		// end; "Recorded for" above says when a month has no ranking.
		NoValue("")
}

// outcomes are the columns of the history, the same for each holding period.
var outcomes = []struct{ column, title string }{
	{"doubled", "doubled"}, {"lost_half", "lost half"}, {"middle", "middle"}, {"average", "average"},
}

// newestHistory is the result the page shows, the one made last: the rig adds
// a new count beside the old one.
const newestHistory = "(SELECT source FROM volatility_fifth_outcomes ORDER BY made_at DESC, source DESC LIMIT 1)"

// picks says of each name a model would hold why it is there, what fifth of
// volatility it is in, and how that fifth turned out in the past. What counted
// for it and against it are columns of their own.
func picks(id uint32, title, book string, y int) *table.PanelBuilder {
	query := "SELECT p.name AS \"Model\", p.rank AS \"Place\", p.symbol AS \"Symbol\", p.counted_for AS \"Counted for it\"," +
		" p.counted_against AS \"Counted against it\"," +
		" CASE p.fifth WHEN 1 THEN '1, calmest' WHEN 5 THEN '5, most volatile' ELSE p.fifth::text END AS \"Volatility fifth\""
	for _, months := range []string{"12", "36"} {
		for _, o := range outcomes {
			query += ", h" + months + "." + o.column + " AS \"" + months + "m: " + o.title + "\""
		}
	}
	query += ", p.note AS \"Note\" FROM forward_log_picks_v p" +
		" LEFT JOIN volatility_fifth_outcomes h12 ON h12.fifth = p.fifth AND h12.months = 12 AND h12.source = " + newestHistory +
		" LEFT JOIN volatility_fifth_outcomes h36 ON h36.fifth = p.fifth AND h36.months = 36 AND h36.source = " + newestHistory +
		" WHERE p.period = '$period' AND p.book = '" + book + "' ORDER BY p.number, p.rank"
	return wide(grid(id, title, query, y, 16), map[string]int{
		"Model": 150, "Counted for it": 300, "Counted against it": 200, "Volatility fifth": 100, "Note": 200,
	}).
		Description("The names each model would hold, best first; Place is the place in its whole ranking, so names it would not hold leave gaps. The filter in a column's heading picks one model or symbol. "+
			"The 12m and 36m columns are of every stock in the same fifth of volatility, held 12 or 36 months, and never of this stock alone: "+
			"the share that doubled or more, the share that lost half or more, the return of the middle stocks, and the average, which a few large gains pull up. "+
			"A stock that stopped trading counts at its last price when it was taken over or was a closed fund, and with an assumed loss otherwise.").
		OverrideByName("Place", []dashboard.DynamicConfigValue{{Id: "custom.width", Value: 60}}).
		OverrideByName("Symbol", []dashboard.DynamicConfigValue{{Id: "custom.width", Value: 80}}).
		OverrideByRegexp("/^\\d+m: /", []dashboard.DynamicConfigValue{
			{Id: "unit", Value: "percentunit"}, {Id: "decimals", Value: 0}, {Id: "custom.width", Value: 75}, {Id: "custom.wrapHeaderText", Value: true},
		}).
		Filterable(true).
		NoValue("")
}

func record(y int) *table.PanelBuilder {
	p := grid(301, "Record, after tax, against the same dollars in the S&P 500 fund (points)", recordQuery, y, 12).
		Description("Each figure averages the recorded months that have reached that age, whatever month is selected; Months counted says how many. " +
			"Gap names the ages at which a close, or what a stopped pick paid out, is missing. " +
			"Every line, a Roth model's included, is taxed as in a taxable account: 28.4% of a gain under 12 months, 19.4% from 12 months on.").
		Decimals(1).
		NoValue("")
	return wide(p, map[string]int{"Model or fund": 200, "Months counted": 260, "Model id": 290})
}

func compose() (dashboard.Dashboard, error) {
	return dashboard.NewDashboardBuilder(dashboardTitle).
		Uid(dashboardUID).
		Description("The month's recorded rankings and the record so far. Private to this organization.").
		Tags([]string{"forward-log"}).
		Timepicker(dashboard.NewTimePickerBuilder().Hidden(true)).
		WithVariable(periodVar()).
		WithPanel(text.NewPanelBuilder().
			Id(1).
			Title("").
			GridPos(layout.Pos(0, 0, layout.GridWidth, 4)).
			Mode(text.TextModeMarkdown).
			Content(intro)).
		WithPanel(wide(grid(101, "Recorded for $period", modelsQuery, 4, 9), map[string]int{"Model": 300, "Names": 260, "Model id": 290})).
		WithPanel(text.NewPanelBuilder().
			Id(2).
			Title("").
			GridPos(layout.Pos(0, 13, layout.GridWidth, 7)).
			Mode(text.TextModeMarkdown).
			Content(whyText)).
		WithPanel(picks(151, "New money: the picks and why, $period", "contribution", 20)).
		WithPanel(picks(152, "Roth: the picks and why, $period", "roth_monthly", 36)).
		WithPanel(ranking(201, "New money: whole ranking, $period", "contribution", 52)).
		WithPanel(ranking(202, "Roth: whole ranking, $period", "roth_monthly", 68)).
		WithPanel(record(84)).
		WithPanel(grid(401, "Forward log", headQuery, 96, 4).
			Description("The monthly message shows the first 12 digits of the log head as it was when sent.")).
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

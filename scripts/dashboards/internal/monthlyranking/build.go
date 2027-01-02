// Package monthlyranking composes the page the monthly message links to. First
// whether the models can be trusted yet: how earlier picks did against holding
// the whole list. Then the month's picks, each with why it is there, a risk
// note, and what the models look at. Everything else is under Details. The
// operator accepted this order and these words (data-estate phase 3zza).
//
// It is served only in the tenant's private Grafana organization
// (docs/runbooks/grafana-private-organization.md) and reads the forward log's
// page views (migrations 052, 068 and 073), the check of the picks' data (082)
// and a month's simple list (083), nothing of the account and nothing of the
// operator's own picks.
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
		" UNION SELECT period FROM forward_log_models_v UNION SELECT period FROM simple_list_v ORDER BY period DESC"

	// answerQuery is the top line, and moreQuery the sentence under it: where
	// the final test stands (migration 073), from the day of its opening on. They
	// change by the rule in ruleText alone (operator, 2026-12-30 and 2026-12-31).
	answerQuery = "SELECT CASE t.state" +
		" WHEN 'missed' THEN CASE t.looks WHEN 1 THEN 'The model did not pass the final test when it was opened on ' || " + openedOn +
		" ELSE 'The model has not passed the final test, last looked at on ' || " + lookedOn + " END || '. This page is not a reason to buy.'" +
		" WHEN 'passed' THEN 'Not known yet, but the model passed the final test on ' || " + lookedOn + " || '. This page is not yet a reason to buy.'" +
		" WHEN 'yes' THEN 'Yes, so far. The model passed the final test on ' || " + lookedOn + " || ', and its live picks do as the test predicts.'" +
		" WHEN 'no' THEN 'No. The model did not pass the final test at any of its six looks.'" +
		" ELSE 'Not known yet. This page is not yet a reason to buy.' END AS answer FROM forward_log_final_test_v t"

	moreQuery = "SELECT CASE t.state" +
		" WHEN 'missed' THEN 'This is not the last word: the same test is looked at once a year for five years, and only the last look is final. Looks taken: ' || t.looks || ' of 6.'" +
		" WHEN 'passed' THEN 'Still missing: 12 months of live picks in the range the test predicts.'" +
		" WHEN 'yes' THEN 'Yes is about the model: real money stays a decision of its own.'" +
		" WHEN 'no' THEN 'The last look was on ' || " + lookedOn + " || '.'" +
		" ELSE 'The final test, on years no model has seen, has not been opened yet.' END AS more FROM forward_log_final_test_v t"

	// chanceQuery is the line under the first table, and chanceMoreQuery the whole of it: the operator's words
	// (2026-12-31, data-estate phase 14), with the figures of the database. Change neither alone.
	chanceQuery = "SELECT coalesce((SELECT '**How far chance alone can go:** from ' || " + chanceSpan + " || ', before trading costs, ' || " +
		"round(100 * c.ahead_year) || ' of 100 lists of ' || c.stocks || ' stocks picked by chance from our list did better than the whole list over a year, " +
		"and the best tenth were ahead by about ' || " + chanceYear + " || ' points or more. " +
		"So one good or bad year says little about skill. This is no test of our picks.' FROM forward_log_chance_v c), '') AS chance"

	chanceMoreQuery = "SELECT t.said AS \"In full\" FROM forward_log_chance_v c, LATERAL (VALUES" +
		" (1, 'How far chance alone can go. From ' || " + chanceSpan + " || ', before trading costs, ' || round(100 * c.ahead_month) || ' of 100 lists of ' || c.stocks || " +
		"' stocks picked by chance from our list of each month did better than that whole list over a month. The best tenth were ahead by about ' || " +
		"trim(to_char(100 * c.tenth_month, 'FM990.0')) || ' points or more. Over a year it was ' || round(100 * c.ahead_year) || ' of 100, and about ' || " + chanceYear + " || ' points.')," +
		" (2, 'The average of 12 monthly lists strays less. Held a month each, the best tenth were ahead by about ' || trim(to_char(100 * c.tenth_12_month, 'FM990.0')) || " +
		"' points or more. Held a year each, it was about ' || trim(to_char(100 * c.tenth_12_year, 'FM990.0')) || ' points when every list had new names, and about ' || " +
		"trim(to_char(100 * c.tenth_12_year_kept, 'FM990.0')) || ' when many names stayed.')," +
		" (3, 'This is no test of our picks: it shows only how far chance went in those years.')) AS t(place, said) ORDER BY t.place"

	chanceSpan = "to_char(to_date(c.first_month, 'YYYY-MM'), 'FMMonth YYYY') || ' to ' || to_char(to_date(c.until_month, 'YYYY-MM'), 'FMMonth YYYY')"
	chanceYear = "trim(to_char(100 * c.tenth_year, 'FM990.0'))"

	openedOn = "to_char(t.opened_on, 'FMMonth FMDD, YYYY')"
	lookedOn = "to_char(t.last_look_on, 'FMMonth FMDD, YYYY')"

	trustText = "# $answer\n\n$more"

	// underText is the line under the first table, and tableText what it leaves out, under Details.
	underText = "**Past, not live** is worked out afterwards, for years gone by. In most of those months hundreds of stocks tied for a tree model's last places, and the order of the ticker symbols decided which became picks. Before trading costs and tax. The first live month is January 2027.\n\n$chance"

	tableText = "The table asks something simpler, and has no verdict of its own: did the stocks that any of the four models picked, taken together, do better than simply holding every stock on the list, the same amount in each? " +
		"It averages every month that has been held that long, whatever month is selected.\n\n" +
		"**Past, not live** is worked out afterwards: what the table would have shown had the models picked every month of those years, each learning only from the years before. " +
		"In most of those months hundreds of stocks had one and the same score where a tree model's ten picks end. The order of the ticker symbols then decided which of them were picked, and that filled most of the ten places. So its past lines say little about how well it picks ten, and the lines of all models together count those stocks too. " +
		"The two simple models had no such ties. Each model has its own lines in the table \"Each model's picks against the whole list\". " +
		"These lines go once the first live results are a year old, in January 2028. The first live month is January 2027, and a month or two says very little.\n\n" +
		"Before trading costs and tax, on both sides. Picking new stocks each month would cost more to trade than holding the list. " +
		"Live results leave out ordinary dividends and count a stock that stopped trading at its last price, which is too kind when the company failed. " +
		"Past ones include dividends and take an assumed loss for a failure."

	looksText = "Six things, all from the stock's price and trading: how the price did last month; how it did over the past year; how near it is to its 12-month high; " +
		"how much it swung last month; how easy the stock is to trade; and how much of it is traded. " +
		"They do not see profits, debt, news or what insiders do. **Untested** until a model's stage says otherwise."

	ruleText = "**What would change the top line** (approved on December 30 and 31, 2026, before any result)\n\n" +
		"| The top line | When |\n|---|---|\n" +
		"| Not known yet | until the final test is opened; and after it is passed, until at least 12 months of live picks are in the range that test predicts |\n" +
		"| Did not pass the final test | from the very day a look is not passed, while there are looks to come |\n" +
		"| Yes, so far | a look is passed, and at least 12 months of live picks are in the range that test predicts |\n" +
		"| No | the last of the six looks is not passed |\n\n" +
		"The final test is one test of one named model: its return after trading costs, less that of a fund, first on years no model has seen and then on the live months too. " +
		"It is looked at when it is opened and once a year for five years, and how much each look asks for is written down before the opening. " +
		"The table at the top is of all four models and decides nothing. Yes is about the model: real money stays a decision of its own.\n\n" +
		"Evidence before any live result: about 1 chance in 10 to 1 in 5 that a model like this beats the index after tax (a judgement); " +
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

	// whyText stands above the picks. Its first line was agreed with the
	// operator, and so was historyText's (data-estate phase 3zza): change neither alone.
	whyText = "**Why the model placed it here.** These are patterns it learned from past prices and trading, not causes. " +
		"It is not a forecast, and the model does not read news. It sees nothing of the business: not profits, not debt. **Untested.** The app places no orders."

	// unreadText is always in sight (operator, 2027-01-01): an empty list of takeovers may not pass for none.
	unreadText = "**Nobody reads the news headlines of these picks.** Checked says beside each pick how many stored ones hold words that could matter."

	// reasonsText is what the first reasons leave out, under Details.
	reasonsText = "The reasons are those of the model that places the stock highest, of those that pick it and have reasons recorded for it; the tables below have each model's recorded reasons in full. The same words can count for one stock and against another: " +
		"a model may have learned that a weak last month counts for a stock. An empty reason against means that nothing stands out, unless the reason for says that there are no reasons. The past year leaves out the latest month. " +
		"How easy a stock is to trade and how much of it is traded say much the same, so they count here as one; the tables below have each by itself.\n\n" +
		"**Risk** is how much the stock's price swung last month, against the others on the list, in five groups of one size: calmest, calm, average, bumpy, bumpiest."

	historyText = "**How stocks this volatile turned out from 1998 to 2019.** It is history of the group, not a forecast for this stock.\n\n" +
		"This is not why a stock was picked. It says how rough the ride has been for stocks that swing this much."

	// aPick is a name one of the models would hold of new money. The mix is a
	// comparison and picks nothing here (operator, 2026-12-30).
	aPick = "p.book = 'contribution' AND p.model <> 'equal_weight_mix'"

	// leanQuery: what each model's reasons began with most often this month.
	// The view joins a stock's reasons with "; ", the largest first.
	leanQuery = "SELECT DISTINCT ON (number) called AS \"Model\"," +
		" CASE WHEN lead LIKE 'no reasons%' THEN lead ELSE n || ' of its ' || picks || ' mainly because: ' || lead END AS \"What it leaned on\"" +
		" FROM (SELECT p.number, " + called + " AS called, split_part(p.counted_for, '; ', 1) AS lead, count(*) AS n, sum(count(*)) OVER (PARTITION BY p.number) AS picks" +
		" FROM forward_log_picks_v p WHERE p.period = '$period' AND " + aPick +
		" GROUP BY p.number, called, lead) leads ORDER BY number, n DESC, lead"

	// lastMonth has one row: the symbols picked the month before, or NULL when
	// that month has no picks, or those of fewer models than this one.
	lastMonth = "(SELECT CASE WHEN count(DISTINCT p.number) >= (SELECT count(DISTINCT p.number) FROM forward_log_picks_v p WHERE p.period = '$period' AND " + aPick + ")" +
		" THEN array_agg(p.symbol) END AS symbols FROM forward_log_picks_v p" +
		" WHERE p.period = to_char(to_date('$period', 'YYYY-MM') - INTERVAL '1 month', 'YYYY-MM') AND " + aPick + ") b"

	// lateQuery says when the month's reasons were written after its ranking
	// was closed, or nothing.
	lateQuery = "SELECT coalesce(CASE WHEN bool_and(p.reasons_later IS NOT NULL) FILTER (WHERE p.counted_for NOT LIKE 'no reasons%')" +
		" THEN '**This month''s reasons were added later,**' ELSE '**Some of this month''s reasons were added later,**' END ||" +
		" CASE count(DISTINCT p.reasons_later) WHEN 1 THEN ' on ' ELSE ' the last of them on ' END || to_char(max(p.reasons_later), 'FMMonth FMDD, YYYY') || ', from the prices the ranking was made with. The picks did not change.', '')" +
		" FROM forward_log_picks_v p WHERE p.period = '$period' AND " + aPick

	// aloneQuery is the closed row's title: how many stocks one model alone picks.
	aloneQuery = "SELECT count(*) || CASE count(*) WHEN 1 THEN ' stock' ELSE ' stocks' END FROM (SELECT p.symbol FROM forward_log_picks_v p" +
		" WHERE p.period = '$period' AND " + aPick + " GROUP BY p.symbol HAVING count(*) = 1) alone"

	// simpleText stands above the simple list, and simpleQuery says of the month's
	// when it was made, or nothing where there is none (migration 083): the table
	// says that, since it is read when the section is opened and this before.
	simpleText = "**Not trained, not tested.** A simple list puts companies from the 1,000 largest in order by three fixed ideas that count the same: profitable, cheap for what the company owns and earns, and few new shares. " +
		"No model is trained for it, and nothing here says how such lists did. It is not part of the picks above. Its companies are not checked as the picks are: one of them can be in the middle of being taken over.\n\n$simple"

	simpleQuery = "SELECT coalesce((SELECT 'Made on ' || to_char(s.made_at AT TIME ZONE 'America/New_York', 'FMMonth FMDD, YYYY') ||" +
		" CASE WHEN s.before_trading THEN ', before the month''s first trading' WHEN NOT s.before_trading THEN ', after trading in the month had begun' ELSE '' END ||" +
		" ', from prices up to ' || to_char(s.ranked_on, 'FMMonth FMDD, YYYY') || '. It came after the permanent record''s own deadline, so it is not in that record.'" +
		" FROM simple_list_v s WHERE s.period = '$period' ORDER BY s.place LIMIT 1), '') AS simple"

	// riskQuery: three years. The fifths are of one size,
	// so their plain average is that of all stocks.
	riskQuery = "SELECT CASE h.fifth WHEN 1 THEN 'Among the calmest' WHEN 2 THEN 'Calmer than most' WHEN 3 THEN 'About average'" +
		" WHEN 4 THEN 'Bumpier than most' WHEN 5 THEN 'Among the bumpiest' ELSE 'All stocks' END AS \"Group\"," +
		" avg(h.doubled) AS \"Doubled or more\", avg(h.lost_half) AS \"Lost half or more\"" +
		" FROM volatility_fifth_history_v h WHERE h.months = 36" +
		" GROUP BY ROLLUP (h.fifth) HAVING count(*) > 0 ORDER BY h.fifth"

	headQuery = "SELECT entries AS \"Entries\", newest AS \"Newest\", coalesce(head, 'no entries yet') AS \"Log head\" FROM forward_log_head_v"
)

// called is a model as the page calls it, from its kind and how far it looks.
const called = "CASE p.model WHEN 'elastic_net' THEN 'Simple model' WHEN 'lightgbm' THEN 'Tree model' ELSE replace(p.model, '_', ' ') END" +
	" || CASE p.horizon_months WHEN 12 THEN ', 1 year ahead' WHEN 1 THEN ', 1 month ahead' ELSE ', ' || p.horizon_months || ' months ahead' END"

// againstQuery is how the picks did against the whole list: all the models
// together, or a row for each model as well. A live line counts stocks and a
// past one has shares of them (migration 073).
func againstQuery(each bool) string {
	first, only := "", " WHERE p.model = 'all'"
	if each {
		first, only = called+" AS \"Model\", ", " WHERE p.model <> 'all'"
	}
	return "SELECT " + first + "CASE p.part WHEN 'past' THEN 'Past, not live: ' || left(p.first_month, 4) || ' to ' || left(to_char(to_date(p.last_month, 'YYYY-MM') + make_interval(months => p.months_held), 'YYYY-MM'), 4) ELSE 'Live' END AS \"Results\"," +
		" CASE p.months_held WHEN 1 THEN '1 month' WHEN 3 THEN '3 months' WHEN 12 THEN '1 year' ELSE '3 years' END || ' later' AS \"Time since the pick\"," +
		" p.picks_return AS \"Our picks\", p.list_return AS \"The whole list\", p.points AS \"Difference, points\", p.months_behind AS \"Months behind it\"," +
		" CASE WHEN p.part = 'live' THEN CASE WHEN p.months_behind > 0 THEN p.picks_stopped || ' of ' || p.picks || ' picks; ' || p.listed_stopped || ' of ' || p.listed || ' on the list' END" +
		" WHEN p.picks_stopped IS NOT NULL OR p.listed_stopped IS NOT NULL THEN 'at least ' || concat_ws('; ', " + share("p.picks_stopped") + " || ' of the picks', " + share("p.listed_stopped") + " || ' of the list') END AS \"Stopped trading\"," +
		" CASE WHEN p.part = 'live' THEN CASE WHEN p.picks_stopped > 0 THEN 'taken over: ' || p.picks_taken_over || ', failed: ' || p.picks_failed || ', not known: ' || (p.picks_stopped - p.picks_taken_over - p.picks_failed) END" +
		" WHEN p.picks_taken_over IS NOT NULL THEN 'taken over: ' || " + atLeast("p.picks_taken_over") + " || ', failed: ' || " + atLeast("p.picks_failed") +
		" WHEN p.picks_stopped IS NOT NULL THEN 'too few to say' END AS \"How those picks ended\"" +
		" FROM forward_log_page_against_list_v p" + only + " ORDER BY p.horizon_months DESC, p.model, p.part DESC, p.months_held"
}

// eachPickQuery has one row a stock: those that two models or more pick, or
// those of one alone (operator, 2026-12-31). Last month is the calendar's:
// with no pick recorded for it there is nothing to compare with.
func eachPickQuery(only string) string {
	return "SELECT t.symbol AS \"Stock\", coalesce(t.company, '') AS \"Company\", t.n || ' of ' || t.models AS \"Models\", split_part(t.counted_for, '; ', 1) AS \"Main reason for it\"," +
		" coalesce(t.counted_against, '') AS \"Main reason against it\"," +
		" CASE t.fifth WHEN 1 THEN 'calmest' WHEN 2 THEN 'calm' WHEN 3 THEN 'average' WHEN 4 THEN 'bumpy' WHEN 5 THEN 'bumpiest' ELSE '' END AS \"Risk\"," +
		" CASE WHEN b.symbols IS NULL THEN '' WHEN t.symbol = ANY (b.symbols) THEN '' ELSE 'new' END AS \"New this month\"," +
		" " + checkedWords + " AS \"Checked\"" +
		" FROM (SELECT DISTINCT ON (p.symbol) p.symbol, p.company, p.counted_for, p.counted_against, p.fifth, p.rank," +
		" count(*) OVER (PARTITION BY p.symbol) AS n, (SELECT count(DISTINCT p.number) FROM forward_log_picks_v p WHERE p.period = '$period' AND " + aPick + ") AS models" +
		" FROM forward_log_picks_v p WHERE p.period = '$period' AND " + aPick +
		" ORDER BY p.symbol, p.counted_for LIKE 'no reasons%', p.rank, p.number) t" +
		" CROSS JOIN " + lastMonth +
		" LEFT JOIN pick_checks_v k ON k.period = '$period' AND k.symbol = t.symbol" +
		" WHERE t.n " + only + " ORDER BY t.n DESC, t.rank, t.symbol"
}

// eachPick is a table of eachPickQuery.
func eachPick(id uint32, only, none string, y, h int) *table.PanelBuilder {
	return wide(noRows(grid(id, "", eachPickQuery(only), y, h), none).
		Filterable(true), map[string]int{"Stock": 80, "Company": 300, "Models": 80, "Main reason for it": 380, "Main reason against it": 380, "Risk": 90, "New this month": 120, "Checked": 420})
}

// checkedWords is what the check of a pick's data says (migration 082): it is
// about the data behind the pick and never about the pick. A month that was not
// checked, and a stock that its check left out, have no row.
//
// It says of which day it is: news since then is in no check.
const checkedWords = "CASE WHEN k.symbol IS NULL THEN 'No check on record' ELSE concat_ws('. '," +
	" CASE WHEN NOT k.checked THEN 'Not fully checked' WHEN k.found IS NULL THEN 'Checked, nothing found' ELSE 'Checked' END" +
	" || ' (as of ' || to_char(k.checked_at AT TIME ZONE 'America/New_York', 'FMMonth FMDD') || ')'," +
	" 'Found: ' || k.found, 'Still open: ' || k.still_open) END"

// takenOverQuery: the month's picks that have agreed to a takeover, by the
// reader of their headlines. They stay in the tables below: no check changes a pick.
const takenOverQuery = "SELECT p.symbol AS \"Stock\", coalesce(max(p.company), '') AS \"Company\", count(DISTINCT p.number) AS \"Models\", max(k.found) AS \"What was found\", to_char(max(k.checked_at) AT TIME ZONE 'America/New_York', 'FMMonth FMDD') AS \"As of\"" +
	" FROM forward_log_picks_v p JOIN pick_checks_v k ON k.period = p.period AND k.symbol = p.symbol AND k.taken_over" +
	" WHERE p.period = '$period' AND " + aPick + " GROUP BY p.symbol ORDER BY p.symbol"

// atLeast is a past share as text. A count too small to tell of is stored as nought.
func atLeast(column string) string {
	return "CASE WHEN " + column + " > 0 THEN 'at least ' || " + share(column) + " ELSE 'too few to say' END"
}

// share is a share of 0 to 1 in whole percent, as text, down: it is said as at least so much.
func share(column string) string {
	return "floor(100 * " + column + ") || '%'"
}

// said is a hidden variable with one text of the database in it, for the
// words at the top. Render keeps it out of the page's address.
func said(name, query string) *dashboard.QueryVariableBuilder {
	return dashboard.NewQueryVariableBuilder(name).
		Datasource(datasources.SchwabAccount()).
		Query(dashboard.StringOrMap{String: &query}).
		Hide(dashboard.VariableHideHideVariable).
		Refresh(dashboard.VariableRefreshOnDashboardLoad)
}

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

// noRows says what a table without a row means. Grafana puts a table's text for
// "no value" into each empty cell too, where a blank is meant: an empty reason
// against a stock said that no stock was picked.
func noRows(p *table.PanelBuilder, says string) *table.PanelBuilder {
	return p.NoValue(says).OverrideByRegexp("/.*/", []dashboard.DynamicConfigValue{{Id: "noValue", Value: ""}})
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

// picks says of each name a model would hold why it is there, what fifth of
// volatility it is in, and how that fifth turned out in the past. What counted
// for it and against it are columns of their own.
func picks(id uint32, title, book string, y int) *table.PanelBuilder {
	query := "SELECT p.name AS \"Model\", p.rank AS \"Place\", p.symbol AS \"Symbol\", p.company AS \"Company\", p.counted_for AS \"Counted for it\"," +
		" p.counted_against AS \"Counted against it\", p.apart AS \"Trading, apart\"," +
		" CASE p.fifth WHEN 1 THEN '1, calmest' WHEN 5 THEN '5, most volatile' ELSE p.fifth::text END AS \"Volatility fifth\""
	for _, months := range []string{"12", "36"} {
		for _, o := range outcomes {
			query += ", h" + months + "." + o.column + " AS \"" + months + "m: " + o.title + "\""
		}
	}
	query += ", p.note AS \"Note\" FROM forward_log_picks_v p" +
		" LEFT JOIN volatility_fifth_history_v h12 ON h12.fifth = p.fifth AND h12.months = 12" +
		" LEFT JOIN volatility_fifth_history_v h36 ON h36.fifth = p.fifth AND h36.months = 36" +
		" WHERE p.period = '$period' AND p.book = '" + book + "' ORDER BY p.number, p.rank"
	return wide(grid(id, title, query, y, 16), map[string]int{
		"Model": 150, "Counted for it": 300, "Company": 200, "Counted against it": 200, "Trading, apart": 240, "Volatility fifth": 100, "Note": 200,
	}).
		Description("The names each model would hold, best first; Place is the place in its whole ranking, so names it would not hold leave gaps. "+
			"Trading, apart: how easy a stock is to trade and how much of it is traded count as one reason, and stand here each by itself. The filter in a column's heading picks one model or symbol. "+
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

func words(id uint32, title, content string, y, h int) *text.PanelBuilder {
	return text.NewPanelBuilder().Id(id).Title(title).GridPos(layout.Pos(0, y, layout.GridWidth, h)).Mode(text.TextModeMarkdown).Content(content)
}

func against(id uint32, title string, each bool, y, h int) *table.PanelBuilder {
	p := grid(id, title, againstQuery(each), y, h).NoValue("not yet")
	for _, column := range []string{"Our picks", "The whole list"} {
		p = p.OverrideByName(column, []dashboard.DynamicConfigValue{{Id: "unit", Value: "percentunit"}, {Id: "decimals", Value: 1}})
	}
	return wide(p.OverrideByName("Difference, points", []dashboard.DynamicConfigValue{{Id: "decimals", Value: 1}}),
		map[string]int{"Results": 210, "Stopped trading": 260, "How those picks ended": 380})
}

func compose() (dashboard.Dashboard, error) {
	return dashboard.NewDashboardBuilder(dashboardTitle).
		Uid(dashboardUID).
		Description("The month's recorded rankings and the record so far. Private to this organization.").
		Tags([]string{"forward-log"}).
		Timepicker(dashboard.NewTimePickerBuilder().Hidden(true)).
		WithVariable(periodVar()).
		WithVariable(said("answer", answerQuery)).
		WithVariable(said("more", moreQuery)).
		WithVariable(said("chance", chanceQuery)).
		WithVariable(said("late", lateQuery)).
		WithVariable(said("alone", aloneQuery)).
		WithVariable(said("simple", simpleQuery)).
		WithPanel(words(1, "Can the models be trusted yet?", trustText, 0, 4)).
		WithPanel(against(111, "Our picks against the whole list", false, 4, 7)).
		WithPanel(words(3, "", underText, 11, 5)).
		WithPanel(words(2, "The picks for $period", whyText+" $late\n\n"+unreadText, 16, 5)).
		WithPanel(wide(noRows(grid(124, "Already being taken over, as far as the headlines have been read", takenOverQuery, 21, 4),
			"The monthly check has none on record, and it does not read headlines itself. A pick below can still be one where Checked says \"No check on record\", or that nobody has read its headlines."), map[string]int{"Stock": 80, "Company": 300, "Models": 80}).
			Description("Picks that a reader of their headlines said have agreed to a takeover, as of the day shown; a deal called off since can still stand here. Such a price mostly stands still near the agreed one. They stay in the tables below: no check changes a pick. " +
				"The monthly check finds the headlines that name the stock and use words of a deal, an exchange notice, a special dividend, a split or a new name, and does not read them: it says beside the pick how many have no reader's answer on record. A headline in other words can be missed.")).
		WithPanel(eachPick(122, "> 1", "No stock was picked by two models or more, or nothing was recorded: Details says which.", 25, 9).
			Description("The stocks that two models or more pick, a row each, the one most models pick first. An empty reason against means that nothing stands out, unless the reason for says that there are no reasons. " +
				"Checked is about the data behind a pick: its prices, who the company is, and its headlines. It says nothing of whether the price will rise.")).
		WithRow(dashboard.NewRowBuilder("Picked by one model alone: $alone").
			Id(901).
			GridPos(layout.Pos(0, 34, layout.GridWidth, 1)).
			Collapsed(true).
			WithPanel(eachPick(123, "= 1", "none", 35, 18))).
		WithRow(dashboard.NewRowBuilder("A simple list: not trained, not tested").
			Id(902).
			GridPos(layout.Pos(0, 35, layout.GridWidth, 1)).
			Collapsed(true).
			WithPanel(words(9, "", simpleText, 36, 5)).
			WithPanel(wide(noRows(grid(125, "", "SELECT s.place AS \"Place\", s.symbol AS \"Stock\", coalesce(s.company, '') AS \"Company\" FROM simple_list_v s WHERE s.period = '$period' ORDER BY s.place", 41, 18),
				"No simple list is shown for this month.").
				Filterable(true), map[string]int{"Place": 80, "Stock": 100, "Company": 500}))).
		WithRow(details(36)).
		Build()
}

// details is closed until it is opened: what the top of the page rests on.
func details(y int) *dashboard.RowBuilder {
	return dashboard.NewRowBuilder("Details").
		Id(900).
		GridPos(layout.Pos(0, y, layout.GridWidth, 1)).
		Collapsed(true).
		WithPanel(words(6, "", ruleText, y+1, 12)).
		WithPanel(words(7, "What the first table counts", tableText, y+13, 9)).
		WithPanel(against(112, "Each model's picks against the whole list", true, y+22, 18)).
		WithPanel(wide(grid(113, "How far chance alone can go", chanceMoreQuery, y+40, 7).NoValue(""), map[string]int{"In full": 1400})).
		WithPanel(words(5, "What the models look at", looksText, y+47, 3)).
		WithPanel(wide(grid(121, "What each model leaned on, $period", leanQuery, y+50, 6), map[string]int{"Model": 260})).
		WithPanel(words(4, "How stocks this bumpy turned out", historyText, y+56, 4)).
		WithPanel(grid(131, "Held for three years, 1998 to 2019", riskQuery, y+60, 8).
			Description("The share of every stock in the group, in every month. A stock that stopped trading counts at its last price when it was taken over or was a closed fund, and with an assumed loss otherwise.").
			Unit("percentunit").
			Decimals(0)).
		WithPanel(words(8, "How to read the reasons", reasonsText, y+68, 5)).
		WithPanel(wide(grid(101, "Recorded for $period", modelsQuery, y+73, 9), map[string]int{"Model": 300, "Names": 260, "Model id": 290})).
		WithPanel(picks(151, "New money: every model's picks and all their reasons, $period", "contribution", y+82)).
		WithPanel(picks(152, "Roth: the picks and why, $period", "roth_monthly", y+98)).
		WithPanel(ranking(201, "New money: whole ranking, $period", "contribution", y+114)).
		WithPanel(ranking(202, "Roth: whole ranking, $period", "roth_monthly", y+130)).
		WithPanel(record(y + 146)).
		WithPanel(grid(401, "Forward log", headQuery, y+158, 4).
			Description("The monthly message shows the first 12 digits of the log head as it was when sent."))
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
	apart := true
	for i := range model.Templating.List {
		if v := &model.Templating.List[i]; v.Hide != nil && *v.Hide == dashboard.VariableHideHideVariable {
			v.SkipUrlSync = &apart // the page's address neither carries nor changes what the top line says
		}
	}
	raw, err := json.Marshal(model)
	if err != nil {
		return nil, fmt.Errorf("marshal SDK output: %w", err)
	}
	return normalize.Render(raw)
}

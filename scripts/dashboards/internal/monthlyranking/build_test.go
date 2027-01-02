package monthlyranking

import (
	"encoding/json"
	"fmt"
	"regexp"
	"strings"
	"testing"
)

// everyPanel is the page's panels as raw JSON, those inside a closed row included.
func everyPanel(t *testing.T, out []byte) []json.RawMessage {
	t.Helper()
	var page struct{ Panels []json.RawMessage }
	if err := json.Unmarshal(out, &page); err != nil {
		t.Fatal(err)
	}
	var all []json.RawMessage
	for _, raw := range page.Panels {
		var row struct {
			Type   string
			Panels []json.RawMessage
		}
		if err := json.Unmarshal(raw, &row); err != nil {
			t.Fatal(err)
		}
		if row.Type == "row" {
			all = append(all, row.Panels...)
		} else {
			all = append(all, raw)
		}
	}
	return all
}

func panelsAs[P any](t *testing.T, out []byte) []P {
	t.Helper()
	var all []P
	for _, raw := range everyPanel(t, out) {
		var p P
		if err := json.Unmarshal(raw, &p); err != nil {
			t.Fatal(err)
		}
		all = append(all, p)
	}
	return all
}

// The message's wording rule, for the page: no word that reads as advice, the
// evidence line and "Untested" always there, no dollar amounts.
func TestWording(t *testing.T) {
	out, err := Render()
	if err != nil {
		t.Fatal(err)
	}
	advice := regexp.MustCompile(`(?i)\b(?:buy|buys|buying|bought|sell|sells|selling|sold|should|recommend[a-z]*)\b`)
	// The operator's own top line is the one place with the word.
	rest := string(out)
	for _, top := range []string{"Not known yet. This page is not yet a reason to buy.", ". This page is not yet a reason to buy.", ". This page is not a reason to buy."} {
		if strings.Count(rest, top) != 1 {
			t.Errorf("the page does not say %q once more", top)
		}
		rest = strings.Replace(rest, top, "", 1)
	}
	if w := advice.FindString(rest); w != "" {
		t.Errorf("the page says %q", w)
	}
	for _, want := range []string{"**Untested**", "The app places no orders.", "about 1 chance in 10 to 1 in 5",
		"a Roth model's included, is taxed as in a taxable account: 28.4% of a gain under 12 months, 19.4% from 12 months on",
		// agreed with the operator, word for word (data-estate phase 3zza)
		"Why the model placed it here.", "These are patterns it learned from past prices and trading, not causes. It is not a forecast, and the model does not read news.",
		"How stocks this volatile turned out from 1998 to 2019.", "It is history of the group, not a forecast for this stock.",
		// the rule for the top line, approved before any result
		"until the final test is opened; and after it is passed, until at least 12 months of live picks are in the range that test predicts",
		"from the very day a look is not passed, while there are looks to come",
		"a look is passed, and at least 12 months of live picks are in the range that test predicts",
		"the last of the six looks is not passed",
		"The table at the top is of all four models and decides nothing.",
		"Past, not live",
		// the simple list is never read as one of the models' picks (data-estate phases 11 and 3zza)
		"A simple list: not trained, not tested", "**Not trained, not tested.**", "It is not part of the picks above.", "so it is not in that record.", "No simple list is shown for this month.",
		// the operator's words on chance (data-estate phase 14)
		"**How far chance alone can go:** from ", "So one good or bad year says little about skill. This is no test of our picks.",
		"The average of 12 monthly lists strays less.", "This is no test of our picks: it shows only how far chance went in those years.",
		"Before trading costs and tax, on both sides.",
		"Live results leave out ordinary dividends and count a stock that stopped trading at its last price"} {
		if !strings.Contains(string(out), want) {
			t.Errorf("the page does not say %q", want)
		}
	}
	if strings.Contains(string(out), "currency") {
		t.Error("the page has a money unit")
	}
}

// The page reads the forward log's views as the private login, and nothing of the account.
func TestReadsOnlyTheForwardLog(t *testing.T) {
	out, err := Render()
	if err != nil {
		t.Fatal(err)
	}
	var page struct {
		UID        string
		Templating struct {
			List []struct{ Name, Query string }
		}
	}
	type panel struct {
		Title      string
		Type       string
		Datasource struct{ UID string }
		Targets    []struct{ RawSQL string }
	}
	if err := json.Unmarshal(out, &page); err != nil {
		t.Fatal(err)
	}
	if page.UID != "monthly-ranking" || len(page.Templating.List) != 7 || page.Templating.List[0].Name != "period" {
		t.Errorf("go-notify's link names the page and its month: uid %q, variables %v", page.UID, page.Templating.List)
	}
	allowed := map[string]bool{"forward_log_models_v": true, "forward_log_picks_v": true, "volatility_fifth_history_v": true, "forward_log_ranking_v": true, "forward_log_head_v": true, "forward_log_record_v": true, "forward_log_page_against_list_v": true, "forward_log_final_test_v": true, "forward_log_chance_v": true, "pick_checks_v": true, "simple_list_v": true}
	relation := regexp.MustCompile(`(?i)\b(?:FROM|JOIN) ([a-z_0-9]+)`)
	literal := regexp.MustCompile(`'[^']*'`) // the page's own words say "from our list"
	var queries []string
	for _, v := range page.Templating.List {
		queries = append(queries, v.Query)
	}
	for _, p := range panelsAs[panel](t, out) {
		if p.Type == "text" {
			continue
		}
		if p.Datasource.UID != "schwab-account" || len(p.Targets) != 1 {
			t.Errorf("%s: datasource %q, %d queries", p.Title, p.Datasource.UID, len(p.Targets))
			continue
		}
		queries = append(queries, p.Targets[0].RawSQL)
	}
	if len(queries) != 23 {
		t.Errorf("%d queries", len(queries))
	}
	report := 0
	for _, q := range queries {
		found := relation.FindAllStringSubmatch(literal.ReplaceAllString(q, "''"), -1)
		if len(found) == 0 {
			t.Errorf("no relation found in %s", q)
		}
		for _, m := range found {
			if !allowed[m[1]] {
				t.Errorf("the page reads %s", m[1])
			}
			if m[1] == "forward_log_record_v" {
				report++
			}
		}
	}
	if report != 1 {
		t.Errorf("the record, which computes every score, is read %d times", report)
	}
}

// The sentence that says why a month is empty stands in the Model column, and
// a column with no width of its own cut it. Each long text has a column wide
// enough for it on one line, or on two when it can break at a space; every
// width names a column its panel's query returns.
func TestLongTextHasRoom(t *testing.T) {
	out, err := Render()
	if err != nil {
		t.Fatal(err)
	}
	type panel struct {
		ID          int
		Targets     []struct{ RawSQL string }
		Type        string
		FieldConfig struct {
			Defaults struct {
				Custom struct{ Inspect bool }
			}
			Overrides []struct {
				Matcher struct {
					ID      string
					Options any
				}
				Properties []struct {
					ID    string
					Value any
				}
			}
		}
	}
	widths := map[string]float64{}
	for _, p := range panelsAs[panel](t, out) {
		// A text longer than any width (a model id may be 80 characters with no space) is read whole by opening its cell.
		if p.Type == "table" && !p.FieldConfig.Defaults.Custom.Inspect {
			t.Errorf("panel %d: a cell does not open to its whole text", p.ID)
		}
		if p.ID != 101 && p.ID != 301 { // the rankings' columns are named by the models
			continue
		}
		for _, o := range p.FieldConfig.Overrides {
			column := fmt.Sprint(o.Matcher.Options)
			if o.Matcher.ID != "byName" || strings.Count(p.Targets[0].RawSQL, fmt.Sprintf("AS %q", column)) != 1 {
				t.Errorf("panel %d: the override %s %q names no column of its query", p.ID, o.Matcher.ID, column)
			}
			props := map[string]any{}
			for _, prop := range o.Properties {
				props[prop.ID] = prop.Value
			}
			width, isNumber := props["custom.width"].(float64)
			cell, _ := props["custom.cellOptions"].(map[string]any)
			if len(o.Properties) != 2 || !isNumber || cell["type"] != "auto" || cell["wrapText"] != true {
				t.Errorf("panel %d: %s has not one width and one wrapping cell: %v", p.ID, column, o.Properties)
			}
			widths[fmt.Sprint(p.ID, " ", column)] = width
		}
	}
	mix := "equal_weight_mix:0123456789abcdef"
	for column, c := range map[string]struct {
		text  string
		lines int
	}{
		"101 Model":          {"no ranking recorded for this month", 1},
		"101 Names":          {"withheld by the data's licence", 1},
		"101 Model id":       {mix, 1},
		"301 Model id":       {mix, 1},
		"301 Model or fund":  {"4: 12m equal weight mix", 1},
		"301 Months counted": {"1m: 47, 3m: 45, 6m: 42, 12m: 36, 24m: 24, 36m: 12", 2},
	} {
		if need := float64(8*len(c.text)/c.lines + 16); widths[column] < need {
			t.Errorf("%s is %v pixels wide; %q needs about %v", column, widths[column], c.text, need)
		}
	}
}

// What a table says when it has no row stays out of its empty cells: Grafana
// fills both from the same setting. "not yet" is meant for the cells.
func TestAnEmptyCellIsBlank(t *testing.T) {
	raw, err := Render()
	if err != nil {
		t.Fatal(err)
	}
	type panel struct {
		ID          int    `json:"id"`
		Type        string `json:"type"`
		FieldConfig struct {
			Defaults struct {
				NoValue string `json:"noValue"`
			} `json:"defaults"`
			Overrides []struct {
				Matcher    struct{ ID, Options any }
				Properties []struct {
					ID    string `json:"id"`
					Value any    `json:"value"`
				} `json:"properties"`
			} `json:"overrides"`
		} `json:"fieldConfig"`
		Panels []panel `json:"panels"`
	}
	var page panel
	if err := json.Unmarshal(raw, &page); err != nil {
		t.Fatal(err)
	}
	var says []int
	var look func(panel)
	look = func(p panel) {
		for _, q := range p.Panels {
			look(q)
		}
		if p.Type != "table" || p.FieldConfig.Defaults.NoValue == "" || p.FieldConfig.Defaults.NoValue == "not yet" {
			return
		}
		says = append(says, p.ID)
		blank := false
		for _, o := range p.FieldConfig.Overrides {
			for _, property := range o.Properties {
				blank = blank || o.Matcher.ID == "byRegexp" && o.Matcher.Options == "/.*/" && property.ID == "noValue" && property.Value == ""
			}
		}
		if !blank {
			t.Errorf("panel %d puts %q into its empty cells", p.ID, p.FieldConfig.Defaults.NoValue)
		}
	}
	look(page)
	if fmt.Sprint(says) != "[124 122 123 125]" {
		t.Errorf("the tables that say what having no row means are %v", says)
	}
}

// A blank place in a ranking is a model that ranked fewer names than another,
// not a month with nothing recorded, and a model's name in a heading wraps.
func TestRankingPanels(t *testing.T) {
	for _, book := range []string{"contribution", "roth_monthly"} {
		p, err := ranking(1, "t", book, 0).Build()
		if err != nil {
			t.Fatal(err)
		}
		if p.FieldConfig.Defaults.NoValue == nil || *p.FieldConfig.Defaults.NoValue != "" {
			t.Errorf("%s: a blank place is not left blank", book)
		}
		wraps := false
		for _, o := range p.FieldConfig.Overrides {
			if o.Matcher.Id != "byRegexp" {
				continue
			}
			raw, err := json.Marshal(o.Matcher.Options)
			if err != nil {
				t.Fatal(err)
			}
			var pattern string
			if err := json.Unmarshal(raw, &pattern); err != nil {
				t.Fatal(err)
			}
			pattern = strings.Trim(pattern, "/")
			if !regexp.MustCompile(pattern).MatchString("1: 12m elastic net") {
				t.Errorf("%s: %s matches no model's heading", book, pattern)
			}
			for _, prop := range o.Properties {
				wraps = wraps || prop.Id == "custom.wrapHeaderText" && prop.Value == true
			}
		}
		if !wraps {
			t.Errorf("%s: a model's heading does not wrap", book)
		}
	}
}

// What counted for a pick and against it are apart, its history is shares and
// returns in percent, and each width names a column of the query.
func TestPicksPanels(t *testing.T) {
	for _, book := range []string{"contribution", "roth_monthly"} {
		p, err := picks(1, "t", book, 0).Build()
		if err != nil {
			t.Fatal(err)
		}
		raw, err := json.Marshal(p)
		if err != nil {
			t.Fatal(err)
		}
		var panel struct {
			Targets     []struct{ RawSQL string }
			FieldConfig struct {
				Overrides []struct {
					Matcher struct {
						ID      string
						Options string
					}
					Properties []struct {
						ID    string
						Value any
					}
				}
			}
		}
		if err := json.Unmarshal(raw, &panel); err != nil {
			t.Fatal(err)
		}
		query := panel.Targets[0].RawSQL
		var columns []string
		for _, m := range regexp.MustCompile(`AS "([^"]+)"`).FindAllStringSubmatch(query, -1) {
			columns = append(columns, m[1])
		}
		want := "Model, Place, Symbol, Company, Counted for it, Counted against it, Trading, apart, Volatility fifth, 12m: doubled, 12m: lost half, 12m: middle, 12m: average," +
			" 36m: doubled, 36m: lost half, 36m: middle, 36m: average, Note"
		if got := strings.Join(columns, ", "); got != want {
			t.Errorf("%s: columns %s", book, got)
		}
		if !strings.Contains(query, "p.book = '"+book+"'") {
			t.Errorf("%s: another book's picks", book)
		}
		percent := map[string]bool{}
		for _, o := range panel.FieldConfig.Overrides {
			matched := 0
			for _, c := range columns {
				if o.Matcher.ID == "byName" && o.Matcher.Options == c ||
					o.Matcher.ID == "byRegexp" && regexp.MustCompile(strings.Trim(o.Matcher.Options, "/")).MatchString(c) {
					matched++
					for _, prop := range o.Properties {
						if prop.ID == "unit" && prop.Value == "percentunit" {
							percent[c] = true
						}
					}
				}
			}
			if matched == 0 {
				t.Errorf("%s: the override %s names no column", book, o.Matcher.Options)
			}
		}
		for _, c := range columns {
			if history := strings.Contains(c, "m: "); history != percent[c] {
				t.Errorf("%s: %s in percent is %v", book, c, percent[c])
			}
		}
	}
}

// Each panel of names is of the book its title says.
func TestPanelsOfABook(t *testing.T) {
	out, err := Render()
	if err != nil {
		t.Fatal(err)
	}
	type panel struct {
		Title   string
		Targets []struct{ RawSQL string }
	}
	seen := map[string]int{}
	for _, p := range panelsAs[panel](t, out) {
		title, _, found := strings.Cut(p.Title, ": ")
		book := map[string]string{"New money": "contribution", "Roth": "roth_monthly"}[title]
		if !found || book == "" {
			continue
		}
		seen[book]++
		if !strings.Contains(p.Targets[0].RawSQL, "book = '"+book+"'") {
			t.Errorf("%s reads another book: %s", p.Title, p.Targets[0].RawSQL)
		}
	}
	if seen["contribution"] != 2 || seen["roth_monthly"] != 2 {
		t.Errorf("panels of each book: %v", seen)
	}
}

// The page opens on whether the models can be trusted, the picks come after
// it, and what the rest is made of is closed (operator, 2026-12-30).
func TestTheOrderAccepted(t *testing.T) {
	out, err := Render()
	if err != nil {
		t.Fatal(err)
	}
	var page struct {
		Panels []struct {
			ID        int
			Type      string
			Collapsed bool
			GridPos   struct{ Y, H int }
			Panels    []struct{ ID int }
		}
	}
	if err := json.Unmarshal(out, &page); err != nil {
		t.Fatal(err)
	}
	var ids, closed []int
	next := 0
	for _, p := range page.Panels {
		if p.GridPos.Y != next {
			t.Errorf("panel %d stands at %d, and the one above it ends at %d", p.ID, p.GridPos.Y, next)
		}
		next = p.GridPos.Y + p.GridPos.H
		if ids = append(ids, p.ID); p.Type == "row" {
			if !p.Collapsed {
				t.Error("Details is open")
			}
			for _, q := range p.Panels {
				closed = append(closed, q.ID)
			}
		}
	}
	if got, want := fmt.Sprint(ids, closed), "[1 111 3 2 124 122 901 902 900] [123 9 125 6 7 112 113 5 121 4 131 8 101 151 152 201 202 301 401]"; got != want {
		t.Errorf("the panels are %s, not %s", got, want)
	}
}

// The top line and the sentence under it are the database's, for each state
// the final test can be in, and no address can change them.
func TestTheTopLineIsTheTests(t *testing.T) {
	out, err := Render()
	if err != nil {
		t.Fatal(err)
	}
	var page struct {
		Templating struct {
			List []struct {
				Name, Query string
				Hide        int
				SkipUrlSync bool
				Refresh     int
			}
		}
	}
	if err := json.Unmarshal(out, &page); err != nil {
		t.Fatal(err)
	}
	for _, v := range page.Templating.List {
		if own := v.Name != "period"; own != (v.Hide == 2) || own != v.SkipUrlSync || v.Refresh != 1 {
			t.Errorf("%s: hidden %d, out of the address %v, refresh %d", v.Name, v.Hide, v.SkipUrlSync, v.Refresh)
		} else if own && (v.Name == "answer" || v.Name == "more") {
			for _, state := range []string{"missed", "passed", "yes", "no"} {
				if strings.Count(v.Query, "WHEN '"+state+"' THEN") != 1 {
					t.Errorf("%s has no words for %q", v.Name, state)
				}
			}
		}
	}
	type panel struct {
		ID      int
		Options struct{ Content string }
	}
	for _, p := range panelsAs[panel](t, out) {
		if p.ID == 1 && p.Options.Content != "# $answer\n\n$more" {
			t.Errorf("the page opens on %q", p.Options.Content)
		}
	}
}

// Beside each pick stands whether its data was checked. A month or a stock that
// no check has looked at says so, and what is open is never left out: a pick
// with nothing found may not pass for one that was checked.
func TestCheckedBesideEachPick(t *testing.T) {
	for _, only := range []string{"> 1", "= 1"} {
		query := eachPickQuery(only)
		for _, want := range []string{
			"LEFT JOIN pick_checks_v k ON k.period = '$period' AND k.symbol = t.symbol",
			"WHEN k.symbol IS NULL THEN 'No check on record'",
			"WHEN NOT k.checked THEN 'Not fully checked' WHEN k.found IS NULL THEN 'Checked, nothing found'",
			" || ' (as of ' || to_char(k.checked_at AT TIME ZONE 'America/New_York', 'FMMonth FMDD') || ')'",
			"'Found: ' || k.found", "'Still open: ' || k.still_open", "AS \"Checked\"",
		} {
			if strings.Count(query, want) != 1 {
				t.Errorf("%s: the picks do not say %q once", only, want)
			}
		}
	}
	if raw, err := Render(); err != nil || strings.Count(string(raw), "Nobody reads the news headlines of these picks") != 1 {
		t.Errorf("the page does not say once that nobody reads the headlines: %v", err)
	}
	if !strings.Contains(takenOverQuery, "AND k.taken_over") || !strings.Contains(takenOverQuery, aPick) {
		t.Error("the takeovers are not those of the month's picks")
	}
}

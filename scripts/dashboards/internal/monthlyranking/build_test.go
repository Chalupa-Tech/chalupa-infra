package monthlyranking

import (
	"encoding/json"
	"fmt"
	"regexp"
	"strings"
	"testing"
)

// The message's wording rule, for the page: no word that reads as advice, the
// evidence line and "Untested" always there, no dollar amounts.
func TestWording(t *testing.T) {
	out, err := Render()
	if err != nil {
		t.Fatal(err)
	}
	advice := regexp.MustCompile(`(?i)\b(?:buy|buys|buying|bought|sell|sells|selling|sold|should|recommend[a-z]*)\b`)
	if w := advice.Find(out); w != nil {
		t.Errorf("the page says %q", w)
	}
	for _, want := range []string{"**Untested**", "The app places no orders.", "about 1 chance in 10 to 1 in 5",
		"a Roth model's included, is taxed as in a taxable account: 28.4% of a gain under 12 months, 19.4% from 12 months on",
		// agreed with the operator, word for word (data-estate phase 3zza)
		"Why the model placed it here.", "These are patterns it learned from past prices and trading, not causes. It is not a forecast, and the model does not read news.",
		"How stocks this volatile turned out from 1998 to 2019.", "It is history of the group, not a forecast for this stock."} {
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
		Panels []struct {
			Title      string
			Type       string
			Datasource struct{ UID string }
			Targets    []struct{ RawSQL string }
		}
	}
	if err := json.Unmarshal(out, &page); err != nil {
		t.Fatal(err)
	}
	if page.UID != "monthly-ranking" || len(page.Templating.List) != 1 || page.Templating.List[0].Name != "period" {
		t.Errorf("go-notify's link names the page and its month: uid %q, variables %v", page.UID, page.Templating.List)
	}
	allowed := map[string]bool{"forward_log_models_v": true, "forward_log_picks_v": true, "volatility_fifth_outcomes": true, "forward_log_ranking_v": true, "forward_log_head_v": true, "forward_log_record_v": true}
	relation := regexp.MustCompile(`(?i)\b(?:FROM|JOIN) ([a-z_0-9]+)`)
	queries := []string{page.Templating.List[0].Query}
	for _, p := range page.Panels {
		if p.Type == "text" {
			continue
		}
		if p.Datasource.UID != "schwab-account" || len(p.Targets) != 1 {
			t.Errorf("%s: datasource %q, %d queries", p.Title, p.Datasource.UID, len(p.Targets))
			continue
		}
		queries = append(queries, p.Targets[0].RawSQL)
	}
	if len(queries) != 8 {
		t.Errorf("%d queries", len(queries))
	}
	report := 0
	for _, q := range queries {
		found := relation.FindAllStringSubmatch(q, -1)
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
	var page struct {
		Panels []struct {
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
	}
	if err := json.Unmarshal(out, &page); err != nil {
		t.Fatal(err)
	}
	widths := map[string]float64{}
	for _, p := range page.Panels {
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
		want := "Model, Place, Symbol, Counted for it, Counted against it, Volatility fifth, 12m: doubled, 12m: lost half, 12m: middle, 12m: average," +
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
	var page struct {
		Panels []struct {
			Title   string
			Targets []struct{ RawSQL string }
		}
	}
	if err := json.Unmarshal(out, &page); err != nil {
		t.Fatal(err)
	}
	seen := map[string]int{}
	for _, p := range page.Panels {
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

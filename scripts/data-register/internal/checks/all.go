package checks

import (
	"fmt"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/source"
)

var lit = source.Literal

// stocks is the common stocks of the newest date the security ids were
// read on: what the model can rank, before its price and size rules. loaded
// is the price series it reads: the newest full fetch and its own appends.
const stocks = `day as (select max(snapshot_date) as d from public.security_id_runs where not skipped),
 stocks as (select y.security_id, y.symbol, s.first_seen, s.minted_for, s.cik
              from public.security_symbols y join public.securities s using (security_id)
             where y.source = 'listing' and y.valid_to is null and s.security_class = 'common' and not coalesce(s.is_etf, false)),
 names as (select source, symbol, security_id from public.security_symbols where valid_to is null),
 newest as (select distinct on (symbol) symbol, fetch_id, first_date, last_date from public.price_fetches_complete
             where source = 'schwab' and kind = 'full' and row_count > 0 order by symbol, completed_at desc, fetch_id desc),
 loaded as (select n.symbol, n.first_date, greatest(n.last_date, max(a.last_date)) as last_date
              from newest n left join public.price_fetches_complete a on a.base_fetch_id = n.fetch_id and a.kind = 'append' and a.row_count > 0
             group by n.symbol, n.first_date, n.last_date)`

// answer is the one row a check returns, from found(item, reason), an
// expression for how many were looked at and the date it is about.
func answer(of, asOf string) string {
	return fmt.Sprintf(`select (select count(*) from found) as found, (%s)::bigint as "of", (%s)::text as as_of,
  coalesce((select jsonb_agg(jsonb_build_object('item', item, 'reason', reason) order by item)
              from (select item, reason from found order by item limit %d) i), '[]'::jsonb) as items`, of, asOf, Most)
}

// Reasons, one wording each.
const (
	newListing   = "first listed in the last 10 days"
	noPrices     = "no price history was ever loaded"
	noSchwab     = "its listing symbol has no Schwab form"
	finraTwo     = "FINRA's form of its symbol names two securities, or none"
	afterFinra   = "first listed after the settlement date"
	notInFinra   = "not in FINRA's file for the date, under this symbol or an earlier one"
	noNumber     = "not in the SEC's ticker file, or there under two numbers"
	notCommon    = "listed, and not as common stock"
	notListed    = "not listed on the newest snapshot"
	stale        = "its newest bar is older than the newest session loaded"
	short        = "less than 13 months of prices"
	fewRows      = "fewer rows than the lowest date of phase 1i4 (15,378)"
	noSnapshot   = "a weekday with no complete listing run (a market holiday counts)"
	fewerListed  = "more than 1% fewer rows of one source than the run before"
	notRead      = "a complete listing run the security ids have not read"
	passedOver   = "passed over by hand"
	lookedAlike  = "a new symbol matched a gone one in more than one way and got a new id"
	otherCompany = "a symbol went to another company"
)

// All is every check, in the order the inventory lists them. The numbers
// are the brief's.
var All = []Check{
	{Name: "join-listing-prices", Title: "7. Common stocks without Schwab prices", Reasons: []string{newListing, noPrices, noSchwab},
		SQL: `with ` + stocks + `,
 found as (select k.symbol as item, case when n.symbol is null then ` + lit(noSchwab) + `
                    when k.minted_for <> 'first_run' and k.first_seen > (select d from day) - 10 then ` + lit(newListing) + `
                    else ` + lit(noPrices) + ` end as reason
             from stocks k left join names n on n.source = 'schwab' and n.security_id = k.security_id
             left join loaded l on l.symbol = n.symbol where l.symbol is null) ` +
			answer(`select count(*) from stocks`, `select d from day`)},
	{Name: "join-prices-listing", Title: "7. Symbols with Schwab prices that are not a listed common stock", Reasons: []string{notCommon, notListed},
		SQL: `with ` + stocks + `,
 found as (select l.symbol as item, case when n.symbol is null then ` + lit(notListed) + ` else ` + lit(notCommon) + ` end as reason
             from loaded l left join names n on n.source = 'schwab' and n.symbol = l.symbol
             left join stocks k using (security_id) where k.security_id is null) ` +
			answer(`select count(*) from loaded`, `select d from day`)},
	{Name: "join-listing-finra", Title: "7. Common stocks without FINRA short interest on the newest settlement date", Reasons: []string{finraTwo, afterFinra, notInFinra},
		SQL: `with ` + stocks + `,
 settled as (select max(settlement_date) as d from public.finra_short_interest),
 held as (select distinct symbol from public.finra_short_interest where settlement_date = (select d from settled)),
 found as (select k.symbol as item, case when k.minted_for <> 'first_run' and k.first_seen > (select d from settled) then ` + lit(afterFinra) + `
                    when not exists (select 1 from names n where n.source = 'finra' and n.security_id = k.security_id) then ` + lit(finraTwo) + `
                    else ` + lit(notInFinra) + ` end as reason
             from stocks k where not exists (select 1 from public.security_symbols y join held h on h.symbol = y.symbol
                                              where y.source = 'finra' and y.security_id = k.security_id)) ` +
			answer(`select count(*) from stocks`, `select d from settled`)},
	{Name: "join-listing-sec", Title: "7. Common stocks without an SEC company number", Reasons: []string{noNumber},
		SQL: `with ` + stocks + `,
 found as (select symbol as item, ` + lit(noNumber) + ` as reason from stocks where cik is null) ` +
			answer(`select count(*) from stocks`, `select d from day`)},
	{Name: "prices-stale", Title: "10. Common stocks whose newest bar is older than the newest session loaded", Reasons: []string{stale},
		SQL: `with ` + stocks + `,
 priced as (select k.symbol, l.last_date from stocks k join names n on n.source = 'schwab' and n.security_id = k.security_id
              join loaded l on l.symbol = n.symbol),
 found as (select symbol as item, ` + lit(stale) + ` as reason from priced where last_date < (select max(last_date) from priced)) ` +
			answer(`select count(*) from priced`, `select max(last_date) from priced`)},
	{Name: "prices-short", Title: "11. Common stocks with less history than the model looks back", Reasons: []string{short},
		SQL: `with ` + stocks + `,
 priced as (select k.symbol, l.first_date, l.last_date from stocks k join names n on n.source = 'schwab' and n.security_id = k.security_id
              join loaded l on l.symbol = n.symbol),
 found as (select symbol as item, ` + lit(short) + ` as reason from priced where first_date > (select max(last_date) from priced) - interval '13 months') ` +
			answer(`select count(*) from priced`, `select max(last_date) from priced`)},
	{Name: "finra-rows", Title: "12. Short-interest dates with few rows", Reasons: []string{fewRows},
		SQL: `with dates as (select settlement_date as d, count(distinct symbol) as n from public.finra_short_interest group by 1),
 found as (select d::text as item, ` + lit(fewRows) + ` as reason from dates where n < 15378) ` +
			answer(`select count(*) from dates`, `select max(d) from dates`)},
	{Name: "listing-days", Title: "13. Listing days missing", Reasons: []string{noSnapshot},
		SQL: `with runs as (select distinct snapshot_date as d from public.listing_snapshot_complete_runs),
 days as (select g::date as d from generate_series((select min(d) from runs), (now() at time zone 'America/New_York')::date - 1, interval '1 day') g where extract(isodow from g) < 6),
 found as (select d::text as item, ` + lit(noSnapshot) + ` as reason from days where d not in (select d from runs)) ` +
			answer(`select count(*) from days`, `select max(d) from days`)},
	{Name: "listing-rows", Title: "13. Listing runs with far fewer rows than the run before", Reasons: []string{fewerListed},
		SQL: `with runs as (select distinct on (snapshot_date) snapshot_date as d, row_counts from public.listing_snapshot_complete_runs
              order by snapshot_date, completed_at desc, run_id),
 sources as (select distinct jsonb_object_keys(row_counts) as source from runs),
 counts as (select d, n, lag(n) over (partition by source order by d) as was   -- a source a run lacks has no rows
              from (select d, source, coalesce((row_counts ->> source)::bigint, 0) as n from runs cross join sources) x),
 found as (select d::text as item, ` + lit(fewerListed) + ` as reason from counts where n < was * 0.99 group by d) ` +
			answer(`select count(*) from runs`, `select max(d) from runs`)},
	{Name: "ids-dates", Title: "Listing dates the security ids did not read", Reasons: []string{notRead, passedOver},
		SQL: `with dates as (select distinct snapshot_date as d from public.listing_snapshot_complete_runs),
 found as (select d.d::text as item, case when r.skipped then ` + lit(passedOver) + ` else ` + lit(notRead) + ` end as reason
             from dates d left join public.security_id_runs r on r.snapshot_date = d.d where r.snapshot_date is null or r.skipped) ` +
			answer(`select count(*) from dates`, `select max(d) from dates`)},
	{Name: "ids-odd", Title: "Listing dates with an odd case in the security ids", Reasons: []string{lookedAlike, otherCompany},
		SQL: `with dates as (select * from public.security_id_runs where not skipped),
 found as (select snapshot_date::text as item, case when ambiguous > 0 then ` + lit(lookedAlike) + ` else ` + lit(otherCompany) + ` end as reason
             from dates where ambiguous > 0 or handed_over > 0) ` +
			answer(`select count(*) from dates`, `select max(snapshot_date) from dates`)},
}

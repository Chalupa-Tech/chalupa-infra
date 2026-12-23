# market

## Description

What the ranking model reads in the market database. Made by tbls from the migrations; do not edit by hand.

## Tables

| Name | Columns | Comment | Type |
| ---- | ------- | ------- | ---- |
| [public.finra_short_interest](public.finra_short_interest.md) | 11 | Used for: short-interest inputs, the round after the price-only model; nothing reads it yet.<br />FINRA's twice-monthly consolidated short interest per symbol, every version of every row kept. Read a point in time with received_at <= t and the newest version per settlement date and symbol. | BASE TABLE |
| [public.finra_short_interest_latest](public.finra_short_interest_latest.md) | 11 | Used for: looking up short interest as it stands now; a model reads the table as of a time.<br />The newest version of each settlement date and symbol of finra_short_interest. | VIEW |
| [public.listing_snapshots](public.listing_snapshots.md) | 18 | Used for: which stocks exist, and which are common stock on a main exchange (the free universe's type filter), and matching a stock across sources.<br />Our own daily record of listed US securities, one row per security, source and attempt. Each source shows only today, so a day not recorded is lost. Read a complete run only (listing_snapshot_complete_runs, or listing_snapshots_latest). | BASE TABLE |
| [public.listing_snapshot_runs](public.listing_snapshot_runs.md) | 8 | Used for: saying which day's listing snapshot is whole and when it became known.<br />The status log of each listing attempt: loading, then complete or failed. One row per status change; nothing is updated. Read listing_snapshot_complete_runs. | BASE TABLE |
| [public.listing_snapshot_complete_runs](public.listing_snapshot_complete_runs.md) | 5 | Used for: choosing and pinning the listing snapshot a model run reads.<br />The complete attempts of listing_snapshot_runs. A date can have more than one; the newest by completed_at counts. | VIEW |
| [public.listing_snapshots_latest](public.listing_snapshots_latest.md) | 18 | Used for: the price universe and the symbols asked for asset types (go-schwab-feed), the wide headline list and, through headline_tagger_names, the headline tagger's company names (go-event-feed), and looking up by hand which securities were listed on a recorded date.<br />The rows of each date's newest complete run. A read as of an earlier time takes a run from listing_snapshot_complete_runs instead. | VIEW |
| [public.price_fetches](public.price_fetches.md) | 14 | Used for: saying which delivered version of a symbol's prices is whole and when it became known.<br />The status log of each price fetch: one symbol's full history, an append of new days to one, or one session's unadjusted bars for the universe (raw_daily). One row per status change; nothing is updated. Read price_fetches_complete. | BASE TABLE |
| [public.price_daily](public.price_daily.md) | 15 | Used for: the model's labels (next month's return), its price and volume inputs, and the size rule of the free universe.<br />Daily bars as delivered, one row per delivered version of a bar, from Schwab's price history. Read adjusted prices through price_series(symbol, as_of), which chooses one complete fetch per symbol, and a price as it stood at a time (a price floor, dollar volume) through price_levels(symbol, as_of), never from this table; raw_daily rows (adjustment none) are read by their fetch. | BASE TABLE |
| [public.corporate_actions](public.corporate_actions.md) | 13 | Used for: adjusting unadjusted bars for splits, and valuing a delisted pick.<br />Corporate actions as known, one row each. Inferred rows come from a symbol's new full fetch differing from its previous one; the operator enters a delisting's consideration by hand (record_manual_action). Adjusted bars are never adjusted again. | BASE TABLE |
| [public.price_fetches_complete](public.price_fetches_complete.md) | 11 | Used for: choosing and pinning the price versions a model run reads.<br />The complete fetches of price_fetches. A symbol has several complete full fetches once its history was re-adjusted; the newest by completed_at is current. | VIEW |
| [public.securities](public.securities.md) | 13 | Used for: telling one stock from another across sources and through ticker changes; the id the forward log records.<br />One row per security, with our own id, minted from the daily listing snapshot by assign_security_ids() and from nothing else. The attributes are the newest known, not as of a date. | BASE TABLE |
| [public.security_symbols](public.security_symbols.md) | 9 | Used for: joining one stock across prices, listings, the SEC and FINRA on a date.<br />One row per source, symbol and the dates it held, with the security it named. On date d: valid_from <= d and (valid_to is null or valid_to >= d). | BASE TABLE |
| [public.security_id_runs](public.security_id_runs.md) | 12 | Used for: seeing what each day's listing changed in the security ids, the odd cases counted.<br />One row per listing date assign_security_ids() has read. A date is read once; a later run of the same date changes nothing. | BASE TABLE |
| [public.statement_fetch_counts](public.statement_fetch_counts.md) | 9 | Used for: which filers a fetch has whole. A row says that every fact its source file lists was stored or already there. A filer without a row is not whole. | BASE TABLE |
| [public.statement_facts](public.statement_facts.md) | 20 | Used for: company fundamentals by when they were public. statement_values with names and known_at, when each version could first be read; NULL known_at: never use the row. For one filer at one time use statement_facts_as_of. | VIEW |

---

> Generated by [tbls](https://github.com/k1LoW/tbls)

# public.listing_snapshots

## Description

Used for: which stocks exist, and which are common stock on a main exchange (the free universe's type filter), and matching a stock across sources.  
Our own daily record of listed US securities, one row per security, source and attempt. Each source shows only today, so a day not recorded is lost. Read a complete run only (listing_snapshot_complete_runs, or listing_snapshots_latest).

## Columns

| Name | Type | Default | Nullable | Children | Parents | Comment |
| ---- | ---- | ------- | -------- | -------- | ------- | ------- |
| run_id | uuid |  | false |  |  | the attempt: one poll of all three sources; a retry has a new id |
| snapshot_date | date |  | false |  |  | the New York date of the poll |
| source | text |  | false |  |  | nasdaqlisted, otherlisted or sec_company_tickers |
| symbol | text |  | false |  |  | the symbol as the source writes it: BRK.B in the exchange files, BRK-B in the SEC's |
| name | text |  | true |  |  | the security's name (exchange files) or the issuer's (SEC) |
| exchange | text |  | true |  |  | the listing exchange; the otherlisted code is spelled out, the SEC's is as delivered |
| is_etf | boolean |  | true |  |  | the exchange file's fund flag; NULL from the SEC, which does not say |
| is_test_issue | boolean |  | true |  |  | the exchange file's test-security flag; NULL from the SEC, which does not say |
| cik | bigint |  | true |  |  | the SEC's company number; SEC rows only. One company can list several securities under one number |
| security_class | text |  | false |  |  | common, preferred, warrant, unit, right, adr, other, fund (a closed-end fund's shares) or bdc (a business development company's): from the name, and from Schwab's asset type and the SEC's facts about the company where the name says nothing or hides a fund (go-market-store models.DecideClass); other for every SEC row |
| raw | jsonb |  | false |  |  | every field of the source's row, as delivered |
| received_at | timestamp with time zone |  | false |  |  | when the file the row came from was received |
| files_fund_forms | boolean |  | true |  |  | SEC rows: whether the company's recent filings hold a form only a fund files (N-2, N-CSR, N-PORT ...); NULL on exchange rows and before the company was read |
| is_registered_fund | boolean |  | true |  |  | SEC rows: whether the company is a registered investment company now: its newest fund report (N-CEN, N-CSR, N-CSRS, NPORT-P, N-PORT) is newer than any 10-K, 10-Q, 20-F or 40-F, and it is no business development company; NULL on exchange rows and before the company was read for it |
| is_bdc | boolean |  | true |  |  | SEC rows: whether the company is a business development company now: by its newest N-54A (the election) or N-54C (the withdrawal), else as recorded before, else by a periodic report under an 814- file number; NULL on exchange rows and before the company was read for it |
| k1_status | text |  | true |  |  | whether the company sends its holders a Schedule K-1 (a publicly traded partnership taxed as one). SEC rows: issuer, corporation (looked like a partnership and is not taxed as one), undecided (looked like one and nothing has answered yet) or none (no sign of one). Exchange rows, by the security's name alone: candidate or none. NULL is not known, never none: rows stored before market-data phase 55 was released, and SEC rows of a night go-event-feed could not tell the candidates |
| k1_basis | text |  | true |  |  | what k1_status rests on: report (the latest annual report read says so), reviewed (go-event-feed internal/listings/k1_reviewed.csv answers, because the report says nothing either way, there is none, or it is unclear and is the very one reviewed), silent (the report says nothing either way), unclear (its statements conflict or are not enough), no_report, not_read (not read yet, or not confirmed for 30 days), name or no_sign; NULL with no k1_status |
| k1_accession | text |  | true |  |  | the SEC accession number of the annual report (10-K, 10-KT, 20-F or 40-F) read for k1_status, the latest one read; with k1_basis reviewed the answer is the reviewed file's, not that report's; NULL when none was read |

## Constraints

| Name | Type | Definition |
| ---- | ---- | ---------- |
| listing_snapshots_k1_status_check | CHECK | CHECK ((((k1_status IS NULL) AND (k1_basis IS NULL) AND (k1_accession IS NULL)) OR COALESCE(<br />CASE ((k1_status || '/'::text) || k1_basis)<br />    WHEN 'none/no_sign'::text THEN (k1_accession IS NULL)<br />    WHEN 'candidate/name'::text THEN ((source <> 'sec_company_tickers'::text) AND (k1_accession IS NULL))<br />    WHEN 'issuer/report'::text THEN ((source = 'sec_company_tickers'::text) AND (k1_accession <> ''::text))<br />    WHEN 'corporation/report'::text THEN ((source = 'sec_company_tickers'::text) AND (k1_accession <> ''::text))<br />    WHEN 'issuer/reviewed'::text THEN ((source = 'sec_company_tickers'::text) AND COALESCE((k1_accession <> ''::text), true))<br />    WHEN 'corporation/reviewed'::text THEN ((source = 'sec_company_tickers'::text) AND COALESCE((k1_accession <> ''::text), true))<br />    WHEN 'undecided/silent'::text THEN ((source = 'sec_company_tickers'::text) AND (k1_accession <> ''::text))<br />    WHEN 'undecided/unclear'::text THEN ((source = 'sec_company_tickers'::text) AND (k1_accession <> ''::text))<br />    WHEN 'undecided/no_report'::text THEN ((source = 'sec_company_tickers'::text) AND (k1_accession IS NULL))<br />    WHEN 'undecided/not_read'::text THEN ((source = 'sec_company_tickers'::text) AND (k1_accession IS NULL))<br />    ELSE NULL::boolean<br />END, false))) |
| listing_snapshots_security_class_check | CHECK | CHECK ((security_class = ANY (ARRAY['common'::text, 'preferred'::text, 'warrant'::text, 'unit'::text, 'right'::text, 'adr'::text, 'other'::text, 'fund'::text, 'bdc'::text]))) |
| listing_snapshots_source_check | CHECK | CHECK ((source = ANY (ARRAY['nasdaqlisted'::text, 'otherlisted'::text, 'sec_company_tickers'::text]))) |
| listing_snapshots_pkey | PRIMARY KEY | PRIMARY KEY (run_id, source, symbol) |

## Indexes

| Name | Definition |
| ---- | ---------- |
| listing_snapshots_pkey | CREATE UNIQUE INDEX listing_snapshots_pkey ON public.listing_snapshots USING btree (run_id, source, symbol) |
| listing_snapshots_by_date | CREATE INDEX listing_snapshots_by_date ON public.listing_snapshots USING btree (snapshot_date, source, symbol) |

## Triggers

| Name | Definition |
| ---- | ---------- |
| listing_snapshots_guard | CREATE TRIGGER listing_snapshots_guard BEFORE INSERT ON public.listing_snapshots FOR EACH ROW EXECUTE FUNCTION listing_snapshots_guard() |
| listing_snapshots_no_update | CREATE TRIGGER listing_snapshots_no_update BEFORE UPDATE ON public.listing_snapshots FOR EACH ROW EXECUTE FUNCTION listing_snapshots_no_update() |

---

> Generated by [tbls](https://github.com/k1LoW/tbls)

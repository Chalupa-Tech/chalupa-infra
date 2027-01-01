# The texts of the annual reports of 1996 to 2019

198,053 annual reports (10-K and 10-K405), packed in the MinIO bucket `report-texts` on the NAS since January 1, 2027 (data-estate phase 5d).
The `README.md` in the bucket says what they are, why they are not in the database, how to unpack and how to delete them.
**Decide by December 31, 2027 whether they go.**

Two tables were made from them: `public.annual_report_wording` and `public.annual_report_industry`.
The chart that read and packed them, `k8s/apps/schwab/filing-text`, was removed once the packed copy had been read back equal to the originals.

## Who can change them

The bucket's own login, `report-texts`, can only read.
MinIO's root key can change or delete them, and the market database's backup uses that key (`secret/schwab-ddowell/timescaledb/backup`).

## Making a table again

Only when rows are lost and no backup of the database has them.

1. Bring back the directory `k8s/apps/schwab/filing-text` and its entry in `k8s/bootstrap/user-apps-appset.yaml` as they are at commit `9b1403c9` of `main`, and nothing else of that commit. They come with an empty volume. Go on once the CronJob `filing-text` is there and the claim is bound.
2. Unpack every tar of the bucket into the volume, checked as its README says.
3. Industry: `python3 scripts/filing_text/run.py codes --without <the 19 below>` in py-ranking-rig reads the unpacked headers alone, asks the SEC for nothing and writes nothing. Compare its counts with `filing-text-16` of December 31, 2026: 206,098 rows, 201,654 with a code.
   Wording: `fetch --without <the 19 below>` counts the words again. It can ask the SEC for a filing: those in `gone.txt`, and one that lists several companies and is kept under another's address. A refusal by the SEC stops it, and it is run again. Go on only once it has ended without an error.
4. Copy the rows that are left into a table of their own, and keep it until the new rows are checked: the loaders write only into an empty table, and emptying it is not part of their transaction.
5. Empty the table, then `load-codes` (industry) or `load` (wording), with the same `--without`. If it fails, put the copied rows back.

Nobody has tried this way from the packed copy.
The other way is to read every report from the SEC again with the same code, about a day.

## The 19 that never came whole

Each was asked for several times in December 2026 and never came whole. Both tables have a row for each, with the reason `unread`.

```
0000019704-96-000005,0000026058-00-000009,0000026058-99-000002,0000096608-96-000017,0000105519-98-000008,0000107819-00-000001,0000889604-99-000004,0000899246-96-000005,0000912057-96-010377,0000925751-98-000004,0000928385-96-000600,0000928790-98-000053,0000929624-96-000045,0000950005-96-000325,0000950123-96-002580,0001003297-99-000182,0001009515-98-000002,0001057051-02-000001,0001064717-99-000004
```

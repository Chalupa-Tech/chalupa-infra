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

1. Bring back the chart and its entry in `k8s/bootstrap/user-apps-appset.yaml` from git history: the last commit that had them is the parent of the one that added this page. It comes with an empty volume.
2. Unpack every tar of the bucket into the volume, checked as its README says.
3. Run py-ranking-rig `scripts/filing_text/run.py fetch --without <the 19 below>`. It counts the words of each report that is there again and asks the SEC only for the filings `gone.txt` names, which the SEC did not have in December 2026. If the SEC has one now, the table gets a value where it had a reason.
4. Empty the table, then `load` (wording) or `load-codes` (industry), with the same `--without`.

Nobody has tried this way from the packed copy.
The other way is to read every report from the SEC again with the same code, about a day.

## The 19 that never came whole

Each was asked for several times in December 2026 and never came whole. Both tables have a row for each, with the reason `unread`.

```
0000019704-96-000005,0000026058-00-000009,0000026058-99-000002,0000096608-96-000017,0000105519-98-000008,0000107819-00-000001,0000889604-99-000004,0000899246-96-000005,0000912057-96-010377,0000925751-98-000004,0000928385-96-000600,0000928790-98-000053,0000929624-96-000045,0000950005-96-000325,0000950123-96-002580,0001003297-99-000182,0001009515-98-000002,0001057051-02-000001,0001064717-99-000004
```

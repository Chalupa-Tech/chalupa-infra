# public.statement_facts

## Description

Used for: company fundamentals by when they were public. statement_values with names and known_at, when each version could first be read; NULL known_at: never use the row. For one filer at one time use statement_facts_as_of.

<details>
<summary><strong>Table Definition</strong></summary>

```sql
CREATE VIEW statement_facts AS (
 SELECT v.cik,
    k.taxonomy,
    k.concept,
    v.unit,
    NULLIF(v.period_start, '-infinity'::date) AS period_start,
    v.period_end,
    ((((substr(lpad((v.accession)::text, 18, '0'::text), 1, 10) || '-'::text) || substr(lpad((v.accession)::text, 18, '0'::text), 11, 2)) || '-'::text) || substr(lpad((v.accession)::text, 18, '0'::text), 13, 6)) AS accession,
    v.seq,
    v.value,
    v.fy,
    v.fp,
    v.form,
    v.filed,
    v.frame,
    s.accepted_at,
        CASE
            WHEN (v.revised AND (q.public_at IS NOT NULL)) THEN GREATEST(q.public_at, f.received_at)
            ELSE q.public_at
        END AS known_at,
    v.revised,
    v.removed,
    v.fetch_no,
    f.received_at
   FROM (((((((statement_values v
     JOIN statement_concepts k ON ((k.concept_id = v.concept_id)))
     JOIN statement_fetches f ON ((f.fetch_no = v.fetch_no)))
     LEFT JOIN statement_submissions s ON (((s.cik = v.cik) AND (s.accession = v.accession))))
     LEFT JOIN statement_fetches r ON ((r.fetch_no = s.first_fetch_no)))
     LEFT JOIN LATERAL ( SELECT (s.accepted_at AT TIME ZONE 'America/New_York'::text) AS ny) t ON (true))
     LEFT JOIN LATERAL ( SELECT
                CASE
                    WHEN (s.filing_date > (t.ny)::date) THEN ((s.filing_date + '09:30:00'::time without time zone) AT TIME ZONE 'America/New_York'::text)
                    WHEN ((t.ny)::time without time zone <= '17:30:00'::time without time zone) THEN s.accepted_at
                    ELSE ((((t.ny)::date + 7) + '09:30:00'::time without time zone) AT TIME ZONE 'America/New_York'::text)
                END AS public_at) p ON (true))
     LEFT JOIN LATERAL ( SELECT
                CASE
                    WHEN (s.accepted_at > (r.received_at - '120 days'::interval)) THEN GREATEST(p.public_at, LEAST(((s.accepted_at AT TIME ZONE 'UTC'::text) AT TIME ZONE 'America/New_York'::text), r.received_at))
                    ELSE p.public_at
                END AS public_at) q ON (true))
)
```

</details>

## Columns

| Name | Type | Default | Nullable | Children | Parents | Comment |
| ---- | ---- | ------- | -------- | -------- | ------- | ------- |
| cik | bigint |  | true |  |  | the filer's SEC company number |
| taxonomy | text |  | true |  |  | us-gaap, ifrs-full, dei and the SEC's small ones (srt, ecd, ffd, cef, invest and others) |
| concept | text |  | true |  |  | the concept's name (Assets) |
| unit | text |  | true |  |  | unit as filed (USD, shares, USD/shares) |
| period_start | date |  | true |  |  | first day of the period; NULL for a value at a point in time |
| period_end | date |  | true |  |  | last day of the period, or the day of a value at a point in time |
| accession | text |  | true |  |  | the reporting filing's accession number (0000320193-25-000008) |
| seq | smallint |  | true |  |  | 0, or the entry's place among those the file lists under the same filing, concept, unit and period |
| value | numeric |  | true |  |  | the value exactly as the file spells it; NULL when it holds null, or removed |
| fy | smallint |  | true |  |  | fiscal year of the filing, not of the value |
| fp | text |  | true |  |  | fiscal period of the filing (FY, Q1, Q2, Q3), not of the value |
| form | text |  | true |  |  | form type of the filing as companyfacts gives it |
| filed | date |  | true |  |  | filing date as companyfacts gives it |
| frame | text |  | true |  |  | the SEC's calendar frame (CY2024Q3I) as of the fetch; it moves to the newest filing of a period, so it is no version of its own |
| accepted_at | timestamp with time zone |  | true |  |  | when the SEC accepted the reporting filing; NULL when its submissions files do not list it |
| known_at | timestamp with time zone |  | true |  |  | when a reader could first have had this version; NULL: never use the row |
| revised | boolean |  | true |  |  | first seen in a later fetch than the filing's first: known from that fetch, not from the filing |
| removed | boolean |  | true |  |  | the SEC no longer lists this fact |
| fetch_no | integer |  | true |  |  | the fetch that first held this version |
| received_at | timestamp with time zone |  | true |  |  | when that fetch's file had arrived; the newest is the current version |

## Referenced Tables

| Name | Columns | Comment | Type |
| ---- | ------- | ------- | ---- |
| [public.statement_values](public.statement_values.md) | 16 | Used for: company fundamentals as they were first reported. Read it through statement_facts or statement_facts_as_of.<br />One row per version of one filing's report of one value, from the SEC's companyfacts; append-only. A value restated in a later filing is that filing's own row. Standard taxonomies only, no segment values. | BASE TABLE |
| [public.statement_concepts](public.statement_concepts.md) | 5 | A number for each concept of the standard taxonomies companyfacts holds, with the SEC's words for it. | BASE TABLE |
| [public.statement_fetches](public.statement_fetches.md) | 5 | One read of the SEC's companyfacts and submissions files. The same files read again are the same fetch. | BASE TABLE |
| [public.statement_submissions](public.statement_submissions.md) | 8 | One filing that has statement values, from its filer's submissions file; first reading kept. | BASE TABLE |
| [LATERAL](LATERAL.md) | 0 |  |  |

---

> Generated by [tbls](https://github.com/k1LoW/tbls)

# The texts of the annual reports of 1996 to 2019

**Decide by December 31, 2027 whether these go.** Nothing here deletes itself.

## What this is

About 198,000 annual reports (10-K and 10-K405) that companies filed with the SEC from 1996 to 2019, about 22 GB.
Of each filing it has the header, the main document and Exhibit 13, compressed with gzip.
They are public: the SEC serves the originals to anyone, and reading them again takes about a day.
Nineteen filings never came whole and are not here.

They were read in December 2026 for two tables of the market database: `annual_report_wording` (how much a report was reworded since the year before) and `annual_report_industry` (the industry code in each header).
The code that read them is in py-ranking-rig, `scripts/filing_text`.

## Why they are not in the database

It is 22 GB of raw text that nothing queries, and it would make every backup of the database about 2.5 times as long.
The operator chose this place on December 31, 2026.
This is the only copy we keep. It is not copied off-site.

## What is here

- `96.tar` to `19.tar`: the reports, by the two digits of the year in the filing number (`0000320193-97-000012` is in `97.tar`).
- `indexes.tar`: the SEC's quarterly lists, which say for each company, form and day which file is the report, and `gone.txt`, the filings the SEC does not have.
- `<name>.sha256`: the hash of every file in the tar of that name, taken from the original before it was packed. The tar was read back from here and every file compared with it.
  Its last line is the hash of the tar itself.

The word counts made from the texts are not here: `scripts/filing_text` makes them again.

## How to unpack one

MinIO on fw1 keeps the files in a form of its own, so read them through MinIO and not from the NAS's folders.
The login is `report-texts`; its key is `vault_minio_report_texts_secret_key` in chalupa-infra's Ansible Vault.

```bash
mc alias set texts http://192.168.2.51:9000 report-texts    # asks for the key
mkdir reports-97 && cd reports-97 &&
  mc cp texts/report-texts/97.tar texts/report-texts/97.sha256 . &&
  tail -n 1 97.sha256 | grep '  97.tar$' >97.last && sha256sum -c 97.last &&    # the list is whole, and so is the tar
  tar xf 97.tar && sha256sum --quiet -c 97.sha256 && echo "every file is its original"
gzip -dc www.sec.gov/Archives/edgar/data/<company>/0000320193-97-000012.txt.gz    # the text, ISO 8859-1
```

## How to delete them

This login cannot. With MinIO's root key: `mc rb --force <alias>/report-texts`, and then take the bucket and the login out of `ansible/roles/minio_server/defaults/main.yml`.

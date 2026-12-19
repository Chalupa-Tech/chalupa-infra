"""The Backfill Gaps panel's query, as Grafana would send it: gaps-panel-sql.py <symbol> <5m|1h|1d> <from> <to>."""
import json
import pathlib
import re
import sys

symbol, frequency, start, end = sys.argv[1:]
dashboard = pathlib.Path(__file__).parents[2] / "k8s/apps/schwab/go-schwab-feed/files/schwab-trading.json"
(panel,) = [p for p in json.loads(dashboard.read_text())["panels"] if "Backfill Gaps" in p["title"]]
(target,) = panel["targets"]
query = target["rawSql"].replace("$recon_freq", frequency).replace("$symbol", symbol)
query = re.sub(r"\$__timeFilter\(([\w.]+)\)", rf"\1 BETWEEN '{start}' AND '{end}'", query)
query = query.replace("$__timeFrom()", f"'{start}'").replace("$__timeTo()", f"'{end}'")
assert "$" not in query, query
print(query)

"""The Backfill Gaps panel's query, as Grafana would send it: gaps-panel-sql.py <symbol> <5m|1h|1d> <from> <to>."""

import json
import pathlib
import re
import sys

symbol, frequency, start, end = sys.argv[1:]
dashboard = pathlib.Path(__file__).parents[2] / "k8s/apps/schwab/go-schwab-feed/files/schwab-trading.json"
(panel,) = [p for p in json.loads(dashboard.read_text())["panels"] if "Backfill Gaps" in p["title"]]
(target,) = panel["targets"]
query = target["rawSql"]
# One read of candles without the dashboard's dates scans every stored bar, and the panel times out.
reads = re.findall(r"FROM candles (\w+) WHERE(.*?)(?=FROM candles|$)", query)
assert len(reads) == query.count("candles") == 9, "a read of candles this check does not know"
for alias, where in reads:
    assert f"$__timeFilter({alias}.time)" in where or f"{alias}.time BETWEEN $__timeFrom()" in where, (
        f"{alias} has no dates"
    )
query = query.replace("$recon_freq", frequency).replace("$symbol", symbol)
query = re.sub(r"\$__timeFilter\(([\w.]+)\)", rf"\1 BETWEEN '{start}' AND '{end}'", query)
query = query.replace("$__timeFrom()", f"'{start}'").replace("$__timeTo()", f"'{end}'")
assert "$" not in query, query
print(query)

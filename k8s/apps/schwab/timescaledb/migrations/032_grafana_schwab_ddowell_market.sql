-- The private Grafana organization's dashboard shows the account beside its market data, so its login also reads
-- the bars and the movers (data-boundaries phase 5; operator, 2026-12-19). The other way round stays closed: the main
-- organization's `grafana` login gains nothing here. Both tables came from Schwab, like the account itself.
-- A grant on a hypertable covers its existing and future chunks.
GRANT SELECT ON public.candles, public.movers TO grafana_schwab_ddowell;

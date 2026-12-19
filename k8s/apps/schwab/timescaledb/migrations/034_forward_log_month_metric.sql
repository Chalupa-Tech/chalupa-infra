-- The metrics exporter counts a month's recorded model rankings (market-data phase 45): alert
-- MonthlyRankingNotRecorded reads the count. CloudNativePG runs custom queries as pg_monitor, which reads no
-- application table. Only the two columns the count needs, of a table that takes free data only (018).
GRANT SELECT (period, book) ON public.forward_log_entries TO pg_monitor;
GRANT EXECUTE ON FUNCTION public.forward_log_first_open(text) TO pg_monitor;

-- The ranking rig reads FINRA's short interest as a model input (data-estate phase 3o; operator, 2026-12-25).
-- The table only, never finra_short_interest_latest: the rig takes the newest version known at the time it asks
-- about (016). received_at does not date the history, which one run loaded in December 2026: the rig counts a
-- settlement date's rows as public from the eighth business day after it, one day after FINRA publishes them.
SET LOCAL lock_timeout = '10s';
GRANT SELECT ON public.finra_short_interest TO rig_reader;

-- The ranking rig may read FINRA's short interest, for a model input that is being built (data-estate phase 3o; operator,
-- 2026-12-25). The table only, never finra_short_interest_latest: the rig reads no _latest view (016).
SET LOCAL lock_timeout = '10s';
GRANT SELECT ON public.finra_short_interest TO rig_reader;

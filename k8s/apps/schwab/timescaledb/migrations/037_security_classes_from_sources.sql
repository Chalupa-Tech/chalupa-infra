-- 49 securities take the class that Schwab and the SEC give them, in place, so they keep their ids (market-data phase 54a;
-- chalupa-brain workstreams/market-data/briefs/2026-12-phase-54b-fund-and-bdc-types.md). It goes with go-market-store's
-- LISTING_TYPES_FROM_SOURCES, in one change: from the next listing snapshot on these are typed adr, common or fund, and
-- assign_security_ids() (031, 041) gives a security that changes from one kind to another a new id.
--
-- 38 NYSE ADRs named "Common Stock" and 3 named as rights to shares become adr; BNS, preferred by its name, common; and 7
-- closed-end funds that hold preferred shares and say so in their names, fund. The other types that change (common to fund
-- or bdc, and anything from other) are one kind to the job and need nothing here.
--
-- It refuses the whole list when a row is not as it was measured, or when the facts that give its new class are not stored:
-- then the snapshot would not give that class either. Pause the id job before the merge and turn it on again only after
-- this file is recorded and the next snapshot is checked. It does not ask whether the job is paused: with the job on, this
-- file is what keeps the ids. scripts/timescaledb/undo-037-security-classes.sql puts the 49 back, and has the query for any
-- other security that would change kind (one first listed after 2026-12-21).
--
-- It does nothing on a database built anew (no securities yet; it runs there before 041), or where all 49 are done.
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';
DO $$
DECLARE
  bad text;
  n int;
  latest uuid;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.securities) THEN
    RETURN;
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('assign_security_ids', 0));
  CREATE TEMP TABLE fix (security_id bigint PRIMARY KEY, symbol text NOT NULL, was text NOT NULL, now text NOT NULL) ON COMMIT DROP;
  INSERT INTO fix VALUES
    (452, 'AKO.A', 'common', 'adr'), (453, 'AKO.B', 'common', 'adr'), (612, 'AMX', 'right', 'adr'), (885, 'ASR', 'common', 'adr'),
    (1215, 'BBVA', 'common', 'adr'), (1256, 'BCS', 'common', 'adr'), (1630, 'BNS', 'preferred', 'common'), (1667, 'BP', 'common', 'adr'),
    (2125, 'CCU', 'common', 'adr'), (2894, 'CYD', 'common', 'adr'), (3045, 'DEO', 'common', 'adr'), (3445, 'E', 'common', 'adr'),
    (3651, 'EMBJ', 'common', 'adr'), (4215, 'FFC', 'preferred', 'fund'), (4451, 'FMX', 'common', 'adr'), (4880, 'GGB', 'common', 'adr'),
    (5372, 'HDB', 'common', 'adr'), (5487, 'HMC', 'common', 'adr'), (5536, 'HPF', 'preferred', 'fund'), (5542, 'HPS', 'preferred', 'fund'),
    (5563, 'HSBC', 'common', 'adr'), (5778, 'IBN', 'common', 'adr'), (6036, 'ING', 'common', 'adr'), (6480, 'JPC', 'preferred', 'fund'),
    (6619, 'KEP', 'common', 'adr'), (6775, 'KT', 'common', 'adr'), (6883, 'LDP', 'preferred', 'fund'), (7815, 'MUFG', 'common', 'adr'),
    (8376, 'NVO', 'common', 'adr'), (8383, 'NVS', 'common', 'adr'), (9000, 'PFD', 'preferred', 'fund'), (9024, 'PFO', 'preferred', 'fund'),
    (9411, 'PSO', 'common', 'adr'), (9459, 'PUK', 'common', 'adr'), (9823, 'RDY', 'common', 'adr'), (9950, 'RIO', 'common', 'adr'),
    (9991, 'RLX', 'right', 'adr'), (10586, 'SID', 'common', 'adr'), (10653, 'SKM', 'common', 'adr'), (10813, 'SNN', 'common', 'adr'),
    (11021, 'SQM', 'common', 'adr'), (11118, 'STM', 'common', 'adr'), (11466, 'TGS', 'common', 'adr'), (11539, 'TKC', 'common', 'adr'),
    (11578, 'TM', 'common', 'adr'), (11871, 'TV', 'common', 'adr'), (12032, 'UMC', 'common', 'adr'), (12609, 'WDH', 'right', 'adr'),
    (12681, 'WIT', 'common', 'adr');
  IF (SELECT count(*) FROM fix f JOIN public.securities s USING (security_id) WHERE s.security_class = f.now) = (SELECT count(*) FROM fix) THEN
    RETURN;   -- a lost ledger runs this file again
  END IF;
  -- Read after this file, a run typed by name would give the 49 new ids. One typed by the sources already is as it should be.
  SELECT string_agg(DISTINCT c.snapshot_date::text, ', ') INTO bad
    FROM public.listing_snapshot_complete_runs c
   WHERE c.snapshot_date > coalesce((SELECT max(d.snapshot_date) FROM public.security_id_runs d), '-infinity'::date)
     AND EXISTS (SELECT 1 FROM public.listing_snapshots l JOIN fix f ON f.symbol = l.symbol
                  WHERE l.run_id = c.run_id AND l.source IN ('nasdaqlisted', 'otherlisted') AND l.security_class <> f.now);
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION '037: the id job has not read the listing of % yet, which is typed by name', bad
      USING HINT = 'Let the job read it first. If a later listing is typed by the sources already, do not: skip the date instead, SELECT public.assign_security_ids(NULL, jsonb_build_object(''skip'', ''YYYY-MM-DD'')).';
  END IF;
  SELECT c.run_id INTO latest FROM public.listing_snapshot_complete_runs c ORDER BY c.snapshot_date DESC, c.completed_at DESC, c.run_id LIMIT 1;
  -- Each is still the security, the class and the listed symbol it was measured as, and the facts that give its new class are stored.
  SELECT string_agg(f.symbol, ', ' ORDER BY f.symbol) INTO bad
    FROM fix f
    LEFT JOIN public.securities s ON s.security_id = f.security_id AND s.security_class = f.was
    LEFT JOIN public.security_symbols y ON y.security_id = f.security_id AND y.source = 'listing' AND y.symbol = f.symbol AND y.valid_to IS NULL
    LEFT JOIN LATERAL (SELECT t.asset_sub_type AS sub FROM public.schwab_asset_types t
                        WHERE t.symbol = f.symbol AND t.observed_at > now() - INTERVAL '7 days' ORDER BY t.observed_at DESC LIMIT 1) a ON true
    LEFT JOIN public.listing_snapshots e ON e.run_id = latest AND e.source = 'sec_company_tickers' AND e.symbol = replace(f.symbol, '.', '-')
   WHERE s.security_id IS NULL OR y.security_id IS NULL
      OR CASE f.now WHEN 'adr' THEN a.sub IN ('ADR', 'GDR')
                    WHEN 'fund' THEN a.sub = 'CEF' AND e.is_registered_fund
                    WHEN 'common' THEN a.sub = 'COE' AND NOT e.files_fund_forms END IS NOT TRUE;
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION '037: not as measured on 2026-12-21, measure again: %', bad;
  END IF;
  UPDATE public.securities s SET security_class = f.now FROM fix f WHERE f.security_id = s.security_id;
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n <> (SELECT count(*) FROM fix) THEN
    RAISE EXCEPTION '037: % rows corrected, not %', n, (SELECT count(*) FROM fix);
  END IF;
END $$;

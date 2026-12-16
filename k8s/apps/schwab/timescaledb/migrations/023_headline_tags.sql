-- Headline subject tags (news-signals phase 1p; chalupa-brain
-- workstreams/news-signals/briefs/2026-12-subject-filter-design.md, section 2).
--
-- go-event-feed's headline-tagger reads each Finnhub headline from stream EVENTS and writes, beside the
-- events row and never in place of it, whether the tagged company is named in the headline and a keyword
-- event type. One row per headline and method version; rows are never updated, and a new method version
-- adds rows beside the old ones. A row is keyed by what go-market-store copies from the message into events
-- (source, source_event_id, symbol, received_at, content_hash): two items of one poll can share all but the
-- hash, and the store keeps the first, so each tag stays with its own content. A message the store skipped
-- can still have a tag row, with no events row beside it. No retention policy: tags are kept as the
-- headlines are.

-- As in 015: refuse to adopt a table or view of these names that an application role made first.
DO $$
DECLARE
  bad text;
BEGIN
  SELECT string_agg(c.relname || ' owned by ' || r.rolname, ', ') INTO bad
    FROM pg_class c JOIN pg_roles r ON r.oid = c.relowner
   WHERE c.relnamespace = 'public'::regnamespace
     AND r.rolname <> current_user
     AND c.relname IN ('headline_tags', 'headlines_tagged', 'headline_tagger_names');
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION 'refusing to adopt relations not owned by %: %', current_user, bad;
  END IF;
END $$;

CREATE TABLE IF NOT EXISTS public.headline_tags (
  source               text        NOT NULL,
  source_event_id      text        NOT NULL,
  symbol               text        NOT NULL,
  received_at          timestamptz NOT NULL,   -- as in events
  content_hash         bytea       NOT NULL CHECK (length(content_hash) = 32),   -- as in events
  method               text        NOT NULL,   -- 'namematch'
  -- <method>-<n>, no leading zero: the number orders versions in headlines_tagged
  method_version       text        NOT NULL CHECK (method_version ~ '^[a-z]+-[1-9][0-9]{0,5}$'),
  subject_class        text        NOT NULL CHECK (subject_class IN ('about', 'not')),
  event_type           text        NOT NULL CHECK (event_type IN
                         ('results', 'guidance', 'deal', 'legal', 'management', 'product', 'analyst', 'regulatory', 'other')),
  event_type_validated boolean     NOT NULL,
  company_name         text,                   -- the listing name the match used; null: the list had none
  tagged_at            timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (source, source_event_id, symbol, received_at, content_hash, method_version),
  CONSTRAINT headline_tags_version_of_method CHECK (split_part(method_version, '-', 1) = method),
  CONSTRAINT headline_tags_type_needs_subject CHECK (subject_class = 'about' OR event_type = 'other')
);

-- Every current headline and its newest tag: the highest version number, and between two methods at one
-- number the later method name. Null tag columns: not tagged yet, or general news (no symbol, never tagged).
CREATE OR REPLACE VIEW public.headlines_tagged AS
SELECT e.event_id, e.received_at, e.known_at, e.published_at, e.source, e.source_event_id, e.symbol, e.payload,
       t.method, t.method_version, t.subject_class, t.event_type AS headline_type, t.event_type_validated,
       t.company_name, t.tagged_at
  FROM public.events_current e
  LEFT JOIN LATERAL (
    SELECT h.* FROM public.headline_tags h
     WHERE h.source = e.source AND h.source_event_id = e.source_event_id
       AND h.symbol = e.symbol AND h.received_at = e.received_at AND h.content_hash = e.content_hash
     ORDER BY split_part(h.method_version, '-', 2)::integer DESC, h.method_version DESC
     LIMIT 1
  ) t ON true
 WHERE e.source = 'finnhub' AND e.event_type = 'headline';

-- The company names the tagger matches on: each symbol's names, one a source spelling, from the newest
-- snapshot that lists it. listing_snapshots_latest holds a run of every date, so a renamed company or a
-- reused symbol would otherwise keep its old name. Thirty days back, so a delisted symbol still has a name
-- for a backlog and the read stays bounded.
CREATE OR REPLACE VIEW public.headline_tagger_names AS
SELECT DISTINCT s.symbol, s.name
  FROM (
    SELECT symbol, name, snapshot_date, max(snapshot_date) OVER (PARTITION BY symbol) AS last_listed
      FROM public.listing_snapshots_latest
     WHERE snapshot_date > current_date - 30
  ) s
 WHERE s.snapshot_date = s.last_listed AND s.name IS NOT NULL;   -- a nameless listing revives no older name

-- CloudNativePG's managed role `headline_tagger` (cluster.yaml) sets LOGIN, the connection limit and the
-- password; as in 015, this file creates the role without LOGIN if the reconcile has not yet.
DO $$ BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'headline_tagger') THEN
    CREATE ROLE headline_tagger NOLOGIN;
  END IF;
EXCEPTION WHEN duplicate_object OR unique_violation THEN
  NULL;
END $$;

-- It adds tags and reads the company names; nothing else. SELECT on its own table is what ON CONFLICT with
-- a named key needs.
GRANT SELECT, INSERT ON public.headline_tags TO headline_tagger;
GRANT SELECT ON public.headline_tagger_names TO headline_tagger;
-- 020's default privileges give the store every write on a new table; it never writes these.
REVOKE INSERT, UPDATE, DELETE ON public.headline_tags, public.headlines_tagged, public.headline_tagger_names
  FROM marketstore;
ALTER ROLE headline_tagger SET statement_timeout = '30s';

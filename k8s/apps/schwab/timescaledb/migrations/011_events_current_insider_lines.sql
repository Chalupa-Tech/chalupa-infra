-- market-data phase 21: insider trades are stored one row per line of a filing.
-- Before go-event-feed v0.4.0 every line of a filing shared source_event_id insider:<filing id>
-- (and a row without a filing id had a hash of seven fields), so the store kept one line per poll,
-- skipped the others as stale, and chained different lines as revisions of one another.
-- Those rows stay: rows are never updated or deleted.
-- Since v0.4.0 an insider id ends with the first 16 hex of the row's own content hash, then an
-- optional :<n> for a repeat; the part before may hold colons. The test below is looser than
-- go-event-feed's pollers.IsInsiderLineID (which rebuilds the id from the row): it can only take an
-- old row for a per-line one and leave it visible, never hide a per-line row.
-- events_current hides an older insider row only once a per-line row with the same source, symbol
-- and content exists,
-- so this file is safe whenever it runs: before the feed upgrade and the replay of the lost lines it
-- hides nothing, and a line seen only under an old id stays visible until it is stored per line.
-- The IN subquery does not refer to the outer row, so it runs once, as a hashed subplan.
CREATE OR REPLACE VIEW events_current AS
  SELECT e.* FROM events e
  WHERE NOT EXISTS (SELECT 1 FROM events n WHERE n.supersedes = e.event_id)
    AND NOT (
      e.event_type = 'insider_trade'
      AND e.source_event_id !~ ('^insider:.+:' || left(encode(e.content_hash, 'hex'), 16) || '(:[0-9]+)?$')
      AND (e.source, coalesce(e.symbol, ''), e.content_hash) IN (
        SELECT l.source, coalesce(l.symbol, ''), l.content_hash FROM events l
        WHERE l.event_type = 'insider_trade'
          AND l.source_event_id ~ ('^insider:.+:' || left(encode(l.content_hash, 'hex'), 16) || '(:[0-9]+)?$')
      )
    );

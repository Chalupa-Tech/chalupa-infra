-- market-data phase 21: insider trades are stored one row per line of a filing.
-- Before go-event-feed v0.4.0 every line of a filing shared source_event_id insider:<filing id>,
-- so the store kept one line per poll, skipped the others as stale, and chained different lines
-- as revisions of one another. Those rows stay (rows are never updated or deleted).
-- Every line they held was published again under insider:<filing id>:<line> before this file ran,
-- with the received_at the feed first saw it, so events_current hides the old rows.
-- An id without a line part has no ':' after the filing id; the ids of rows without a filing id
-- (insider:<SYM>:<hash>) already named one line and stay visible.
CREATE OR REPLACE VIEW events_current AS
  SELECT e.* FROM events e
  WHERE NOT EXISTS (SELECT 1 FROM events n WHERE n.supersedes = e.event_id)
    AND NOT (e.event_type = 'insider_trade' AND e.source_event_id ~ '^insider:[^:]+$');

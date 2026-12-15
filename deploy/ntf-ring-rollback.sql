-- Removes the store migrations of ringing, 20261211_arpokrat_ring_unique (patch 16) when it was applied and
-- 20261209_arpokrat_ring (patch 15), so that a binary without patch 15 starts on the database again. Run it with the
-- instance stopped, as the role that owns the server's schema:
--
--   psql -X -v ON_ERROR_STOP=1 -v schema=ntf_server -f ntf-ring-rollback.sql
--
-- The ring subscriptions are deleted first: without the column that marks them, the older binary would take them for
-- message subscriptions and send a ringing call as a message push. One transaction: nothing changes if a step fails.

\set ON_ERROR_STOP on
\if :{?schema}
\else
  \set schema ntf_server
\endif
BEGIN;
SET LOCAL search_path TO :"schema";
DELETE FROM subscriptions WHERE ring;
ALTER TABLE subscriptions DROP COLUMN ring;
DROP INDEX idx_tokens_push_provider_ring_token;
ALTER TABLE tokens DROP COLUMN ring_token, DROP COLUMN ring_invalid_reason;
DELETE FROM migrations WHERE name IN ('20261211_arpokrat_ring_unique', '20261209_arpokrat_ring');
COMMIT;

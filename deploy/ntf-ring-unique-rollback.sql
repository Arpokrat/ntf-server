-- Removes the store migration 20261211_arpokrat_ring_unique of patch 16, so that a binary with patch 15 and without
-- patch 16 starts on the database again. Run it with the instance stopped, as the role that owns the server's schema:
--
--   psql -X -v ON_ERROR_STOP=1 -v schema=ntf_server -f ntf-ring-unique-rollback.sql
--
-- The PushKit token index becomes the non-unique index of patch 15 again; no row is changed. One transaction.

\set ON_ERROR_STOP on
\if :{?schema}
\else
  \set schema ntf_server
\endif
BEGIN;
SET LOCAL search_path TO :"schema";
DROP INDEX idx_tokens_push_provider_ring_token;
CREATE INDEX idx_tokens_push_provider_ring_token ON tokens(push_provider, ring_token) WHERE ring_token IS NOT NULL;
DELETE FROM migrations WHERE name = '20261211_arpokrat_ring_unique';
COMMIT;

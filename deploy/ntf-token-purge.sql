-- Deletes the notification tokens of one ntf-server instance that can no longer receive a push or were never
-- verified, with their subscriptions and last notifications (ON DELETE CASCADE):
--
--   status INVALID…  (APNs reported the device token dead, or the topic wrong)   unused for at least 7 days
--   status EXPIRED                                                               unused for at least 7 days
--   status REGISTERED, NEW, CONFIRMED (never verified)                           unused for at least 48 hours
--   status ACTIVE, only when purge_active is on (on in the shipped purge.env)     unused for at least 180 days
--
--   psql -X -q -v ON_ERROR_STOP=1 -v schema=ntf_server -v purge_active=on -f ntf-token-purge.sql
--
-- Connection: the libpq environment (PGDATABASE, PGUSER, PGHOST…), as the role that owns the server's schema.
-- Output: one line per purged status with its count; no token identifier.
--
-- purge_active: on, off, or empty or absent (off). A value PostgreSQL does not read as a boolean stops the script before
-- anything is deleted. The client registers again by itself after an ACTIVE token is deleted, but only the next
-- time the app runs with its network (deploy/README.md, "Retention").
--
-- tokens.updated_at holds the UTC day of the token's last use by its client, in Unix seconds rounded down to a
-- multiple of 86400. A token is deleted only when the end of that day is at least the delay ago, so no token is
-- deleted before the full delay has passed: 7 to 8 days, 48 to 72 hours, 180 to 181 days after its last use, plus
-- the timer's interval. Rows without updated_at are kept.

\set ON_ERROR_STOP on
\if :{?schema}
\else
  \set schema ntf_server
\endif
\if :{?purge_active}
\else
  \set purge_active off
\endif

BEGIN;
-- The subscription triggers call the schema's own functions without a schema prefix.
SET LOCAL search_path TO :"schema";

WITH settings AS (
  SELECT floor(extract(epoch FROM now()))::bigint AS now_s,
         COALESCE(NULLIF(:'purge_active', '')::boolean, false) AS purge_active
),
purged AS (
  DELETE FROM tokens USING settings
  WHERE updated_at IS NOT NULL
    AND (
      ((status LIKE 'INVALID%' OR status = 'EXPIRED') AND updated_at + 86400 <= now_s - 7 * 86400)
      OR (status IN ('REGISTERED', 'NEW', 'CONFIRMED') AND updated_at + 86400 <= now_s - 48 * 3600)
      OR (purge_active AND status = 'ACTIVE' AND updated_at + 86400 <= now_s - 180 * 86400)
    )
  RETURNING status
)
SELECT status, count(*) AS purged FROM purged GROUP BY status ORDER BY status;

COMMIT;

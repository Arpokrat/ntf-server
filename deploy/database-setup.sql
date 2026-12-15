-- Creates the database of one ntf-server instance. Run once per instance, as a PostgreSQL superuser:
--
--   psql -X -v ON_ERROR_STOP=1 -v role=ntf -v db=ntf_server_store -f database-setup.sql
--
-- The role has no password: the server connects through the local socket with peer authentication, as the
-- system user of the same name. The schema must exist before the first start; the server creates its tables.

\set ON_ERROR_STOP on

CREATE ROLE :"role" LOGIN;
CREATE DATABASE :"db" OWNER :"role" ENCODING 'UTF8';
\connect :"db"
-- The server's migrations call public.digest(), which this extension provides; only a superuser can create it.
CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA public;
CREATE SCHEMA ntf_server AUTHORIZATION :"role";

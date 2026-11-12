#!/usr/bin/env bash
# Runs once on the first primary after initdb. $1 = libpq connection URL.
# Patroni runs this before its own role setup, so the replication roles are created here too
# (Patroni's later create-or-update step is idempotent).
set -euo pipefail
CONN=${1:?connection url required}

psql "$CONN" -v ON_ERROR_STOP=1 -X <<'SQL'
-- Keep plaintext passwords out of the server log, even if a statement fails.
SET log_statement = 'none';
SET log_min_error_statement = 'panic';
SET password_encryption = 'scram-sha-256';

-- Read secrets from the environment (not argv, which is visible in ps).
\getenv app_pw APP_PASSWORD
\getenv mig_pw MIGRATOR_PASSWORD
\getenv pgb_pw PGBOUNCER_AUTH_PASSWORD
\getenv mon_pw MONITOR_PASSWORD
\getenv repl_pw REPLICATION_PASSWORD
\getenv rew_pw REWIND_PASSWORD

-- Replication roles
CREATE ROLE replicator LOGIN REPLICATION PASSWORD :'repl_pw';
CREATE ROLE rewind     LOGIN PASSWORD :'rew_pw';

-- Application roles
CREATE ROLE app          LOGIN PASSWORD :'app_pw';
CREATE ROLE migrator     LOGIN PASSWORD :'mig_pw';
CREATE ROLE monitor      LOGIN PASSWORD :'mon_pw';
CREATE ROLE pgbouncer_auth LOGIN PASSWORD :'pgb_pw';
GRANT pg_monitor TO monitor;

-- Server-side timeouts live on the role (PgBouncer drops startup parameters).
ALTER ROLE app SET statement_timeout = '30s';
ALTER ROLE app SET lock_timeout = '5s';
ALTER ROLE app SET idle_in_transaction_session_timeout = '60s';

-- Application database and schema
CREATE DATABASE appdb OWNER migrator;
REVOKE ALL ON DATABASE appdb FROM PUBLIC;
GRANT CONNECT ON DATABASE appdb TO app, migrator, monitor, pgbouncer_auth;

-- pg_rewind support for the rewind role
GRANT EXECUTE ON FUNCTION pg_catalog.pg_ls_dir(text, boolean, boolean) TO rewind;
GRANT EXECUTE ON FUNCTION pg_catalog.pg_stat_file(text, boolean) TO rewind;
GRANT EXECUTE ON FUNCTION pg_catalog.pg_read_binary_file(text) TO rewind;
GRANT EXECUTE ON FUNCTION pg_catalog.pg_read_binary_file(text, bigint, bigint, boolean) TO rewind;

-- Objects inside appdb: schema grants + PgBouncer auth function.
\connect appdb
REVOKE ALL ON SCHEMA public FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO app, monitor;
GRANT ALL ON SCHEMA public TO migrator;
ALTER DEFAULT PRIVILEGES FOR ROLE migrator IN SCHEMA public
  GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO app;
ALTER DEFAULT PRIVILEGES FOR ROLE migrator IN SCHEMA public
  GRANT USAGE, SELECT ON SEQUENCES TO app;

CREATE SCHEMA pgbouncer AUTHORIZATION postgres;
CREATE FUNCTION pgbouncer.get_auth(p_usename text)
RETURNS TABLE(usename name, passwd text)
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog AS $$
  SELECT rolname, rolpassword FROM pg_authid
   WHERE rolname = p_usename AND rolname IN ('app', 'migrator')
$$;
REVOKE ALL ON FUNCTION pgbouncer.get_auth(text) FROM PUBLIC;
GRANT USAGE ON SCHEMA pgbouncer TO pgbouncer_auth;
GRANT EXECUTE ON FUNCTION pgbouncer.get_auth(text) TO pgbouncer_auth;
SQL

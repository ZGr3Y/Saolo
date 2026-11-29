#!/usr/bin/env bash
set -euo pipefail

# Executed automatically by the official Postgres entrypoint ONLY on first-time
# initialization of an empty data volume. Existing volumes are untouched.
psql -v ON_ERROR_STOP=1 \
    --username "$POSTGRES_USER" \
    --dbname "$POSTGRES_DB" \
    -v grafana_reader_password="${GRAFANA_READER_PASSWORD:-}" <<'EOSQL'
SELECT CASE
           WHEN :'grafana_reader_password' = ''
               THEN 'CREATE ROLE grafana_reader LOGIN'
           ELSE format('CREATE ROLE grafana_reader LOGIN PASSWORD %L', :'grafana_reader_password')
       END
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'grafana_reader')
\gexec

ALTER ROLE grafana_reader SET default_transaction_read_only = on;
ALTER ROLE grafana_reader SET statement_timeout = '10s';
ALTER ROLE grafana_reader SET idle_in_transaction_session_timeout = '30s';
EOSQL

#!/usr/bin/env bash
set -euo pipefail

# Executed automatically by the official Postgres entrypoint ONLY on first-time
# initialization of an empty data volume. Existing volumes are untouched.
psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" <<-EOSQL
    DO \$\$
    BEGIN
        IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'grafana_reader') THEN
            CREATE ROLE grafana_reader LOGIN PASSWORD '${GRAFANA_READER_PASSWORD}';
        END IF;
    END
    \$\$;
EOSQL

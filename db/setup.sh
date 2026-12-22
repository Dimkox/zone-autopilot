#!/bin/sh
# Базы и роли. Пароли каждый раз берутся из .env, поэтому смена пароля = правка .env и перезапуск.
set -eu
ensure() {
  psql -v ON_ERROR_STOP=1 -qAtX -d postgres -v r="$1" -v p="$2" -v d="$3" <<'SQL'
SELECT format('CREATE ROLE %I LOGIN', :'r') WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname=:'r') \gexec
SELECT format('ALTER ROLE %I PASSWORD %L', :'r', :'p') \gexec
SELECT format('CREATE DATABASE %I OWNER %I', :'d', :'r') WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname=:'d') \gexec
SELECT format('REVOKE CONNECT ON DATABASE %I FROM PUBLIC', :'d') \gexec
SQL
}
ensure optimizer "$OPT_DB_PASSWORD" optimizer
ensure n8n "$N8N_DB_PASSWORD" n8n
PGUSER=optimizer PGPASSWORD=$OPT_DB_PASSWORD PGDATABASE=optimizer sh "$(dirname "$0")/migrate.sh"

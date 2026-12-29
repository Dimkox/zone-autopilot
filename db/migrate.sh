#!/bin/sh
# Применяет новые миграции по порядку, каждую в своей транзакции. Повторный запуск безопасен.
# Ошибки подключения и SQL печатаются: без них падение выглядит как «база готова»
set -eu
DIR=$(cd "$(dirname "$0")/migrations" && pwd)
PSQL="psql -v ON_ERROR_STOP=1 -qAtX"
$PSQL -c "CREATE TABLE IF NOT EXISTS public.schema_migrations (name text PRIMARY KEY, applied_at timestamptz NOT NULL DEFAULT now())"
$PSQL -c "DO \$\$ BEGIN EXECUTE format('ALTER DATABASE %I SET timezone=%L', current_database(), 'Europe/Moscow'); END \$\$"
for f in "$DIR"/*.sql; do
  n=$(basename "$f")
  [ -n "$($PSQL -c "SELECT 1 FROM public.schema_migrations WHERE name='$n'")" ] && continue
  echo "миграция $n"
  $PSQL -1 -f "$f" -c "INSERT INTO public.schema_migrations(name) VALUES ('$n')"
done
echo "база готова"

#!/bin/sh
# Проверка ключей, затем запуск. SKIP_PREFLIGHT=1 пропускает проверку.
set -eu
cd "$(dirname "$0")/.."
[ -f .env ] || { sh scripts/init-env.sh; echo "Заполните .env и запустите снова."; exit 1; }
mkdir -p backups
if [ "${SKIP_PREFLIGHT:-0}" = 1 ]; then
  echo "ВНИМАНИЕ: SKIP_PREFLIGHT=1, ключи и настройки не проверены."
else
  docker compose run --rm --no-deps --entrypoint node n8n /project/scripts/preflight.js
fi
docker compose up -d --remove-orphans
echo "Запущено. Состояние: make status. Интерфейс n8n: http://127.0.0.1:$(sed -n 's/^N8N_PORT=//p' .env) (через ssh-туннель)."

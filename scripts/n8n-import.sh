#!/bin/sh
# Загрузка и публикация воркфлоу. Повторный запуск обновляет их из репозитория.
set -eu
R=${PROJECT_ROOT:-/project}; N=${N8N_BIN:-n8n}
$N import:credentials --input="$R/n8n/credentials/credentials.json"
$N import:workflow --separate --input="$R/n8n/workflows"
for f in "$R"/n8n/workflows/*.json; do
  id=$(sed -n 's/^  "id": "\([A-Za-z0-9]*\)".*/\1/p' "$f" | head -1)
  [ -n "$id" ] || { echo "нет id в $f"; exit 1; }
  $N publish:workflow --id="$id"
done
echo "воркфлоу загружены и опубликованы"

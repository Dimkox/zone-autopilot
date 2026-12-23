#!/bin/sh
# Создаёт .env из примера и генерирует внутренние пароли. Существующие значения не трогает.
set -eu
cd "$(dirname "$0")/.."
umask 077
[ -f .env ] || cp .env.example .env
chmod 600 .env
for k in POSTGRES_PASSWORD OPT_DB_PASSWORD N8N_DB_PASSWORD N8N_ENCRYPTION_KEY; do
  if grep -q "^$k=$" .env; then
    v=$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')
    sed "s/^$k=$/$k=$v/" .env > .env.tmp && cat .env.tmp > .env && rm .env.tmp
  fi
done
echo ".env готов. Осталось заполнить (из YouTarget и ReachEffect достаточно одной сети):"
for k in YOUTARGET_API_TOKEN YOUTARGET_CAMPAIGN_IDS REACHEFFECT_API_KEY REACHEFFECT_CAMPAIGN_IDS KEITARO_URL KEITARO_API_KEY TELEGRAM_BOT_TOKEN TELEGRAM_CHAT_ID; do
  grep -q "^$k=$" .env && echo "  $k" || true
done

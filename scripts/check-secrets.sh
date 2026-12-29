#!/bin/sh
# Ни одно значение из .env и ни один файл .env не должны попасть в git.
set -eu
cd "$(dirname "$0")/.."; bad=0
[ -z "$(git ls-files | grep -E '(^|/)\.env($|\.)' | grep -v '\.env\.example$')" ] || { echo "НЕТ: .env в git"; bad=1; }
grep -nE '^(YOUTARGET_API_TOKEN|REACHEFFECT_API_KEY|TRAFFICSTARS_REFRESH_TOKEN|KADAM_API_KEY|REMOBY_API_KEY|KEITARO_API_KEY|BINOM_API_KEY|TELEGRAM_BOT_TOKEN|POSTGRES_PASSWORD|OPT_DB_PASSWORD|N8N_DB_PASSWORD|N8N_ENCRYPTION_KEY)=.+' .env.example && { echo "НЕТ: ключ в .env.example"; bad=1; } || true
if [ -f .env ]; then
  for k in YOUTARGET_API_TOKEN REACHEFFECT_API_KEY TRAFFICSTARS_REFRESH_TOKEN KADAM_API_KEY REMOBY_API_KEY KEITARO_API_KEY BINOM_API_KEY TELEGRAM_BOT_TOKEN POSTGRES_PASSWORD OPT_DB_PASSWORD N8N_DB_PASSWORD N8N_ENCRYPTION_KEY; do
    v=$(sed -n "s/^$k=//p" .env); [ ${#v} -ge 8 ] || continue
    git grep -qF -- "$v" $(git rev-list --all 2>/dev/null) 2>/dev/null && { echo "НЕТ: $k найден в истории git"; bad=1; } || true
  done
fi
# типовые форматы ключей
git grep -nIE '[0-9]{8,10}:[A-Za-z0-9_-]{35}|/[0-9a-f]{7}/postback|gas_live_[A-Za-z0-9]{6}' -- . ':!scripts/check-secrets.sh' && { echo "НЕТ: похоже на ключ"; bad=1; } || true
[ $bad = 0 ] && echo "ключей в git нет"; exit $bad

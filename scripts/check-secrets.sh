#!/bin/sh
# Ни одно значение из .env и ни один файл .env не должны попасть в git.
# Сбой самой проверки останавливает её с ошибкой: «не смогли проверить» не значит «ключей нет».
# Найденные строки не печатаются, только файл и номер строки: в них может быть ключ.
set -eu
cd "$(dirname "$0")/.."; bad=0
fail() { echo "НЕТ: $1"; bad=1; }
# различаем «не найдено» (код 1) и ошибку поиска (любой другой код)
search() {  # $1 = команда поиска, остальное — её аргументы; $HITS = файл:строка
  rc=0; out=$("$@") || rc=$?
  if [ $rc = 0 ]; then HITS=$(printf '%s\n' "$out" | cut -d: -f1,2 | sort -u | head -20); return 0; fi
  if [ $rc != 1 ]; then echo "НЕТ: поиск завершился с кодом $rc"; exit 1; fi
  return 1
}
[ -z "$(git ls-files | grep -E '(^|/)\.env($|\.)' | grep -v '\.env\.example$')" ] || fail ".env в git"
# закрытые ключи и папка с доступом к серверу не остаются в репозитории, даже если .gitignore их уже не пропускает
[ -z "$(git ls-files | grep -E '(^|/)(server-access/|\.ssh/|id_rsa|id_dsa|id_ecdsa|id_ed25519)|\.(pem|key|ppk|p12|pfx)$')" ] || fail "в git лежит ключ или папка с ключами"
if search grep -qE '^(YOUTARGET_API_TOKEN|REACHEFFECT_API_KEY|TRAFFICSTARS_REFRESH_TOKEN|KADAM_API_KEY|REMOBY_API_KEY|KEITARO_API_KEY|BINOM_API_KEY|TELEGRAM_BOT_TOKEN|POSTGRES_PASSWORD|OPT_DB_PASSWORD|N8N_DB_PASSWORD|N8N_ENCRYPTION_KEY)=.+' .env.example; then fail "ключ в .env.example"; fi
KEYS="YOUTARGET_API_TOKEN REACHEFFECT_API_KEY TRAFFICSTARS_REFRESH_TOKEN KADAM_API_KEY REMOBY_API_KEY KEITARO_API_KEY BINOM_API_KEY TELEGRAM_BOT_TOKEN POSTGRES_PASSWORD OPT_DB_PASSWORD N8N_DB_PASSWORD N8N_ENCRYPTION_KEY"
if [ -f .env ]; then
  hist=$(mktemp) && trap 'rm -f "$hist"' EXIT
  # полный текст всех изменений во всех ветках: git grep по списку коммитов упирается в длину командной строки
  git log --all -p --no-color > "$hist"
  for k in $KEYS; do
    v=$(sed -n "s/^$k=//p" .env | tr -d '\r' | head -n 1)
    v=${v#\"}; v=${v%\"}; v=${v#\'}; v=${v%\'}
    [ ${#v} -ge 8 ] || continue
    # здесь HITS бесполезен (в файле истории нет имён), поэтому печатаем только имя ключа
    if search grep -qF -- "$v" "$hist"; then fail "$k найден в истории git"; fi
  done
fi
# типовые форматы ключей: Telegram, Keitaro postback, GetGoal, JWT, приватный ключ
for pattern in '[0-9]{8,10}:[A-Za-z0-9_-]{35}' '/[0-9a-f]{7}/postback' 'gas_live_[A-Za-z0-9]{6}' 'eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}' '-----BEGIN [A-Z ]*PRIVATE KEY-----'; do
  if search git grep -nIE -e "$pattern" -- . ':!scripts/check-secrets.sh'; then printf '   %s\n' "$HITS"; fail "похоже на ключ ($pattern)"; fi
done
[ $bad = 0 ] && echo "ключей в git нет"; exit $bad

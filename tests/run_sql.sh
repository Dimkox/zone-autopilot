#!/bin/sh
# Каждый файл проверяется на чистой базе. Подключение берётся из PG*-переменных.
set -eu
cd "$(dirname "$0")/.."; fail=0; total=0
for f in tests/sql/[0-9][0-9]_*.psql; do
  [ "$(basename "$f")" = "00_helpers.psql" ] && continue
  db=opt_test_$$
  psql -qAtX -d postgres -c "CREATE DATABASE $db"
  PGDATABASE=$db sh db/migrate.sh >/dev/null
  if ! PGDATABASE=$db psql -qAtX -v ON_ERROR_STOP=1 -f tests/sql/00_helpers.psql -f "$f" >/dev/null 2>/tmp/sqltest.$$; then echo "ОШИБКА в $f"; cat /tmp/sqltest.$$; fail=1; fi
  grep -E 'FAIL' /tmp/sqltest.$$ || true
  r=$(psql -qAtX -d $db -c "SELECT count(*) FILTER (WHERE ok)||'/'||count(*) FROM t.res"); [ "${r%/*}" = "${r#*/}" ] || fail=1
  echo "$(basename "$f"): $r"; total=$((total+${r%/*}))
  psql -qAtX -d postgres -c "DROP DATABASE $db"
done
rm -f /tmp/sqltest.$$; [ $fail = 0 ] && echo "SQL: все проверки прошли ($total)" || { echo "SQL: есть ошибки"; exit 1; }

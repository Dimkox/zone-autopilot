#!/bin/sh
# Временный Postgres для тестов без Docker. Печатает переменные подключения. Нужен PostgreSQL 16+.
set -eu
BIN=${PGBIN:-$(ls -d /usr/lib/postgresql/*/bin 2>/dev/null | tail -1)}
D=${TESTDB_DIR:-/tmp/zone-autopilot-pg}; P=${TESTDB_PORT:-5499}
run() { if [ "$(id -u)" = 0 ]; then su postgres -s /bin/sh -c "$1"; else sh -c "$1"; fi; }
case "${1:-start}" in
  start)
    if [ ! -d "$D/d" ]; then
      mkdir -p "$D"; [ "$(id -u)" = 0 ] && chown postgres "$D"
      run "$BIN/initdb -D $D/d -A trust -U postgres --locale=C.UTF-8 >/dev/null"
    fi
    run "$BIN/pg_ctl -D $D/d status >/dev/null" || run "$BIN/pg_ctl -D $D/d -o '-p $P -k $D' -l $D/log -w start >/dev/null"
    echo "export PGHOST=$D PGPORT=$P PGUSER=postgres";;
  stop) run "$BIN/pg_ctl -D $D/d -m fast stop >/dev/null" || true;;
esac

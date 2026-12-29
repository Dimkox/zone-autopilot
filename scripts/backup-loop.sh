#!/bin/sh
# Ежедневная копия базы решений. Файл получает имя копии только после проверки оглавления: битый архив не выглядит годным
set -u
while true; do
  f=/backups/optimizer-$(date +%F).dump
  if pg_dump -Fc -d optimizer -f "$f.tmp" && pg_restore --list "$f.tmp" >/dev/null 2>&1; then mv "$f.tmp" "$f"; echo "копия $f"; else rm -f "$f.tmp"; echo "копия не удалась"; fi
  find /backups -name 'optimizer-*.dump' -mtime +14 -delete
  sleep 86400
done

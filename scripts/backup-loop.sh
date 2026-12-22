#!/bin/sh
set -u
while true; do
  f=/backups/optimizer-$(date +%F).dump
  if pg_dump -Fc -d optimizer -f "$f.tmp"; then mv "$f.tmp" "$f"; echo "копия $f"; else rm -f "$f.tmp"; echo "копия не удалась"; fi
  find /backups -name 'optimizer-*.dump' -mtime +14 -delete
  sleep 86400
done

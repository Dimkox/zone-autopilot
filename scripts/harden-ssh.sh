#!/bin/sh
# Отключает вход по SSH по паролю: на сервер входят только по ключу. Идемпотентно. Запускать на хосте от root:
#   sh scripts/harden-ssh.sh
# Файл кладётся в sshd_config.d: sshd берёт первое значение параметра, а Include стоит в начале sshd_config,
# поэтому наша строка выигрывает у более поздних файлов (например, 50-cloud-init.conf с PasswordAuthentication yes).
set -eu
f=/etc/ssh/sshd_config.d/10-key-only.conf
body='# Вход только по ключу. Добавлено scripts/harden-ssh.sh
PasswordAuthentication no
KbdInteractiveAuthentication no'
before=$(sshd -T | awk '$1=="passwordauthentication"{print $2}')
if [ -f "$f" ] && [ "$(cat "$f")" = "$body" ]; then echo "$f: уже установлен"; else
  mkdir -p /etc/ssh/sshd_config.d
  printf '%s\n' "$body" > "$f"; chmod 644 "$f"; echo "$f: записан"
fi
sshd -t && echo "sshd -t: конфигурация корректна"
# reload, не restart: открытые сессии не рвутся
systemctl reload ssh 2>/dev/null || systemctl reload sshd
after=$(sshd -T | awk '$1=="passwordauthentication"{print $2}')
echo "passwordauthentication: $before -> $after"
[ "$after" = no ] || { echo "НЕ ВЫШЛО: вход по паролю всё ещё включён"; exit 1; }
echo "Сервер принимает только ключи. Проверка из другого окна: ssh -o PubkeyAuthentication=no root@СЕРВЕР должно ответить Permission denied (publickey)."

.PHONY: init up down status logs off shadow auto test test-e2e secrets diag chat-id
init:      ; @sh scripts/init-env.sh
up:        ; @sh scripts/up.sh
down:      ; docker compose down
status:    ; @sh scripts/ctl.sh status
diag:      ; @docker compose run --rm -T --no-deps --entrypoint node n8n /project/scripts/diag.js
chat-id:   ; @docker compose run --rm -T --no-deps --entrypoint node n8n /project/scripts/chat-id.js
logs:      ; docker compose logs --tail=100 -f n8n
off:       ; @sh scripts/ctl.sh off
shadow:    ; @sh scripts/ctl.sh shadow
auto:      ; @sh scripts/ctl.sh auto
secrets:   ; @sh scripts/check-secrets.sh
test: secrets ; node --test tests/unit/*.test.js && eval "$(sh scripts/testdb.sh start)" && sh tests/run_sql.sh
test-e2e:  ; eval "$$(sh scripts/testdb.sh start)"; node tests/e2e/run.js && node tests/e2e/server.js

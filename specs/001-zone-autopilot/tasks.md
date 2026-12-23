# Tasks: автопилот зон

## Phase 1: Setup
- [x] T001 Структура проекта, `.gitignore`, `.env.example`
- [x] T002 `db/setup.sh`, `db/migrate.sh`: роли, базы, повторяемые миграции (FR-013)

## Phase 2: Foundational
- [x] T003 `db/migrations/001_tables.sql`: таблицы и ограничения
- [x] T004 [P] `tests/run_sql.sh`, `tests/sql/00_helpers.psql`
- [x] T005 `db/migrations/002_ingest.sql`: конверсии, расход, настройки (FR-001, FR-002, FR-004)
- [x] T006 `db/migrations/003_stats.sql`: тест Пуассона, сводка зон, здоровье данных (FR-003, FR-007)

## Phase 3: US1, US3 (P1, P2)
- [x] T007 [US1] `tests/sql/02_decide.psql`
- [x] T008 [US1] `db/migrations/004_decide.sql`: отключение, источники, суточный лимит (FR-003, FR-006)
- [x] T009 [US3] там же: коэффициент (FR-005)

## Phase 4: US4 (P2)
- [x] T010 [US4] `tests/sql/03_apply.psql`
- [x] T011 [US4] `db/migrations/005_apply.sql`: очередь, пробная запись, контрольное чтение, предохранитель (FR-008)
- [x] T012 [US4] `004_decide.sql`: поздняя продажа, вторая попытка, ручные правки (FR-011)

## Phase 5: US2, US5 (P1, P2)
- [x] T013 [US2] `tests/sql/04_autopilot.psql`
- [x] T014 [US2] `db/migrations/006_autopilot.sql`: суточный цикл, остановка, возобновление (FR-007, FR-009)
- [x] T015 [US5] там же: калибровка (FR-010), самоконтроль и уведомления (FR-012), рубильник и откат (FR-014)

## Phase 6: n8n и запуск
- [x] T016 `n8n/workflows/10…90`, `n8n/credentials/credentials.json` (FR-001, FR-008, FR-012, FR-013)
- [x] T017 `docker-compose.yml`, `scripts/n8n-import.sh`, `scripts/up.sh`
- [x] T018 [P] `scripts/preflight.js`, `scripts/ctl.sh`, `scripts/backup-loop.sh` (FR-014)

## Phase 7: Проверка
- [x] T019 `tests/e2e/run.js`: полный цикл на настоящем n8n (SC-001, SC-005)
- [x] T020 `tests/e2e/server.js`: установка, расписание, обработчик ошибок, пульт
- [x] T021 `tests/sim/closed_loop.py`: 45 дней автономной работы (SC-002, SC-003)
- [x] T022 `scripts/check-secrets.sh` (SC-005)
- [ ] T023 Запуск `docker compose up` на сервере владельца: в среде разработки нет Docker
- [ ] T024 `scripts/preflight.js` с настоящими ключами

## Phase 8: 1.2.0
- [x] T025 `tests/sql/07_signals.psql`, `tests/sql/08_scale.psql`
- [x] T026 [US6] `db/migrations/010_signals.sql`: визиты и клики ленда (FR-020, FR-021), сверка расхода (FR-022)
- [x] T027 [US7] там же: контроль темпа трат (FR-023)
- [x] T028 [US8] там же: подъём ставки под потолком (FR-024)
- [x] T029 там же: защита расчёта от вложенных циклов (FR-025)
- [x] T030 `n8n/workflows/10`, `20`, `.env.example`, `scripts/preflight.js`, `diag.js`, `ctl.sh`
- [ ] T031 Отчёт Keitaro и смена ставки на настоящей кампании

## Phase 9: 1.2.1, issues #10–#12
- [x] T032 #10: `claim_calls`, `finish_decision` в `db/migrations/011_stale_queue.sql`, чтение ставки и лимита перед записью в `n8n/workflows/40-apply.json`
- [x] T033 #11: `pace_guard` там же
- [x] T034 #12: `tests/sql/07_signals.psql` не зависит от времени запуска
- [x] T035 Найдено рядом: подтверждение мелкой ставки, округление выше потолка, отключение по кликам после пришедшего лида, снижение потолка, расхождение ставки с `BASE_CPM`

## Phase 10: 1.3.0, ReachEffect
- [x] T036 `specs/001-zone-autopilot/contracts/reacheffect.md` по OpenAPI сети
- [x] T037 [US9] `tests/sql/09_reacheffect.psql`
- [x] T038 [US9] `db/migrations/012_reacheffect.sql` (FR-026…FR-029)
- [x] T039 [US9] `n8n/workflows/25-collect-reacheffect.json`, `45-apply-reacheffect.json` (FR-030), общие места в `10`, `20`, `40`
- [x] T040 `.env.example`, `docker-compose.yml`, `scripts/preflight.js`, `diag.js`, `ctl.sh`
- [x] T041 `tests/e2e/`: имитация ReachEffect, подключение второй сети к работающей базе
- [x] T042 `tests/sim/closed_loop.py`: вариант без ставок по источникам
- [ ] T043 Настоящий ключ и кампания ReachEffect

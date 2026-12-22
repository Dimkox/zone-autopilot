# Implementation Plan: автопилот зон

**Branch**: `001-zone-autopilot` | **Date**: 2026-12-22 | **Spec**: [spec.md](./spec.md)

## Summary
Решения считает Postgres, n8n переносит данные и выполняет вызовы. Один расчёт в сутки на кампанию, применение через очередь с контрольным чтением.

## Technical Context
**Language/Version**: SQL и PL/pgSQL (PostgreSQL 16), воркфлоу n8n 2.50.18, POSIX sh, Node.js из образа n8n
**Primary Dependencies**: `postgres:16-alpine`, `n8nio/n8n:2.50.18`
**Storage**: PostgreSQL, базы `optimizer` и `n8n` с отдельными ролями
**Testing**: psql-проверки, сквозной тест на настоящем n8n с имитацией API, замкнутая симуляция
**Target Platform**: Linux-сервер с Docker Compose
**Project Type**: автономный сервис
**Performance Goals**: расчёт кампании до минуты, до 100 решений за 10 минут
**Constraints**: ключи только в `.env`; интерфейс n8n только на 127.0.0.1
**Scale/Scope**: единицы кампаний, тысячи зон, сотни лидов в день

## Constitution Check

| Принцип | Как выполнен | Итог |
|---|---|---|
| I. Деньги важнее охвата | `CHECK (weight_max <= 1.0)`, бюджет и ставка кампании не меняются | да |
| II. Сомневаешься, не решай | `opt.health()` до расчёта | да |
| III. Статистика | `opt.kill_test()`, поля `spend, events, expected, p_value` | да |
| IV. Запись подтверждается | `claim_calls()` → PUT → GET → `finish_decision()` | да |
| V. Тест раньше кода | `tests/sql`, 127 проверок | да |
| VI. Ключи в .env | `scripts/check-secrets.sh`, проверка дампа n8n в сквозном тесте | да |
| VII. Бот не меняется | `ingest()`, `qual_log` | да |

## Project Structure

```text
db/migrations/   таблицы, загрузка, статистика, решения, применение, автопилот
n8n/workflows/   шесть воркфлоу
n8n/credentials/ ссылки на .env
scripts/         запуск, проверка ключей, пульт, копии
tests/           sql, e2e, sim
```

**Structure Decision**: один проект; граница проходит между логикой (SQL) и вводом-выводом (n8n).

## Complexity Tracking
Нарушений конституции нет.

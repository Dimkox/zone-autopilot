# Автопилот зон Implementation Plan

**Goal:** автономный оптимизатор зон YouTarget на Postgres и n8n.
**Architecture:** функции `opt.*` принимают все решения; шесть воркфлоу n8n загружают данные, применяют очередь и шлют уведомления.
**Tech Stack:** PostgreSQL 16, n8n 2.50.18, Docker Compose.
**Spec:** `docs/superpowers/specs/2026-12-22-zone-autopilot-design.md`

## Global Constraints
Принципы `.specify/memory/constitution.md`.

## Review Focus
1. Данные приходят не полностью или не по порядку.
2. Запись в сеть применилась частично.
3. Ноль событий у всех сразу.
4. Гонки между воркфлоу, стартующими в одну минуту.
5. Человек меняет что-то в кабинете одновременно с автоматом.

## Порядок
Каждый шаг: тест, убедиться, что падает, код, убедиться, что проходит. Список задач: `specs/001-zone-autopilot/tasks.md`.

## Verification before completion

| Утверждение | Команда |
|---|---|
| Логика верна | `make test` |
| Цикл работает на настоящем n8n | `node tests/e2e/run.js` |
| Установка и расписание работают | `node tests/e2e/server.js` |
| Ключей нет в git | `make secrets` |

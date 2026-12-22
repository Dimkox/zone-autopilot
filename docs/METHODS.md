# Как применены BMAD, Superpowers и Spec Kit

| Методология | Версия | Что взято | Где результат |
|---|---|---|---|
| [Spec Kit](https://github.com/github/spec-kit) | `b995071` | Конституция, спецификация, план, контракты, задачи, анализ согласованности | `.specify/`, `specs/001-zone-autopilot/` |
| [BMAD](https://github.com/bmad-code-org/BMAD-METHOD) | `466d382` | План `build-auto` без участия человека, матрица крайних случаев, линзы edge-case-hunter и verification-gap, журнал разбора находок | `docs/bmad/` |
| [Superpowers](https://github.com/obra/superpowers) | 7.1.0, `522986d` | Дизайн с вариантами, тест раньше кода, доказательство перед утверждением | `docs/superpowers/`, `tests/` |

Требования хранятся в одном месте, в `specs/001-zone-autopilot/`. Документы BMAD и Superpowers ссылаются на них, а не повторяют.

**Отступление от методик:** BMAD запускает рецензентов отдельными агентами. Здесь обе линзы пройдены в той же сессии, поэтому взгляд не полностью независимый.

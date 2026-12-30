# Контракт: Kadam Advertiser API v1

`Authorization: Bearer …`, база `https://partners.kadam.net/api/v1`. Источник: [OpenAPI-спецификация сети](https://partners.kadam.net/api-doc/openapi.json) («Kadam Advertiser API», версия 1.4.0), прочитана 30.12.2026; [статья справки Kadam](https://help.kadam.net/en/articles/16532684-api-advertisers). Кампании в базе с приставкой `kd`.

| Вызов | Когда | Что используется |
|---|---|---|
| `GET /me` | `make up`, `make diag` и каждый запуск сборщика | `data.id, balance, currency, timezone` |
| `GET /campaigns/{id}` | Каждый час | `data.cpType, name, bids, status, dayMoneyLimit, url` |
| `POST /stats/sites` | Каждый час, один день на запрос, `filters.timezone = 3` (Москва) | `data.rows[].macrosId, views, clicks, spending, isInBlackList, hasBid, bid`, `data.isHasNextPage` |
| `PUT /stats/sites/bids` | Ставка площадки кампании с оплатой за клик: не чаще раза в сутки на площадку, только в `auto` | `{campaignIds: [id], bids: [{zones: [N], bid: "0.0018"}]}` → `success, data.updatedCount` |
| `POST /stats/sites`, `filters.view = "bids"` | После каждой записи ставки, окно — последние 30 московских суток | Тот же отчёт, только площадки со своей ставкой: `rows[].macrosId, bid`. Ставка считается применённой, когда чтение показало её |

## На чём легко ошибиться

- **Модель оплаты — `cpType` карточки кампании**: 0 = CPC, 2 = CPM, 4 = CPA Target. Автопилот читает её из сети, в `.env` она не задаётся. Ставки он ведёт только для 0 и 2.
- **Ставка — в валюте аккаунта, без пересчёта.** Для аккаунта в USD это доллары за клик: `0.0015` значит $0,0015. Цели в `.env` заданы в USD, поэтому валюта аккаунта должна быть USD. Потолок сети — 500 RUB или 10 USD.
- **`bids` в карточке кампании — ставки по странам** (`[{bid, leadCost, countries}]`). Автопилот берёт самую высокую из них как ставку кампании.
- **Ставка площадки — текст:** число — своя ставка, `x1.5` — множитель ставки кампании, `0` — снять ставку. Множитель ставит человек, автопилот такие площадки не трогает.
- **Отчёт по площадкам — за одни сутки в поясе `filters.timezone`** (целое от −12 до 12). Сборщик передаёт 3 (Москва) и читает по одному дню на запрос.
- **Поля отчёта приходят строками** (`views`, `clicks`, `spending`), `hasBid` — логическое, `bid` — строка или `null`. Их разбирает `scripts/kadam.js`.
- `filters.view` принимает `all`, `blacklist` и `bids`. Последний возвращает только площадки со своей ставкой.

Никогда не вызываются: блокировка и разблокировка площадок (`/stats/sites/block`, `/unblock`), ставка кампании (`/campaigns/{id}/bid`), создание, изменение, остановка и удаление кампаний, финансы.

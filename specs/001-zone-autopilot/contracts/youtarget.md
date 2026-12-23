# Контракт: YouTarget API v2

`Authorization: Token …`, база `https://advert-cabinet.youtarget.com/api/v2`.

| Вызов | Когда | Что используется |
|---|---|---|
| `GET /selective_coeffs?campaign_id&date_from&date_to&currency_num=840&per_page=100&page` | Каждый час, один день на запрос | `items[].zone_id, imps, advspent, enabled, coeff, mode`, `page_info.has_next`, `is_editable`, `lock_reason` |
| `GET /selective_coeffs?…&search_term=ЗОНА` | После каждой записи | Те же поля |
| `PUT /selective_coeffs` | Ставка | `{campaign_id, zone_id, mode: "percent", coeff}` |
| `PUT /selective_coeffs/filter` | Отключить, вернуть | `{campaign_id, zone_id, enabled}` |
| `POST /stat/report/nested` | Каждый час, один день на запрос | `group_by: ["zone"]`, `metrics: ["bids","imps"]` → `items[].zone, bids`. Только чтение, необязателен |
| `POST /stat/report/nested` | Каждый час, 8 дней | `group_by: ["datetime"]`, `timestep: "day"`, `metrics: ["advspent"]`, `currency_num: 840` → `items[].datetime, advspent`. Только чтение, необязателен |
| `GET /campaigns/{id}/limits` | Каждый час | `limit_money_day`. Только чтение |
| `PUT /campaigns/{id}/cost_update` | Не чаще раза в сутки и только с `MAX_CPM` | `{cost}`. Непосредственно перед записью читаются `GET /campaigns/{id}` и `/limits`, после неё ставка проверяется через `GET /campaigns/{id}` |
| `POST /campaigns/{id}/rec_cost` | Только `make diag` | `rec_cost, min_cost, available_views`. Только чтение |
| `GET /campaigns/{id}` | Каждый час и после остановки | `cost, payment_model, optimization_type, is_running` |
| `POST /campaigns/batch/status` | Остановка, возобновление | `{ids: [id], status: "stop" \| "start"}` |

Никогда не вызываются: импорт CSV (сбрасывает не указанные зоны на 100%), `drop_coeffs`, `enable_all`, `status: "archive"`, изменение лимитов и таргетинга.

# Контракт: ReachEffect API v1

`Authorization: Bearer …`, база `https://panel.reacheffect.com/api/v1`. Источник: [справочник](https://panel.reacheffect.com/api/docs), прочитан 23.12.2026. Popunder в нём это `ad_type` 11 и вид кампании `ron`. Деньги в валюте аккаунта, основными единицами.

| Вызов | Когда | Право | Что используется |
|---|---|---|---|
| `GET /advertiser/stats?from&to&group_by=subid&metrics=views,clicks,paid&filter[campaign_id]&per_page=1000&page` | Каждый час, один день на запрос | `stats.read` | `rows[].subid, views, paid`, `totals.paid`, `timezone` |
| `GET /filters?type=subid_excl` | Каждый час и перед созданием списка | `tracking.read` | `data[].id, name` |
| `GET /filters/subid_excl/{id}` | Каждый час и после каждой записи | `tracking.read` | `items, items_decoded, is_active, ad_type, campaign_ids, applies_to` |
| `POST /filters` | Первое отключение в кампании | `tracking.write` | `{type: "subid_excl", name, ad_type, campaign_type: "ron", campaign_ids: [id], items: [источник]}` |
| `POST /filters/subid_excl/{id}/items` | Отключить | `tracking.write` | `{items: [источник]}` |
| `DELETE /filters/subid_excl/{id}/items/{источник}` | Вернуть, перепроверить | `tracking.write` | 404 значит, что источника в списке уже нет |
| `GET /campaigns/ron/{id}` | Каждый час, после остановки и запуска | `campaigns.read` | `is_active, is_paused, is_deleted, pending_state, selling_type, ad_type, use_daily_budget, daily_budget` |
| `GET /campaigns/ron/{id}/ads?per_page=100` | Каждый час, до и после смены ставки | `creatives.read` | `data[].id, isactive, bid_amount` |
| `PATCH /campaigns/ron/{id}/active` | Остановка, запуск | `campaigns.toggle` | `{active}` |
| `PATCH /campaigns/ron/{id}/bids` | Не чаще раза в сутки и только с `REACHEFFECT_MAX_CPM` | `campaigns.write` | `{mode: "set", value, ad_ids}` |
| `GET /account`, `/campaigns/ron/{id}/min-bid`, `/delivery` | Только `make up` и `make diag` | `account.read`, `campaigns.read` | Права ключа, минимальная ставка, почему нет показов |

## На чём легко ошибиться

- **Список без `campaign_ids` или с `ad_type: 0` блокирует источник во всех кампаниях кабинета.** Оба поля отправляются всегда, а привязка проверяется при каждом чтении.
- **`PATCH …/bids` без `ad_ids` меняет ставку всем объявлениям**, в том числе остановленным нулевой ставкой. Номера отправляются всегда.
- **`POST /campaigns/ron/{id}/buying/bid` не меняет цену рекламодателя**, хотя выглядит как коэффициент по источнику. Не вызывается.
- **`PUT …/zone-bids`** задаёт ставки по площадкам (`adzone`), а не по источникам, заменяет всю таблицу целиком и может быть закрыт для рекламодателя. Не вызывается.
- Сутки в отчёте идут по времени сети (`timezone`), а не по Москве.
- Номер источника может быть закодирован, но код постоянный и одинаковый в ссылке, отчёте и списке.
- Лимит 60 запросов в минуту на ключ: между запросами 1,1 секунды.

## Ссылка объявления

    https://TRACKER/ALIAS?external_id={tracking}&sub_id_1={subid}&sub_id_2=re{campaignid}&sub_id_3={adid}&cost={paid}

Никогда не вызываются: бюджет, пополнение, выплаты, удаление и создание кампаний, чужие списки.

# Контракт: Binom v2

Только чтение через Public API v1 (`/public/api/v1/*`), заголовок `api-key`.

## Переключение трекера

В `.env`:
- `TRACKER=binom` (по умолчанию `keitaro`)
- `BINOM_URL=https://tracker.example.com`
- `BINOM_API_KEY=...`
- `BINOM_ZONE_TOKEN=token_1` — группировка токена, куда рекламная сеть передаёт зону (`{zone_id}` / `{subid}`)
- `BINOM_CAMPAIGN_TOKEN=token_2` — токен с ID кампании рекламной сети (необязательно, если задан `BINOM_CAMPAIGN_MAP`)
- `BINOM_CAMPAIGN_MAP=1855:86690,1900:re458518` — явное соответствие `<binom_campaign_id>:<ad_network_campaign_id>`. Если пусто, автопилот читает список активных кампаний из `GET /public/api/v1/info/campaign`.

## Запросы

1. **Список кампаний**: `GET /public/api/v1/info/campaign` — используется для проверки ключа и автообнаружения активных кампаний.
2. **Конверсии**: `GET /public/api/v1/conversion/list?datePreset=custom_time&dateFrom=YYYY-MM-DD%2000:00:00&dateTo=YYYY-MM-DD%2023:59:59&limit=500&offset=0`. Строки нормализуются в формат `opt.ingest_batch` (`conversion_id, sub_id, status, click_datetime, postback_datetime, revenue`, зона и кампания).
3. **Визиты и клики ленда**: `GET /public/api/v1/report/campaign?datePreset=custom_time&dateFrom=DAY%2000:00:00&dateTo=DAY%2023:59:59&timezone=Europe/Moscow&sortColumn=clicks&sortType=desc&ids[]=ID&groupings[]=token_1&limit=50000&offset=0`. Поля `clicks`, `lander_clicks` (→ `lp_clicks`), `bots` передаются в `opt.load_visits`.

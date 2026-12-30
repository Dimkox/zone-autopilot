-- 028: модель оплаты кампании из сети и данные для ставок по CPC. До этой миграции автопилот умел только CPM.
-- Модель оплаты приносит карточка сети (ReachEffect: selling_type, 0 = CPC, 1 = CPM; Kadam: cpType, 0 = CPC),
-- она хранится в campaign_cfg.net_pay_model. В .env модель не задаётся и не угадывается.
-- Сутки везде московские (GMT+3), как в 027_msk_day: Kadam отдаёт отчёт по поясу +3, TrafficStars делится по часам.
-- ReachEffect оставляет свои сутки (у его API нет ни часов, ни пояса): эти строки zone_spend сдвинуты не больше чем на сутки.
-- Здесь только чтение и настройки. Решения по CPC и запись ставок в Kadam — миграция 029.
SET search_path = opt, public;

-- Правка тела функции на месте. pg_temp живёт до конца сеанса, поэтому определяется в каждой миграции заново
CREATE FUNCTION pg_temp.patch(f text, a text, b text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE src text := pg_get_functiondef(f::regprocedure);
BEGIN
  IF position(a IN src)=0 THEN RAISE EXCEPTION '%: не найдено «%»', f, a; END IF;
  EXECUTE replace(src,a,b);
END $$;

-- ===== 1. Схема ==============================================================================================
ALTER TABLE zone_spend ADD COLUMN clicks bigint NOT NULL DEFAULT 0 CHECK (clicks >= 0);   -- клики сети по зоне за московские сутки
ALTER TABLE ts_spot_day_utc ADD COLUMN clicks bigint NOT NULL DEFAULT 0;                   -- клики площадки за сутки UTC из отчёта by-spot
ALTER TABLE campaign_cfg ADD COLUMN min_bid float8 CHECK (min_bid >= 0);                  -- минимум ставки сети; NULL = неизвестен
ALTER TABLE campaign_cfg
  ADD COLUMN cpc_window_days          int    NOT NULL DEFAULT 14   CHECK (cpc_window_days > 0),            -- полные московские сутки для CR
  ADD COLUMN cpc_min_clicks           int    NOT NULL DEFAULT 50   CHECK (cpc_min_clicks > 0),             -- меньше кликов у зоны: ставку не трогаем
  ADD COLUMN cpc_min_campaign_clicks  int    NOT NULL DEFAULT 200  CHECK (cpc_min_campaign_clicks > 0),   -- то же для ставки кампании
  ADD COLUMN cpc_prior_clicks         int    NOT NULL DEFAULT 100  CHECK (cpc_prior_clicks > 0),           -- априорные клики сглаживания
  ADD COLUMN cpc_prior_cr             float8 NOT NULL DEFAULT 0.05 CHECK (cpc_prior_cr > 0 AND cpc_prior_cr < 1),  -- априорный CR кампании
  ADD COLUMN cpc_step                 float8 NOT NULL DEFAULT 0.2  CHECK (cpc_step > 0 AND cpc_step < 1),   -- шаг за сутки
  ADD COLUMN cpc_min_change           float8 NOT NULL DEFAULT 0.05 CHECK (cpc_min_change > 0 AND cpc_min_change < 1);  -- меньше: ставку не трогаем

-- решение «ставка площадки» (Kadam, CPC): bid остаётся ставкой кампании (ReachEffect, YouTarget)
ALTER TABLE decision DROP CONSTRAINT decision_action_check;
ALTER TABLE decision ADD CONSTRAINT decision_action_check CHECK (action IN ('kill','restore','retest','weight','pause','resume','bid','site_bid'));

-- ===== 2. Помощники ==========================================================================================
-- Кампания с оплатой за клик. Пока карточка не прочитана, модель неизвестна и кампания считается CPM, как раньше
CREATE FUNCTION is_cpc(p_model text) RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT upper(coalesce(p_model,'')) = 'CPC' $$;
-- Пояс суток один для всех сетей — Москва (GMT+3), как в 027_msk_day
CREATE FUNCTION day_tz() RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT 'Europe/Moscow'::text $$;
-- Начало суток по Москве
CREATE FUNCTION msk_start(d date) RETURNS timestamptz LANGUAGE sql IMMUTABLE AS $$ SELECT d::timestamp AT TIME ZONE 'Europe/Moscow' $$;
-- Сегодняшние сутки по Москве
CREATE FUNCTION msk_today() RETURNS date LANGUAGE sql STABLE AS $$ SELECT (now() AT TIME ZONE opt.day_tz())::date $$;
-- Имена настроек .env ставки и потолка этой кампании: для CPC свои переменные
CREATE FUNCTION bid_var(p_network text, p_model text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE p_network
    WHEN 'reacheffect' THEN CASE WHEN opt.is_cpc(p_model) THEN 'REACHEFFECT_BASE_CPC' ELSE 'REACHEFFECT_BASE_CPM' END
    WHEN 'trafficstars' THEN 'TRAFFICSTARS_BASE_CPM'
    WHEN 'kadam' THEN CASE WHEN opt.is_cpc(p_model) THEN 'KADAM_BASE_CPC' ELSE 'KADAM_BASE_CPM' END
    WHEN 'remoby' THEN 'REMOBY_BASE_CPM' ELSE 'BASE_CPM' END
$$;
CREATE FUNCTION cap_var(p_network text, p_model text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE p_network
    WHEN 'reacheffect' THEN CASE WHEN opt.is_cpc(p_model) THEN 'REACHEFFECT_MAX_CPC' ELSE 'REACHEFFECT_MAX_CPM' END
    WHEN 'trafficstars' THEN 'TRAFFICSTARS_MAX_CPM'
    WHEN 'kadam' THEN CASE WHEN opt.is_cpc(p_model) THEN 'KADAM_MAX_CPC' ELSE 'KADAM_MAX_CPM' END
    WHEN 'remoby' THEN 'REMOBY_MAX_CPM' ELSE 'MAX_CPM' END
$$;
-- Страны кампании ReachEffect из карточки: массив кодов или строка
CREATE FUNCTION re_countries(p jsonb) RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE jsonb_typeof(p)
    WHEN 'array' THEN (SELECT string_agg(upper(coalesce(x->>'code', x #>> '{}')), ',' ORDER BY upper(coalesce(x->>'code', x #>> '{}'))) FROM jsonb_array_elements(p) x)
    WHEN 'string' THEN nullif(upper(trim(p #>> '{}')), '') END
$$;

-- Сглаженный CR: (лиды + априорный CR × априорные клики) / (клики + априорные клики).
-- Для зоны априорный CR — это CR кампании: пока у зоны мало кликов, её ставка следует за кампанией
CREATE FUNCTION cpc_smooth(p_clicks float8, p_leads float8, p_prior_cr float8, p_prior_clicks float8) RETURNS float8
LANGUAGE sql IMMUTABLE AS $$
  SELECT (greatest(coalesce(p_leads,0),0) + p_prior_cr * p_prior_clicks) / (greatest(coalesce(p_clicks,0),0) + p_prior_clicks)
$$;

-- Новая ставка по цели. bid = NULL, когда ставку менять не нужно; why говорит почему.
-- p_cur — нынешняя ставка (для площадки без своей ставки это ставка кампании), p_want — цель (CPL × CR),
-- p_min — минимум сети (NULL = неизвестен), p_max — MAX_CPC (NULL = потолка нет, ставку не трогаем),
-- p_moved — ставку уже меняли сегодня, p_decimals — точность ставки сети (ReachEffect хранит целые центы).
CREATE FUNCTION cpc_plan(p_cur float8, p_want float8, p_min float8, p_max float8, p_moved boolean, p_min_change float8, p_step float8, p_decimals int,
                        OUT bid float8, OUT why text) RETURNS record LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
  cur numeric := p_cur::numeric; want numeric; lo numeric; hi numeric; over boolean;
  unit numeric := power(10::numeric, -p_decimals); floor_ numeric := coalesce(p_min,0)::numeric; cap numeric := p_max::numeric;
BEGIN
  IF p_cur IS NULL OR p_cur <= 0 THEN why := 'нет нынешней ставки'; RETURN; END IF;
  IF p_max IS NULL OR p_max <= 0 THEN why := 'потолок MAX_CPC не задан'; RETURN; END IF;
  IF p_moved THEN why := 'ставку уже меняли сегодня'; RETURN; END IF;
  -- минимум сети выше потолка владельца: между ними нет ставки, решение за человеком
  IF floor_ > cap THEN why := format('минимум сети %s выше потолка MAX_CPC %s', p_min, p_max); RETURN; END IF;
  -- вниз округляем: ставка никогда не выше цели
  want := trunc(least(greatest(p_want::numeric, floor_), cap), p_decimals);
  IF want <= 0 THEN why := 'ставка по цели 0'; RETURN; END IF;
  -- ставка выше потолка владельца опускается до потолка сразу, без плавного шага: потолок важнее плавности,
  -- как и у CPM (enforce_cap). Допуск тот же — 0,5%
  over := cur > cap*1.005;
  IF NOT over AND abs(want/cur - 1) < p_min_change THEN why := 'ставка уже у цели'; RETURN; END IF;
  -- шаг: ниже не больше чем на p_step (округление вверх) и выше не больше чем на p_step (округление вниз)
  lo := ceil(cur*(1-p_step::numeric)/unit)*unit; hi := trunc(cur*(1+p_step::numeric)/unit)*unit;
  IF over THEN lo := least(lo, trunc(cap, p_decimals)); END IF;
  bid := least(greatest(want, lo), hi)::float8;
  IF abs(bid/p_cur - 1) < 1e-9 THEN bid := NULL; why := 'ставка уже у цели'; END IF;
END $$;

-- Клики сети и регистрации трекера кампании за последние cpc_window_days полных московских суток.
-- Клики — из zone_spend (stat_date = московские сутки), лиды — по времени клика в московских сутках, как и сам трекер.
-- Лид = событие message (для преролла это регистрация reg). Подозрительные лиды (025) не считаются. Расход и продажи — для отчёта.
CREATE FUNCTION cpc_basis(p_campaign text)
RETURNS TABLE (clicks float8, leads float8, sales float8, suspicious bigint, spend float8, cr float8)
LANGUAGE sql STABLE SET enable_nestloop = off SET jit = off AS $$
  WITH w AS (SELECT c.*, opt.msk_today() AS d1 FROM opt.campaign_cfg c WHERE c.campaign_id=p_campaign),
  k AS (SELECT coalesce(sum(s.clicks),0)::float8 AS clicks, coalesce(sum(s.spend),0)::float8 AS spend
        FROM opt.zone_spend s, w WHERE s.campaign_id=w.campaign_id AND s.stat_date >= w.d1 - w.cpc_window_days AND s.stat_date < w.d1),
  l AS (SELECT (count(DISTINCT e.subid) FILTER (WHERE e.type='message'))::float8 AS leads, (count(DISTINCT e.subid) FILTER (WHERE e.type='sale'))::float8 AS sales
        FROM opt.click k JOIN opt.event e USING (subid), w
        WHERE k.campaign_id=w.campaign_id
          AND k.clicked_at >= opt.msk_start(w.d1 - w.cpc_window_days) AND k.clicked_at < opt.msk_start(w.d1)
          AND NOT EXISTS (SELECT 1 FROM opt.binom_lead b WHERE b.click_id=k.subid AND b.is_suspicious)),
  s AS (SELECT count(DISTINCT k.subid)::bigint AS n FROM opt.click k JOIN opt.event e USING (subid), w
        WHERE k.campaign_id=w.campaign_id AND e.type='message'
          AND k.clicked_at >= opt.msk_start(w.d1 - w.cpc_window_days) AND k.clicked_at < opt.msk_start(w.d1)
          AND EXISTS (SELECT 1 FROM opt.binom_lead b WHERE b.click_id=k.subid AND b.is_suspicious))
  SELECT k.clicks, l.leads, l.sales, s.n, k.spend, opt.cpc_smooth(k.clicks, l.leads, w.cpc_prior_cr, w.cpc_prior_clicks) FROM w, k, l, s
$$;

-- То же по каждой зоне: одной выборкой, а не по функции на зону (иначе на тысячах зон расчёт идёт часами)
CREATE FUNCTION cpc_zone_basis(p_campaign text)
RETURNS TABLE (zone_id text, clicks float8, leads float8, spend float8)
LANGUAGE sql STABLE SET enable_nestloop = off SET jit = off AS $$
  WITH w AS (SELECT c.*, opt.msk_today() AS d1 FROM opt.campaign_cfg c WHERE c.campaign_id=p_campaign),
  k AS MATERIALIZED (SELECT s.zone_id, coalesce(sum(s.clicks),0)::float8 AS clicks, coalesce(sum(s.spend),0)::float8 AS spend
        FROM opt.zone_spend s, w WHERE s.campaign_id=w.campaign_id AND s.stat_date >= w.d1 - w.cpc_window_days AND s.stat_date < w.d1 AND s.zone_id<>''
        GROUP BY 1),
  l AS MATERIALIZED (SELECT k.zone_id, (count(DISTINCT e.subid) FILTER (WHERE e.type='message'))::float8 AS leads
        FROM opt.click k JOIN opt.event e USING (subid), w
        WHERE k.campaign_id=w.campaign_id
          AND k.clicked_at >= opt.msk_start(w.d1 - w.cpc_window_days) AND k.clicked_at < opt.msk_start(w.d1)
          AND NOT EXISTS (SELECT 1 FROM opt.binom_lead b WHERE b.click_id=k.subid AND b.is_suspicious)
        GROUP BY 1)
  SELECT k.zone_id, k.clicks, coalesce(l.leads,0), k.spend FROM k LEFT JOIN l USING (zone_id)
$$;

-- ===== 3. Сбор: клики, модель оплаты, минимум, ставки площадок =================================================
SELECT pg_temp.patch('opt.load_re_spend(text,date,jsonb)', $a$  INSERT INTO opt.zone_spend(campaign_id,zone_id,stat_date,impressions,spend)
  SELECT p_campaign, trim(coalesce(x->>'subid','')), p_day, sum(greatest((x->>'views')::numeric,0))::bigint, sum(greatest((x->>'paid')::numeric,0))
  FROM jsonb_array_elements(CASE jsonb_typeof(p->'rows') WHEN 'array' THEN p->'rows' ELSE '[]' END) x GROUP BY 2
  ON CONFLICT (campaign_id,zone_id,stat_date) DO UPDATE SET impressions=excluded.impressions, spend=excluded.spend, loaded_at=now();$a$,
  $b$  INSERT INTO opt.zone_spend(campaign_id,zone_id,stat_date,impressions,spend,clicks)
  SELECT p_campaign, trim(coalesce(x->>'subid','')), p_day, sum(greatest((x->>'views')::numeric,0))::bigint, sum(greatest((x->>'paid')::numeric,0)),
         coalesce(sum((x->>'clicks')::bigint) FILTER (WHERE coalesce(x->>'clicks','') ~ '^[0-9]+$'),0)
  FROM jsonb_array_elements(CASE jsonb_typeof(p->'rows') WHEN 'array' THEN p->'rows' ELSE '[]' END) x GROUP BY 2
  ON CONFLICT (campaign_id,zone_id,stat_date) DO UPDATE SET impressions=excluded.impressions, spend=excluded.spend, clicks=excluded.clicks, loaded_at=now();$b$);

SELECT pg_temp.patch('opt.load_kd_spend(text,date,jsonb)', $a$  INSERT INTO opt.zone_spend(campaign_id, zone_id, stat_date, impressions, spend)
  SELECT p_campaign, z, p_day, sum(views)::bigint, sum(sp)
  FROM (
    SELECT trim(coalesce(x->>'macrosId', x->>'site_id', '')) AS z,
           greatest(coalesce(opt.kd_num(x->>'views'), 0), 0) AS views,$a$,
  $b$  INSERT INTO opt.zone_spend(campaign_id, zone_id, stat_date, impressions, spend, clicks)
  SELECT p_campaign, z, p_day, sum(views)::bigint, sum(sp), sum(clk)
  FROM (
    SELECT trim(coalesce(x->>'macrosId', x->>'site_id', '')) AS z,
           greatest(coalesce(opt.kd_num(x->>'views'), 0), 0) AS views,
           greatest(coalesce(opt.kd_num(x->>'clicks'), 0), 0) AS clk,$b$);
-- своя ставка площадки из отчёта (bid, hasBid): для CPC хранится в zone_net.coeff_raw с bid_mode='cpc'
SELECT pg_temp.patch('opt.load_kd_spend(text,date,jsonb)', $a$  -- площадки из чёрного списка Kadam: только отмечаем, ничего не меняем
  INSERT INTO opt.zone_net(campaign_id, zone_id, enabled, coeff_raw, bid_mode)
  SELECT p_campaign, z, bool_and(NOT bl), 1, 'percent'
  FROM (
    SELECT trim(coalesce(x->>'macrosId','')) AS z, coalesce((x->>'isInBlackList')::boolean, false) AS bl
    FROM jsonb_array_elements(rows) x
  ) q WHERE z <> ''
  GROUP BY z
  ON CONFLICT (campaign_id, zone_id) DO UPDATE SET enabled=excluded.enabled, coeff_raw=1, bid_mode='percent', seen_at=now();$a$,
  $b$  -- площадки: отметка чёрного списка и (для CPC) ставка площадки из отчёта. hasBid = false или bid = 0: своей ставки нет,
  -- тогда действует ставка кампании. Множитель ("x1.5") ставит человек: такую площадку автопилот не трогает (bid_mode = cpcx)
  INSERT INTO opt.zone_net(campaign_id, zone_id, enabled, coeff_raw, bid_mode)
  SELECT p_campaign, z, bool_and(NOT bl),
         CASE WHEN upper(coalesce(model,''))='CPC' THEN max(sb) ELSE 1 END,
         CASE WHEN upper(coalesce(model,''))<>'CPC' THEN 'percent' WHEN bool_or(mult) THEN 'cpcx' ELSE 'cpc' END
  FROM (
    SELECT trim(coalesce(x->>'macrosId','')) AS z, coalesce((x->>'isInBlackList')::boolean, false) AS bl,
           lower(trim(coalesce(x->>'bid',''))) ~ '^x' AS mult,
           CASE WHEN coalesce(x->>'hasBid','') IN ('false','0') OR lower(trim(coalesce(x->>'bid',''))) ~ '^x' THEN NULL
                WHEN trim(coalesce(x->>'bid','')) ~ '^[0-9]+([.][0-9]+)?$' THEN nullif(trim(x->>'bid')::numeric,0) END AS sb
    FROM jsonb_array_elements(rows) x
  ) q WHERE z <> ''
  GROUP BY z
  ON CONFLICT (campaign_id, zone_id) DO UPDATE SET enabled=excluded.enabled, coeff_raw=excluded.coeff_raw, bid_mode=excluded.bid_mode, seen_at=now();$b$);

SELECT pg_temp.patch('opt.load_kd_campaign_015(text,jsonb,text)', $a$  IF pm IS NOT NULL THEN UPDATE opt.campaign_cfg SET net_pay_model=pm WHERE campaign_id=p_campaign; END IF;$a$,
  $b$  IF pm IS NOT NULL THEN UPDATE opt.campaign_cfg SET net_pay_model=pm, net_name=nullif(d->>'name','') WHERE campaign_id=p_campaign; END IF;$b$);
-- модель оплаты и имя записываются до чтения ставки: сообщение о чужой единице ставки называет переменную своей модели.
-- По имени узнаётся гео (…-us-mob), когда стран кампании в .env нет
SELECT pg_temp.patch('opt.load_kd_campaign_015(text,jsonb,text)', $a$  IF jsonb_typeof(d->'bids') = 'array' THEN
    SELECT x->>'bid' INTO bid FROM jsonb_array_elements(d->'bids') x WHERE x->>'bid' ~ '^[0-9]+([.][0-9]+)?$' ORDER BY (x->>'bid')::numeric DESC LIMIT 1;$a$,
  $b$  pm := CASE d->>'cpType' WHEN '0' THEN 'CPC' WHEN '2' THEN 'CPM' WHEN '4' THEN 'CPA Target' END;
  IF pm IS NOT NULL THEN UPDATE opt.campaign_cfg SET net_pay_model=pm, net_name=nullif(d->>'name','') WHERE campaign_id=p_campaign; END IF;
  IF jsonb_typeof(d->'bids') = 'array' THEN
    SELECT x->>'bid' INTO bid FROM jsonb_array_elements(d->'bids') x WHERE x->>'bid' ~ '^[0-9]+([.][0-9]+)?$' ORDER BY (x->>'bid')::numeric DESC LIMIT 1;$b$);

-- ReachEffect: selling_type 0 = CPC, 1 = CPM, 2+ = оплата за действие (CPA, SmartCPA). После создания кампании модель не меняется
SELECT pg_temp.patch('opt.load_re_campaign(text,jsonb,jsonb)', $a$    IF p_card->>'selling_type' <> '1' THEN PERFORM opt.notify('alert','optim:'||p_campaign||':'||current_date,
      format('Кампания %s: оплата не по CPM (тип %s). Автопилот рассчитан на CPM, поменяйте оплату в кабинете.',p_campaign,p_card->>'selling_type')); END IF;$a$,
  $b$    -- CPA и SmartCPA сами меняют ставку: с ними автопилот спорил бы с сетью
    IF p_card->>'selling_type' IS NOT NULL AND p_card->>'selling_type' NOT IN ('0','1') THEN PERFORM opt.notify('alert','optim:'||p_campaign||':'||current_date,
      format('Кампания %s: оплата не по CPM и не по CPC (тип %s). SmartCPA и другие модели сами меняют ставку, поставьте CPM или CPC.',p_campaign,p_card->>'selling_type')); END IF;$b$);
-- модель оплаты приносит карточка сети, а не .env: записываем при каждом чтении карточки
SELECT pg_temp.patch('opt.load_re_campaign(text,jsonb,jsonb)', $a$  IF opt.re_running(p_card) IS NOT NULL THEN
    UPDATE opt.campaign_cfg SET net_ad_type=$a$,
  $b$  IF p_card ? 'selling_type' THEN
    UPDATE opt.campaign_cfg SET net_pay_model=CASE p_card->>'selling_type' WHEN '0' THEN 'CPC' WHEN '1' THEN 'CPM' ELSE 'CPA' END,
      net_name=nullif(p_card->>'name',''), net_countries=opt.re_countries(p_card->'countries')
    WHERE campaign_id=p_campaign;
  END IF;
  IF opt.re_running(p_card) IS NOT NULL THEN
    UPDATE opt.campaign_cfg SET net_ad_type=$b$);
-- CPC: сеть сама меняет ставку (автоподъём use_dynamic_costs, умная ставка default_bid_type, правила ставок bidruleset_id).
-- Тогда нашей ставки не будет: bid_note закрывает ей дорогу, как и разные ставки объявлений
SELECT pg_temp.patch('opt.load_re_campaign(text,jsonb,jsonb)', $a$  PERFORM opt.load_campaign(p_campaign, jsonb_strip_nulls(jsonb_build_object('cost',b_cost,'is_running',opt.re_running(p_card))));
END$a$,
  $b$  IF p_card->>'selling_type' = '0' AND (p_card->'use_dynamic_costs' = 'true'::jsonb OR coalesce(p_card->>'use_dynamic_costs','') IN ('1','true','on')
       OR coalesce(p_card->>'default_bid_type','0') = '1' OR coalesce(p_card->>'bidruleset_id','0') ~ '^[1-9][0-9]*$') THEN
    UPDATE opt.campaign_cfg SET bid_note='сеть сама меняет ставку кампании (автоподъём, умная ставка или правила ставок)' WHERE campaign_id=p_campaign;
    PERFORM opt.notify('warn','autobid:'||p_campaign||':'||to_char(current_date,'IYYY-IW'),
      format('Кампания %s: ставку не меняю, её меняет сама сеть (автоподъём, умная ставка или правила ставок). Выключите это в кабинете. Источники чищу как обычно.',p_campaign));
  END IF;
  PERFORM opt.load_campaign(p_campaign, jsonb_strip_nulls(jsonb_build_object('cost',b_cost,'is_running',opt.re_running(p_card))));
END$b$);

-- Минимальная ставка кампании ReachEffect: GET /campaigns/ron/{id}/min-bid → {"campaigns":"0.001000"}.
-- Ниже неё сеть ставку не примет. Не прочитано: прежний минимум остаётся
CREATE FUNCTION load_re_min_bid(p_campaign text, p jsonb) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v float8;
BEGIN
  IF p IS NULL OR jsonb_typeof(p) <> 'object' OR jsonb_typeof(p->'campaigns') <> 'string' THEN RETURN; END IF;
  IF p->>'campaigns' ~ '^[0-9]+([.][0-9]+)?$' THEN
    v := (p->>'campaigns')::float8;
    UPDATE opt.campaign_cfg SET min_bid=v WHERE campaign_id=p_campaign AND min_bid IS DISTINCT FROM v;
  END IF;
END $$;

-- Закрепление после ручных правок: режимы 'cpc' (ставка площадки в валюте) и 'cpcx' (множитель ставки) — наши, а не чужие единицы.
-- Ставку площадки тоже меняет человек: если она не совпадает с последней применённой автопилотом, площадка закрепляется
SELECT pg_temp.patch('opt.lock_manual(text)', $a$         coalesce(n.coeff_raw/c.coeff_scale, z.weight, 1), true, 'manual'$a$,
  $b$         coalesce(CASE WHEN n.bid_mode='percent' THEN n.coeff_raw/c.coeff_scale END, z.weight, 1), true, 'manual'$b$);
SELECT pg_temp.patch('opt.lock_manual(text)', $a$    AND (n.enabled <> (coalesce(z.state,'active')<>'killed') OR n.bid_mode <> 'percent'
         OR (n.enabled AND c.coeff_scale IS NOT NULL AND abs(n.coeff_raw/c.coeff_scale-coalesce(z.weight,1)) > 0.0051))$a$,
  $b$    AND (n.enabled <> (coalesce(z.state,'active')<>'killed') OR (n.bid_mode <> 'percent' AND coalesce(n.bid_mode,'') NOT IN ('cpc','cpcx'))
         -- сравнение с весом зоны имеет смысл только для процентов: у ставки площадки (cpc) другие единицы
         OR (n.enabled AND c.coeff_scale IS NOT NULL AND n.bid_mode='percent' AND abs(n.coeff_raw/c.coeff_scale-coalesce(z.weight,1)) > 0.0051)
         -- подзапрос считается только для площадок с нашей ставкой; нет применённой записи — нет и сравнения
         OR (n.bid_mode='cpc' AND (SELECT CASE WHEN n.coeff_raw IS NULL THEN true ELSE abs(n.coeff_raw/d.new_weight-1) > 0.005 END
              FROM opt.decision d WHERE d.campaign_id=n.campaign_id AND d.level='zone' AND d.unit_id=n.zone_id AND d.action='site_bid' AND d.status='applied'
              ORDER BY d.applied_at DESC, d.id DESC LIMIT 1)))$b$);

-- ===== 3b. TrafficStars: клики площадок делятся по часам, как расход (027_msk_day) ==================================
-- Отчёт по площадкам даёт клики за сутки UTC. Они делятся между московскими сутками по долям кликов кампании
-- из почасового отчёта — так же, как там делится расход.
SELECT pg_temp.patch('opt.load_ts_spend(text,date,jsonb)', $a$  INSERT INTO opt.ts_spot_day_utc(campaign_id, zone_id, utc_date, impressions, spend)
  SELECT p_campaign,
         trim(coalesce(x->>'spot_id', '')),
         p_day,
         sum(greatest(coalesce((x->>'impressions')::numeric, 0), 0))::bigint,
         sum(greatest(coalesce((x->>'amount')::numeric, 0), 0))
  FROM jsonb_array_elements(rows) x
  GROUP BY 2;$a$,
  $b$  INSERT INTO opt.ts_spot_day_utc(campaign_id, zone_id, utc_date, impressions, spend, clicks)
  SELECT p_campaign,
         trim(coalesce(x->>'spot_id', '')),
         p_day,
         sum(greatest(coalesce((x->>'impressions')::numeric, 0), 0))::bigint,
         sum(greatest(coalesce((x->>'amount')::numeric, 0), 0)),
         coalesce(sum((x->>'clicks')::bigint) FILTER (WHERE coalesce(x->>'clicks','') ~ '^[0-9]+$'), 0)
  FROM jsonb_array_elements(rows) x
  GROUP BY 2;$b$);
SELECT pg_temp.patch('opt.load_ts_spend(text,date,jsonb)', $a$    INSERT INTO opt.zone_spend(campaign_id, zone_id, stat_date, impressions, spend)
    SELECT campaign_id, zone_id, utc_date, impressions, spend FROM opt.ts_spot_day_utc
     WHERE campaign_id = p_campaign AND utc_date = p_day
    ON CONFLICT (campaign_id, zone_id, stat_date) DO UPDATE
      SET impressions = excluded.impressions, spend = excluded.spend, loaded_at = now();$a$,
  $b$    INSERT INTO opt.zone_spend(campaign_id, zone_id, stat_date, impressions, spend, clicks)
    SELECT campaign_id, zone_id, utc_date, impressions, spend, clicks FROM opt.ts_spot_day_utc
     WHERE campaign_id = p_campaign AND utc_date = p_day
    ON CONFLICT (campaign_id, zone_id, stat_date) DO UPDATE
      SET impressions = excluded.impressions, spend = excluded.spend, clicks = excluded.clicks, loaded_at = now();$b$);
SELECT pg_temp.patch('opt.rebuild_ts_msk(text)', $a$    INSERT INTO opt.zone_spend(campaign_id, zone_id, stat_date, impressions, spend)
    SELECT p_campaign, s.zone_id, d,
           round(sum(s.impressions * w.share_i * w.scale_i))::bigint,
           round(sum(s.spend * w.share_s * w.scale_s)::numeric, 6)
    FROM opt.ts_spot_day_utc s$a$,
  $b$    INSERT INTO opt.zone_spend(campaign_id, zone_id, stat_date, impressions, spend, clicks)
    SELECT p_campaign, s.zone_id, d,
           round(sum(s.impressions * w.share_i * w.scale_i))::bigint,
           round(sum(s.spend * w.share_s * w.scale_s)::numeric, 6),
           round(sum(s.clicks * w.share_c * w.scale_c))::bigint
    FROM opt.ts_spot_day_utc s$b$);
SELECT pg_temp.patch('opt.rebuild_ts_msk(text)', $a$        CASE WHEN tot.im > 0 AND sd.im > 0 THEN tot.im::float8 / sd.im ELSE 1 END AS scale_i
      FROM
        (SELECT coalesce(sum(x.spend),0)::float8 sp, coalesce(sum(x.impressions),0)::float8 im FROM opt.ts_spot_day_utc x
          WHERE x.campaign_id = p_campaign AND x.utc_date = s.utc_date) sd,
        (SELECT coalesce(sum(h.spend),0) sp, coalesce(sum(h.impressions),0) im FROM opt.ts_hour_spend h
          WHERE h.campaign_id = p_campaign AND (h.hour_utc AT TIME ZONE 'UTC')::date = s.utc_date) tot,
        (SELECT coalesce(sum(h.spend),0) sp, coalesce(sum(h.impressions),0) im FROM opt.ts_hour_spend h
          WHERE h.campaign_id = p_campaign AND (h.hour_utc AT TIME ZONE 'UTC')::date = s.utc_date$a$,
  $b$        CASE WHEN tot.im > 0 AND sd.im > 0 THEN tot.im::float8 / sd.im ELSE 1 END AS scale_i,
        -- клики площадки делятся по долям кликов часов кампании; кликов в часах нет — по показам, затем по расходу
        CASE WHEN tot.cl > 0 THEN part.cl / tot.cl
             ELSE CASE WHEN tot.im > 0 THEN part.im / tot.im
                  WHEN tot.sp > 0 THEN part.sp / tot.sp
                  ELSE CASE WHEN (s.utc_date = d) THEN 21.0/24 ELSE 3.0/24 END END END AS share_c,
        CASE WHEN tot.cl > 0 AND sd.cl > 0 THEN tot.cl / sd.cl ELSE 1 END AS scale_c
      FROM
        (SELECT coalesce(sum(x.spend),0)::float8 sp, coalesce(sum(x.impressions),0)::float8 im, coalesce(sum(x.clicks),0)::float8 cl FROM opt.ts_spot_day_utc x
          WHERE x.campaign_id = p_campaign AND x.utc_date = s.utc_date) sd,
        (SELECT coalesce(sum(h.spend),0) sp, coalesce(sum(h.impressions),0) im, coalesce(sum(h.clicks),0)::float8 cl FROM opt.ts_hour_spend h
          WHERE h.campaign_id = p_campaign AND (h.hour_utc AT TIME ZONE 'UTC')::date = s.utc_date) tot,
        (SELECT coalesce(sum(h.spend),0) sp, coalesce(sum(h.impressions),0) im, coalesce(sum(h.clicks),0)::float8 cl FROM opt.ts_hour_spend h
          WHERE h.campaign_id = p_campaign AND (h.hour_utc AT TIME ZONE 'UTC')::date = s.utc_date$b$);
SELECT pg_temp.patch('opt.rebuild_ts_msk(text)', $a$    HAVING round(sum(s.spend * w.share_s)::numeric, 6) > 0 OR round(sum(s.impressions * w.share_i)) > 0;$a$,
  $b$    HAVING round(sum(s.spend * w.share_s)::numeric, 6) > 0 OR round(sum(s.impressions * w.share_i)) > 0 OR round(sum(s.clicks * w.share_c)) > 0;$b$);

-- ===== 4. Настройки: CPC-кампания берёт ставку и потолок из своих переменных ======================================
-- Модель знает кампания (net_pay_model из карточки сети), не .env. Пока карточка не прочитана, действуют CPM-переменные,
-- как раньше. Базовая ставка и потолок CPC-кампании лежат в base_cpm и max_cpm: вся очередь ставки кампании
-- (enforce_cap, claim_calls, finish_decision) работает с ними, не различая модель.
SELECT pg_temp.patch('opt.sync_config_015(jsonb)', $a$DECLARE x record; id text; n int := 0; ov text; cpm float8; top float8; keep text[] := '{}';$a$,
  $b$DECLARE x record; id text; n int := 0; ov text; cpm float8; top float8; keep text[] := '{}'; cpc text; minb float8;$b$);
SELECT pg_temp.patch('opt.sync_config_015(jsonb)', $a$    cpm := coalesce(
      CASE
        WHEN x.net='reacheffect' THEN nullif(p->>'re_base_cpm','')::float8
        WHEN x.net='trafficstars' THEN nullif(p->>'ts_base_cpm','')::float8
        WHEN x.net='kadam' THEN nullif(p->>'kd_base_cpm','')::float8
        WHEN x.net='remoby' THEN nullif(p->>'rm_base_cpm','')::float8
      END,
      nullif(p->>'base_cpm','')::float8, 1.5
    );
    top := CASE x.net
      WHEN 'reacheffect' THEN nullif(trunc(nullif(p->>'re_max_cpm','')::numeric,2),0)::float8
      WHEN 'trafficstars' THEN nullif(p->>'ts_max_cpm','')::float8
      WHEN 'kadam' THEN nullif(p->>'kd_max_cpm','')::float8
      WHEN 'remoby' THEN nullif(p->>'rm_max_cpm','')::float8
      ELSE nullif(p->>'max_cpm','')::float8
    END;$a$,
  $b$    -- модель оплаты кампании известна из карточки сети. Для CPC ставка и потолок берутся из *_BASE_CPC и *_MAX_CPC:
    -- пустая ставка CPC откатывается к ставке сети из CPM-переменных, пустой потолок CPC значит, что потолка нет
    cpc := CASE x.net WHEN 'reacheffect' THEN 're' WHEN 'kadam' THEN 'kd' END;
    IF cpc IS NULL OR (SELECT net_pay_model FROM opt.campaign_cfg WHERE campaign_id=id) IS DISTINCT FROM 'CPC' THEN cpc := NULL; END IF;
    cpm := coalesce(
      CASE WHEN cpc IS NOT NULL THEN nullif(p->>(cpc||'_base_cpc'),'')::float8 END,
      CASE
        WHEN x.net='reacheffect' THEN nullif(p->>'re_base_cpm','')::float8
        WHEN x.net='trafficstars' THEN nullif(p->>'ts_base_cpm','')::float8
        WHEN x.net='kadam' THEN nullif(p->>'kd_base_cpm','')::float8
        WHEN x.net='remoby' THEN nullif(p->>'rm_base_cpm','')::float8
      END,
      nullif(p->>'base_cpm','')::float8, 1.5
    );
    top := CASE
      WHEN cpc IS NOT NULL AND x.net='reacheffect' THEN nullif(trunc(nullif(p->>(cpc||'_max_cpc'),'')::numeric,2),0)::float8  -- ReachEffect хранит целые центы
      WHEN cpc IS NOT NULL THEN nullif(p->>(cpc||'_max_cpc'),'')::float8
      ELSE CASE x.net
        WHEN 'reacheffect' THEN nullif(trunc(nullif(p->>'re_max_cpm','')::numeric,2),0)::float8
        WHEN 'trafficstars' THEN nullif(p->>'ts_max_cpm','')::float8
        WHEN 'kadam' THEN nullif(p->>'kd_max_cpm','')::float8
        WHEN 'remoby' THEN nullif(p->>'rm_max_cpm','')::float8
        ELSE nullif(p->>'max_cpm','')::float8
      END END;
    minb := CASE WHEN cpc IS NOT NULL THEN nullif(p->>(cpc||'_min_cpc'),'')::float8 END;$b$);
SELECT pg_temp.patch('opt.sync_config_015(jsonb)', $a$override_mode,max_cpm,coeff_scale,traffic_type)
    VALUES (id,x.net,m,g_tm,tq,g_ts,g_mx,cpm,ho,g_tm,tq,cpm,ov,top,CASE WHEN x.net IN ('reacheffect','trafficstars','kadam','remoby') THEN 1 END,
            CASE WHEN x.net='trafficstars' THEN 'preroll' ELSE 'popunder' END)
    ON CONFLICT (campaign_id) DO UPDATE SET managed=true, max_cpm=top, mode=m,$a$,
  $b$override_mode,max_cpm,coeff_scale,traffic_type,min_bid)
    VALUES (id,x.net,m,g_tm,tq,g_ts,g_mx,cpm,ho,g_tm,tq,cpm,ov,top,CASE WHEN x.net IN ('reacheffect','trafficstars','kadam','remoby') THEN 1 END,
            CASE WHEN x.net='trafficstars' THEN 'preroll' ELSE 'popunder' END,minb)
    -- минимум ставки ReachEffect приносит сборщик (min-bid), поэтому .env его не перезаписывает
    ON CONFLICT (campaign_id) DO UPDATE SET managed=true, max_cpm=top, min_bid=CASE WHEN x.net='kadam' THEN minb ELSE c.min_bid END, mode=m,$b$);

-- Сообщение о несовпадении ставки называет переменную своей модели (для CPC — BASE_CPC и «за клик»)
SELECT pg_temp.patch('opt.load_campaign(text,jsonb)', $a$    format('Кампания %s: ставка в кабинете %s сильно отличается от %s %s. Проверьте валюту; пока считаю по значению из .env.',p_campaign,cost,CASE c.network WHEN 'reacheffect' THEN 'REACHEFFECT_BASE_CPM' ELSE 'BASE_CPM' END,c.base_cpm)); END IF;$a$,
  $b$    format('Кампания %s: ставка в кабинете %s сильно отличается от %s %s%s. Проверьте валюту и единицу ставки; пока считаю по значению из .env.',p_campaign,cost,opt.bid_var(c.network, c.net_pay_model),c.base_cpm,CASE WHEN opt.is_cpc(c.net_pay_model) THEN ' за клик' ELSE '' END)); END IF;$b$);

-- Гео по имени кампании: тот же список стран, что и в основном определении
CREATE OR REPLACE FUNCTION lead_target(p_campaign text, p_default float8 DEFAULT NULL) RETURNS float8
LANGUAGE plpgsql STABLE AS $$
DECLARE c opt.campaign_cfg; g text; d float8;
BEGIN
  SELECT * INTO c FROM opt.campaign_cfg WHERE campaign_id = p_campaign;
  d := coalesce(p_default, c.target_msg, 1.5);
  g := upper(trim(coalesce(nullif(split_part(coalesce(c.net_countries,''), ',', 1), ''), '')));
  IF g = '' THEN
    g := upper(coalesce(substring(coalesce(c.net_name,'') FROM '-(us|ca|uk|gb|au|nz|de|fr|it|es|nl|be|at|ch|se|no|dk|fi|ie|pt|pl|cz|gr|ro|hu|br|mx|ar|co|cl|pe|ec|uy|py|bo|ve|cr|pa|gt|do)-'), ''));
  END IF;
  IF g = 'UK' THEN g := 'GB'; END IF;
  IF g = 'US' THEN RETURN 2; END IF;
  IF g IN ('GB','DE','FR','IT','ES','NL','BE','AT','CH','SE','NO','DK','FI','IE','PT','PL','CZ','GR','RO','HU') THEN RETURN 1.5; END IF;
  IF g IN ('BR','MX','AR','CO','CL','PE','EC','UY','PY','BO','VE','CR','PA','GT','DO') THEN RETURN 1; END IF;
  RETURN d;
END $$;

DO $$ DECLARE f text; BEGIN
  FOR f IN SELECT p.oid::regprocedure FROM pg_proc p WHERE p.pronamespace='opt'::regnamespace AND p.proname IN ('cpc_basis','cpc_zone_basis','load_re_min_bid') LOOP
    EXECUTE 'ALTER FUNCTION '||f||' SET enable_nestloop = off'; EXECUTE 'ALTER FUNCTION '||f||' SET jit = off';
  END LOOP;
END $$;

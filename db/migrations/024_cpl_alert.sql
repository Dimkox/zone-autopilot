-- 024: срочный алерт по цене лида за сегодня (МСК).
-- Раз в час воркфлоу «29 Алерт: цена лида» читает почасовой расход TrafficStars (сутки сети идут по UTC,
-- поэтому сутки МСК собираются из часов) и конверсии Binom (/public/api/v1/conversions; /conversion/list
-- на этом трекере всегда пуст). SQL считает CPL за сегодня и пишет сообщение в outbox.
-- Только чтение: в сети и трекер ничего не пишется, решений нет.
SET search_path = opt, public;

-- Почасовой расход TrafficStars. hour_utc — начало часа в UTC.
CREATE TABLE IF NOT EXISTS ts_hour_spend (
  campaign_id text NOT NULL REFERENCES campaign_cfg ON DELETE CASCADE,
  hour_utc timestamptz NOT NULL,
  spend float8 NOT NULL DEFAULT 0,
  impressions bigint NOT NULL DEFAULT 0,
  clicks bigint NOT NULL DEFAULT 0,
  loaded_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (campaign_id, hour_utc)
);

-- Конверсии Binom из /public/api/v1/conversions. Там нет номера клика, поэтому ключ — id строки.
-- Время Binom отдаёт по МСК, без пояса.
CREATE TABLE IF NOT EXISTS binom_conv (
  conv_id text PRIMARY KEY,
  campaign_id text NOT NULL REFERENCES campaign_cfg ON DELETE CASCADE,
  binom_campaign_id text,
  status text NOT NULL,
  kind text,                 -- message = лид, sale = продажа, NULL = не считается
  conversed_at timestamptz NOT NULL,
  payout numeric,
  geo text,
  loaded_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS binom_conv_camp_at ON binom_conv (campaign_id, conversed_at);

-- Что уже отправляли: один алерт на кампанию в сутки, повтор — если CPL вырос на 50%.
CREATE TABLE IF NOT EXISTS cpl_alert_log (
  id bigserial PRIMARY KEY,
  campaign_id text NOT NULL REFERENCES campaign_cfg ON DELETE CASCADE,
  day date NOT NULL,
  seq int NOT NULL,
  spend float8 NOT NULL,
  leads int NOT NULL,
  cpl float8,                -- NULL, если лидов 0
  target float8 NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (campaign_id, day, seq)
);

-- Цель цены лида по гео: US 2, Европа 1.5, Латинская Америка 1, иначе TARGET_LEAD (target_msg кампании).
CREATE OR REPLACE FUNCTION opt.lead_target(p_campaign text, p_default float8 DEFAULT NULL) RETURNS float8
LANGUAGE plpgsql STABLE AS $$
DECLARE c opt.campaign_cfg; g text; d float8;
BEGIN
  SELECT * INTO c FROM opt.campaign_cfg WHERE campaign_id = p_campaign;
  d := coalesce(p_default, c.target_msg, 1.5);
  g := upper(trim(coalesce(nullif(split_part(coalesce(c.net_countries,''), ',', 1), ''), '')));
  IF g = '' THEN
    g := upper(coalesce(substring(coalesce(c.net_name,'') FROM '-(us|ca|uk|gb|au|nz|de|fr|it|es)-'), ''));
  END IF;
  IF g = 'UK' THEN g := 'GB'; END IF;
  IF g = 'US' THEN RETURN 2; END IF;
  IF g IN ('GB','DE','FR','IT','ES','NL','BE','AT','CH','SE','NO','DK','FI','IE','PT','PL','CZ','GR','RO','HU') THEN RETURN 1.5; END IF;
  IF g IN ('BR','MX','AR','CO','CL','PE','EC','UY','PY','BO','VE','CR','PA','GT','DO') THEN RETURN 1; END IF;
  RETURN d;
END $$;

-- Гео для текста сообщения.
CREATE OR REPLACE FUNCTION opt.lead_geo(p_campaign text) RETURNS text
LANGUAGE sql STABLE AS $$
  SELECT coalesce(nullif(upper(trim(split_part(coalesce(c.net_countries,''), ',', 1))), ''),
                  upper(coalesce(substring(coalesce(c.net_name,'') FROM '-(us|ca|uk|gb|au|nz)-'), '?')), '?')
  FROM opt.campaign_cfg c WHERE c.campaign_id = p_campaign
$$;

-- Почасовой ответ /v2/campaigns/statistics (group_by=hour) одной кампании.
CREATE OR REPLACE FUNCTION opt.load_ts_hours(p_campaign text, p jsonb) RETURNS int
LANGUAGE plpgsql AS $$
DECLARE rows jsonb; n int := 0;
BEGIN
  IF p IS NULL THEN RETURN 0; END IF;
  IF jsonb_typeof(p) = 'array' THEN rows := p;
  ELSIF jsonb_typeof(p) = 'object' AND jsonb_typeof(p->'data') = 'array' THEN rows := p->'data';
  ELSIF jsonb_typeof(p) = 'object' AND jsonb_typeof(p->'body') = 'object' AND jsonb_typeof(p->'body'->'data') = 'array' THEN rows := p->'body'->'data';
  ELSE RAISE EXCEPTION 'TrafficStars: неожиданный почасовой ответ %', left(p::text, 200);
  END IF;
  INSERT INTO opt.ts_hour_spend(campaign_id, hour_utc, spend, impressions, clicks, loaded_at)
  SELECT p_campaign, (r->>'name')::timestamptz, coalesce((r->>'costs')::float8, 0),
         coalesce((r->>'impressions')::bigint, 0), coalesce((r->>'clicks')::bigint, 0), now()
  FROM jsonb_array_elements(rows) r
  WHERE r->>'name' ~ '^\d{4}-\d{2}-\d{2}T\d{2}'
  ON CONFLICT (campaign_id, hour_utc) DO UPDATE
    SET spend = excluded.spend, impressions = excluded.impressions, clicks = excluded.clicks, loaded_at = now();
  GET DIAGNOSTICS n = ROW_COUNT;
  DELETE FROM opt.ts_hour_spend WHERE hour_utc < now() - interval '10 days';
  RETURN n;
END $$;

-- Ответ /public/api/v1/conversions: {"rows":[...]}. Кампания Binom берётся из строки «имя (id:1855)»,
-- затем по BINOM_CAMPAIGN_MAP (p_map = '1855:ts1723313,...').
CREATE OR REPLACE FUNCTION opt.load_binom_conversions(p jsonb, p_map text) RETURNS int
LANGUAGE plpgsql AS $$
DECLARE rows jsonb; n int := 0; m jsonb := '{}'::jsonb; pair text;
BEGIN
  IF p IS NULL THEN RETURN 0; END IF;
  IF jsonb_typeof(p) = 'object' AND jsonb_typeof(p->'rows') = 'array' THEN rows := p->'rows';
  ELSIF jsonb_typeof(p) = 'array' THEN rows := p;
  ELSE RAISE EXCEPTION 'Binom: неожиданный ответ конверсий %', left(p::text, 200);
  END IF;
  FOREACH pair IN ARRAY string_to_array(coalesce(p_map,''), ',') LOOP
    IF position(':' IN pair) > 0 THEN
      m := m || jsonb_build_object(trim(split_part(pair, ':', 1)), trim(split_part(pair, ':', 2)));
    END IF;
  END LOOP;
  WITH src AS (
    SELECT r->>'id' AS conv_id,
           coalesce(substring(r->>'campaign' FROM '\(id:(\d+)\)'), r->>'campaign_id') AS bid,
           lower(trim(coalesce(r->>'status',''))) AS status,
           ((r->>'conversed_at')::timestamp AT TIME ZONE 'Europe/Moscow') AS at,
           nullif(r->>'payout','')::numeric AS payout,
           r->>'geo' AS geo
    FROM jsonb_array_elements(rows) r
    WHERE coalesce(r->>'id','') <> '' AND coalesce(r->>'conversed_at','') <> ''
  ), mapped AS (
    SELECT s.*, m->>(s.bid) AS camp FROM src s
  )
  INSERT INTO opt.binom_conv(conv_id, campaign_id, binom_campaign_id, status, kind, conversed_at, payout, geo, loaded_at)
  SELECT x.conv_id, x.camp, x.bid, x.status,
         CASE WHEN pm.type IN ('message') OR pm.type = 'sale' THEN pm.type END,
         x.at, x.payout, x.geo, now()
  FROM mapped x
  JOIN opt.campaign_cfg c ON c.campaign_id = x.camp
  LEFT JOIN opt.preroll_status_map pm ON pm.status = x.status
  ON CONFLICT (conv_id) DO UPDATE
    SET status = excluded.status, kind = excluded.kind, conversed_at = excluded.conversed_at,
        payout = excluded.payout, loaded_at = now();
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END $$;

-- Проверка цены лида за сегодня (МСК). Возвращает число новых сообщений.
-- Условие: лидов >= 2 и CPL выше цели; или лидов 0 и расход больше двух целей.
-- Один раз на кампанию в сутки; повтор, если CPL вырос на 50% от прошлого алерта.
CREATE OR REPLACE FUNCTION opt.cpl_alert_check(p_default float8 DEFAULT NULL, p_binom_ok boolean DEFAULT true) RETURNS int
LANGUAGE plpgsql AS $$
DECLARE
  c record; d date := (now() AT TIME ZONE 'Europe/Moscow')::date;
  sp float8; ld int; sa int; cpl float8; tg float8; prev record; n int := 0; seq int; why text; geo text; nm text;
  fresh boolean;
BEGIN
  -- журнал конверсий Binom в этот раз не прочитан: лидов не знаем, алерт не шлём
  IF NOT coalesce(p_binom_ok, false) THEN RETURN 0; END IF;
  FOR c IN SELECT * FROM opt.campaign_cfg WHERE network = 'trafficstars' AND mode <> 'off' ORDER BY campaign_id LOOP
    -- расход за сутки МСК: часы UTC, переведённые в МСК
    SELECT coalesce(sum(spend),0) INTO sp FROM opt.ts_hour_spend h
     WHERE h.campaign_id = c.campaign_id AND (h.hour_utc AT TIME ZONE 'Europe/Moscow')::date = d;
    -- без свежего почасового расхода не судим
    SELECT exists (SELECT 1 FROM opt.ts_hour_spend h WHERE h.campaign_id = c.campaign_id AND h.loaded_at > now() - interval '3 hours') INTO fresh;
    IF NOT fresh THEN CONTINUE; END IF;

    -- лид = регистрация (reg и т.п.) или продажа: продажа подразумевает регистрацию, отчёт Binom тоже считает её в leads
    SELECT count(*) FILTER (WHERE kind IN ('message','sale')), count(*) FILTER (WHERE kind = 'sale') INTO ld, sa
      FROM opt.binom_conv b
     WHERE b.campaign_id = c.campaign_id AND (b.conversed_at AT TIME ZONE 'Europe/Moscow')::date = d;

    tg := opt.lead_target(c.campaign_id, p_default);
    cpl := CASE WHEN ld > 0 THEN sp / ld END;
    geo := opt.lead_geo(c.campaign_id);
    nm := coalesce(nullif(c.net_name,''), c.campaign_id);

    IF ld >= 2 AND cpl > tg THEN
      why := 'цена лида выше цели';
    ELSIF ld = 0 AND sp > 2 * tg THEN
      why := 'расход больше двух целей, лидов нет';
    ELSE
      CONTINUE;
    END IF;

    SELECT * INTO prev FROM opt.cpl_alert_log a WHERE a.campaign_id = c.campaign_id AND a.day = d ORDER BY a.seq DESC LIMIT 1;
    IF FOUND THEN
      -- повтор только когда CPL стал хуже на 50%. Если прошлый алерт был без лидов, CPL бесконечный: хуже не станет.
      IF prev.cpl IS NULL OR cpl IS NULL OR cpl < prev.cpl * 1.5 THEN CONTINUE; END IF;
      seq := prev.seq + 1;
    ELSE
      seq := 1;
    END IF;

    INSERT INTO opt.cpl_alert_log(campaign_id, day, seq, spend, leads, cpl, target) VALUES (c.campaign_id, d, seq, sp, ld, cpl, tg);
    PERFORM opt.notify('alert', 'cpl:' || c.campaign_id || ':' || d || ':' || seq,
      format('Цена лида выше цели: %s (%s), кампания %s. Сегодня: расход $%s, лидов %s, продаж %s, CPL %s, цель $%s. Причина: %s.%s',
        nm, geo, c.campaign_id, round(sp::numeric, 2), ld, sa,
        CASE WHEN cpl IS NULL THEN '—' ELSE '$' || round(cpl::numeric, 2) END,
        round(tg::numeric, 2), why,
        CASE WHEN seq > 1 THEN ' Повтор: CPL вырос на 50% или больше.' ELSE '' END));
    n := n + 1;
  END LOOP;
  RETURN n;
END $$;

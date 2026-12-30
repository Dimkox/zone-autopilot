-- 027: все сутки считаются по Москве (GMT+3, Europe/Moscow).
-- Раньше TrafficStars, Kadam и Remoby отдавали расход по своим суткам (UTC), а Binom — визиты по Москве
-- (для TrafficStars сервер с 30.12.2026 перевёл визиты на UTC). Сутки сети и сутки трекера расходились.
--
-- TrafficStars: отчёт по площадкам (/v1.1/advertiser/custom/report/by-spot) даёт только сутки UTC.
-- Почасовой отчёт (/v2/campaigns/statistics, group_by=hour) даёт часы UTC, но только по кампании целиком:
-- группировки «час + площадка» и параметра часового пояса у API нет (проверено 30.12.2026).
-- Поэтому расход площадки за сутки UTC делится между московскими сутками пропорционально почасовому
-- расходу кампании: доля часов 00–20 UTC остаётся в тех же сутках, доля часов 21–23 UTC уходит в следующие
-- сутки МСК. Сумма площадок за сутки МСК совпадает с суммой часов кампании за эти сутки.
-- Суточный бюджет TrafficStars по-прежнему сбрасывается в 03:00 МСК; в учёт суток он не входит.
SET search_path = opt, public;

CREATE FUNCTION pg_temp.patch(f text, a text, b text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE src text := pg_get_functiondef(f::regprocedure);
BEGIN
  IF position(a IN src)=0 THEN RAISE EXCEPTION '%: не найдено «%»', f, a; END IF;
  EXECUTE replace(src,a,b);
END $$;

-- Расход площадок TrafficStars по суткам UTC, как его отдаёт сеть
CREATE TABLE IF NOT EXISTS ts_spot_day_utc (
  campaign_id text NOT NULL REFERENCES campaign_cfg ON DELETE CASCADE,
  zone_id     text NOT NULL,
  utc_date    date NOT NULL,
  impressions bigint NOT NULL DEFAULT 0,
  spend       numeric(14,6) NOT NULL DEFAULT 0,
  loaded_at   timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (campaign_id, zone_id, utc_date)
);

-- Какие сутки UTC уже прочитаны по площадкам (пустой день тоже считается прочитанным)
CREATE TABLE IF NOT EXISTS ts_utc_day_loaded (
  campaign_id text NOT NULL REFERENCES campaign_cfg ON DELETE CASCADE,
  utc_date    date NOT NULL,
  loaded_at   timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (campaign_id, utc_date)
);

-- Почасовой расход хранится дольше: по нему собираются сутки МСК за весь период загрузки (30 дней)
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
  DELETE FROM opt.ts_hour_spend WHERE hour_utc < now() - interval '45 days';
  RETURN n;
END $$;

-- Ответ by-spot за одни сутки UTC. Пишет сырые сутки UTC, затем пересобирает сутки МСК этой кампании.
CREATE OR REPLACE FUNCTION opt.load_ts_spend(p_campaign text, p_day date, p jsonb) RETURNS int LANGUAGE plpgsql AS $$
DECLARE
  rows jsonb;
  n int := 0;
  blank float8;
  whole float8;
BEGIN
  IF p IS NULL THEN
    rows := '[]'::jsonb;
  ELSIF jsonb_typeof(p) = 'array' THEN
    rows := p;
  ELSIF jsonb_typeof(p) = 'object' AND jsonb_typeof(coalesce(p->'response', p->'rows', p->'data')) = 'array' THEN
    rows := coalesce(p->'response', p->'rows', p->'data');
  ELSE
    RAISE EXCEPTION 'TrafficStars: неожиданный ответ %', left(p::text, 300);
  END IF;

  DELETE FROM opt.ts_spot_day_utc WHERE campaign_id = p_campaign AND utc_date = p_day;
  INSERT INTO opt.ts_spot_day_utc(campaign_id, zone_id, utc_date, impressions, spend)
  SELECT p_campaign,
         trim(coalesce(x->>'spot_id', '')),
         p_day,
         sum(greatest(coalesce((x->>'impressions')::numeric, 0), 0))::bigint,
         sum(greatest(coalesce((x->>'amount')::numeric, 0), 0))
  FROM jsonb_array_elements(rows) x
  GROUP BY 2;
  GET DIAGNOSTICS n = ROW_COUNT;
  INSERT INTO opt.ts_utc_day_loaded(campaign_id, utc_date, loaded_at) VALUES (p_campaign, p_day, now())
  ON CONFLICT (campaign_id, utc_date) DO UPDATE SET loaded_at = now();

  -- Пока сутки МСК не собраны (нет почасового расхода), остаётся прежний учёт по суткам UTC.
  -- Сутки МСК, которые уже собраны, заново не переписываются сутками UTC.
  IF NOT EXISTS (SELECT 1 FROM opt.ts_hour_spend WHERE campaign_id = p_campaign) THEN
    INSERT INTO opt.zone_spend(campaign_id, zone_id, stat_date, impressions, spend)
    SELECT campaign_id, zone_id, utc_date, impressions, spend FROM opt.ts_spot_day_utc
     WHERE campaign_id = p_campaign AND utc_date = p_day
    ON CONFLICT (campaign_id, zone_id, stat_date) DO UPDATE
      SET impressions = excluded.impressions, spend = excluded.spend, loaded_at = now();
    INSERT INTO opt.campaign_spend(campaign_id, stat_date, spend)
    SELECT p_campaign, p_day, sum(greatest(coalesce((x->>'amount')::numeric, 0), 0))
    FROM jsonb_array_elements(rows) x
    HAVING count(*) > 0 OR sum(greatest(coalesce((x->>'amount')::numeric, 0), 0)) > 0
    ON CONFLICT (campaign_id, stat_date) DO UPDATE SET spend = excluded.spend, loaded_at = now();
  END IF;

  PERFORM opt.rebuild_ts_msk(p_campaign);

  SELECT sum(spend) FILTER (WHERE zone_id=''), sum(spend) INTO blank, whole
  FROM opt.zone_spend WHERE campaign_id=p_campaign AND stat_date >= current_date-7;
  IF blank > 0 THEN
    INSERT INTO opt.zone_state(campaign_id,zone_id,locked,lock_reason) VALUES (p_campaign,'',true,'no_source') ON CONFLICT DO NOTHING;
    IF whole >= 5 AND blank >= 0.3*whole THEN
      PERFORM opt.notify('warn','nosource:'||p_campaign||':'||to_char(current_date,'IYYY-IW'),
        format('Кампания %s: %s%% расхода за неделю идёт без spot_id. Такие показы отключить нельзя, на них автопилот не влияет.',p_campaign,round((100*blank/whole)::numeric)));
    END IF;
  END IF;
  RETURN n;
END $$;

-- Сутки МСК кампании TrafficStars из суток UTC по площадкам и почасового расхода кампании.
-- Сутки МСК D собираются из суток UTC D-1 (часы 21–23 UTC) и суток UTC D (часы 00–20 UTC).
-- Сутки МСК пересобираются, только если обе части известны: площадки обоих суток UTC прочитаны и
-- почасовой расход покрывает их. Иначе прежние строки этих суток остаются.
CREATE OR REPLACE FUNCTION opt.rebuild_ts_msk(p_campaign text) RETURNS int LANGUAGE plpgsql AS $$
DECLARE
  d date;
  n int := 0;
  blank float8;
  whole float8;
  first_hour timestamptz;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM opt.campaign_cfg WHERE campaign_id = p_campaign AND network = 'trafficstars') THEN
    RETURN 0;
  END IF;
  SELECT min(hour_utc) INTO first_hour FROM opt.ts_hour_spend WHERE campaign_id = p_campaign;

  FOR d IN
    SELECT DISTINCT l.utc_date FROM opt.ts_utc_day_loaded l WHERE l.campaign_id = p_campaign
    UNION
    SELECT DISTINCT l.utc_date + 1 FROM opt.ts_utc_day_loaded l WHERE l.campaign_id = p_campaign
    ORDER BY 1
  LOOP
    CONTINUE WHEN d > (now() AT TIME ZONE 'Europe/Moscow')::date;
    -- обе части суток МСК: площадки суток UTC d-1 и d прочитаны
    CONTINUE WHEN NOT EXISTS (SELECT 1 FROM opt.ts_utc_day_loaded WHERE campaign_id = p_campaign AND utc_date = d - 1)
              OR NOT EXISTS (SELECT 1 FROM opt.ts_utc_day_loaded WHERE campaign_id = p_campaign AND utc_date = d);
    -- почасового расхода ещё нет: делить нечем
    CONTINUE WHEN first_hour IS NULL;
    -- часы хранятся 45 дней: сутки, которые старше, не пересобираются
    CONTINUE WHEN ((d - 1)::timestamp AT TIME ZONE 'UTC') < now() - interval '44 days';
    -- кампания начала тратить позже конца этих суток МСК: суток ещё не было
    IF first_hour >= (d::timestamp AT TIME ZONE 'Europe/Moscow') + interval '1 day' THEN
      DELETE FROM opt.zone_spend WHERE campaign_id = p_campaign AND stat_date = d;
      DELETE FROM opt.campaign_spend WHERE campaign_id = p_campaign AND stat_date = d;
      CONTINUE;
    END IF;

    DELETE FROM opt.zone_spend WHERE campaign_id = p_campaign AND stat_date = d;

    INSERT INTO opt.zone_spend(campaign_id, zone_id, stat_date, impressions, spend)
    SELECT p_campaign, s.zone_id, d,
           round(sum(s.impressions * w.share_i * w.scale_i))::bigint,
           round(sum(s.spend * w.share_s * w.scale_s)::numeric, 6)
    FROM opt.ts_spot_day_utc s
    JOIN LATERAL (
      SELECT
        -- доля суток UTC, попавшая в сутки МСК d
        CASE WHEN tot.sp > 0 THEN part.sp / tot.sp
             WHEN tot.im > 0 THEN part.im / tot.im
             ELSE CASE WHEN (s.utc_date = d) THEN 21.0/24 ELSE 3.0/24 END END AS share_s,
        CASE WHEN tot.im > 0 THEN part.im / tot.im
             WHEN tot.sp > 0 THEN part.sp / tot.sp
             ELSE CASE WHEN (s.utc_date = d) THEN 21.0/24 ELSE 3.0/24 END END AS share_i,
        -- отчёт по площадкам и почасовой отчёт расходятся на доли процента: площадки приводятся к сумме часов суток UTC,
        -- чтобы сумма площадок за сутки МСК совпала с суммой часов
        CASE WHEN tot.sp > 0 AND sd.sp > 0 THEN tot.sp / sd.sp ELSE 1 END AS scale_s,
        CASE WHEN tot.im > 0 AND sd.im > 0 THEN tot.im::float8 / sd.im ELSE 1 END AS scale_i
      FROM
        (SELECT coalesce(sum(x.spend),0)::float8 sp, coalesce(sum(x.impressions),0)::float8 im FROM opt.ts_spot_day_utc x
          WHERE x.campaign_id = p_campaign AND x.utc_date = s.utc_date) sd,
        (SELECT coalesce(sum(h.spend),0) sp, coalesce(sum(h.impressions),0) im FROM opt.ts_hour_spend h
          WHERE h.campaign_id = p_campaign AND (h.hour_utc AT TIME ZONE 'UTC')::date = s.utc_date) tot,
        (SELECT coalesce(sum(h.spend),0) sp, coalesce(sum(h.impressions),0) im FROM opt.ts_hour_spend h
          WHERE h.campaign_id = p_campaign AND (h.hour_utc AT TIME ZONE 'UTC')::date = s.utc_date
            AND (h.hour_utc AT TIME ZONE 'Europe/Moscow')::date = d) part
    ) w ON true
    WHERE s.campaign_id = p_campaign AND s.utc_date IN (d - 1, d)
    GROUP BY s.zone_id
    HAVING round(sum(s.spend * w.share_s)::numeric, 6) > 0 OR round(sum(s.impressions * w.share_i)) > 0;

    -- итог суток МСК: сумма часов кампании. Если часов нет (расход 0), итог = сумма площадок
    DELETE FROM opt.campaign_spend WHERE campaign_id = p_campaign AND stat_date = d;
    INSERT INTO opt.campaign_spend(campaign_id, stat_date, spend)
    SELECT p_campaign, d, coalesce(
      (SELECT sum(h.spend) FROM opt.ts_hour_spend h WHERE h.campaign_id = p_campaign AND (h.hour_utc AT TIME ZONE 'Europe/Moscow')::date = d),
      (SELECT sum(z.spend) FROM opt.zone_spend z WHERE z.campaign_id = p_campaign AND z.stat_date = d),
      0)
    WHERE EXISTS (SELECT 1 FROM opt.ts_hour_spend h WHERE h.campaign_id = p_campaign AND (h.hour_utc AT TIME ZONE 'Europe/Moscow')::date = d)
       OR EXISTS (SELECT 1 FROM opt.zone_spend z WHERE z.campaign_id = p_campaign AND z.stat_date = d);
    n := n + 1;
  END LOOP;

  SELECT sum(spend) FILTER (WHERE zone_id=''), sum(spend) INTO blank, whole
  FROM opt.zone_spend WHERE campaign_id=p_campaign AND stat_date >= current_date-7;
  IF blank > 0 THEN
    INSERT INTO opt.zone_state(campaign_id,zone_id,locked,lock_reason) VALUES (p_campaign,'',true,'no_source') ON CONFLICT DO NOTHING;
    IF whole >= 5 AND blank >= 0.3*whole THEN
      PERFORM opt.notify('warn','nosource:'||p_campaign||':'||to_char(current_date,'IYYY-IW'),
        format('Кампания %s: %s%% расхода за неделю идёт без spot_id. Такие показы отключить нельзя, на них автопилот не влияет.',p_campaign,round((100*blank/whole)::numeric)));
    END IF;
  END IF;
  RETURN n;
END $$;

-- После записи почасового расхода пересобрать сутки МСК всех кампаний TrafficStars
CREATE OR REPLACE FUNCTION opt.rebuild_ts_msk_all() RETURNS int LANGUAGE plpgsql AS $$
DECLARE c text; n int := 0;
BEGIN
  FOR c IN SELECT campaign_id FROM opt.campaign_cfg WHERE network = 'trafficstars' AND mode <> 'off' LOOP
    n := n + opt.rebuild_ts_msk(c);
  END LOOP;
  RETURN n;
END $$;

-- Сутки для запроса площадок остаются сутками UTC: так их отдаёт отчёт. Плюс один день назад,
-- чтобы у самых ранних суток МСК была часть из предыдущих суток UTC.
CREATE OR REPLACE FUNCTION opt.ts_days() RETURNS TABLE (campaign_id text, net_id text, day text) LANGUAGE sql STABLE AS $$
  SELECT c.campaign_id, c.net_id, to_char((now() AT TIME ZONE 'UTC')::date - g, 'YYYY-MM-DD')
  FROM opt.campaign_cfg c, generate_series(0, CASE WHEN c.spend_loaded_at IS NULL THEN 30 ELSE 4 END) g
  WHERE c.network='trafficstars' AND c.mode<>'off'
  ORDER BY 1, 3
$$;

-- Kadam: filters.timezone в POST /stats/sites задаёт пояс суток отчёта. Сборщик передаёт +3 (Москва).
CREATE OR REPLACE FUNCTION opt.kd_days() RETURNS TABLE (campaign_id text, net_id text, day text) LANGUAGE sql STABLE AS $$
  SELECT c.campaign_id, c.net_id, to_char((now() AT TIME ZONE 'Europe/Moscow')::date - g, 'YYYY-MM-DD')
  FROM opt.campaign_cfg c, generate_series(0, CASE WHEN c.spend_loaded_at IS NULL THEN 29 ELSE 3 END) g
  WHERE c.network='kadam' AND c.mode<>'off'
  ORDER BY 1, 3
$$;

-- Remoby: filters.timezone_shift задаёт сдвиг суток. Сборщик передаёт +3 (Москва).
CREATE OR REPLACE FUNCTION opt.rm_days() RETURNS TABLE (campaign_id text, net_id text, day text) LANGUAGE sql STABLE AS $$
  SELECT c.campaign_id, c.net_id, to_char((now() AT TIME ZONE 'Europe/Moscow')::date - g, 'YYYY-MM-DD')
  FROM opt.campaign_cfg c, generate_series(0, CASE WHEN c.spend_loaded_at IS NULL THEN 29 ELSE 3 END) g
  WHERE c.network='remoby' AND c.mode<>'off'
  ORDER BY 1, 3
$$;

-- Старый расход TrafficStars записан по суткам UTC. Переносим его в сырую таблицу как сутки UTC.
INSERT INTO opt.ts_spot_day_utc(campaign_id, zone_id, utc_date, impressions, spend, loaded_at)
SELECT z.campaign_id, z.zone_id, z.stat_date, z.impressions, z.spend, z.loaded_at
FROM opt.zone_spend z JOIN opt.campaign_cfg c USING (campaign_id)
WHERE c.network = 'trafficstars'
ON CONFLICT DO NOTHING;
INSERT INTO opt.ts_utc_day_loaded(campaign_id, utc_date, loaded_at)
SELECT z.campaign_id, z.stat_date, max(z.loaded_at)
FROM opt.zone_spend z JOIN opt.campaign_cfg c USING (campaign_id)
WHERE c.network = 'trafficstars'
GROUP BY 1, 2
ON CONFLICT DO NOTHING;

-- Визиты Binom по TrafficStars, загруженные по суткам UTC, перечитать по суткам Москвы
UPDATE opt.zone_visit v SET loaded_at = v.stat_date::timestamp AT TIME ZONE 'Europe/Moscow'
 WHERE v.campaign_id LIKE 'ts%'
   AND v.loaded_at >= ((v.stat_date + 1)::timestamp AT TIME ZONE 'Europe/Moscow');

-- Суточный отчёт. Кампании без лендинга ведут сразу на оффер: у них кликов ленда нет.
-- Для них строки «проверьте прелендер и бота» и «Клики ленда не использую» только путают, их нет.
-- Лендинг считается использованным, если трекер хоть раз записал клик ленда по кампании.
CREATE FUNCTION opt.campaign_has_lander(p_campaign text) RETURNS boolean LANGUAGE sql STABLE AS $$
  SELECT EXISTS (SELECT 1 FROM opt.zone_visit v WHERE v.campaign_id = p_campaign AND v.lp_clicks > 0)
$$;

SELECT pg_temp.patch('opt.daily_run_017(text)',
  $a$CASE WHEN s.lead_status<>'ok' THEN E'\nЛид дороже цели: зоны чистятся, но проверьте прелендер и бота.' ELSE '' END$a$,
  $b$CASE WHEN s.lead_status<>'ok' AND opt.campaign_has_lander(p_campaign) THEN E'\nЛид дороже цели: зоны чистятся, но проверьте прелендер и бота.'
           WHEN s.lead_status<>'ok' THEN E'\nЛид дороже цели: зоны чистятся, но проверьте ссылку, оффер и постбэк.' ELSE '' END$b$);
SELECT pg_temp.patch('opt.daily_run_017(text)',
  $a$WHEN b.loaded AND b.spend >= 5 THEN E'\nКлики ленда не использую: их мало или трекер их не считает.' ELSE '' END$a$,
  $b$WHEN b.loaded AND b.spend >= 5 AND opt.campaign_has_lander(p_campaign) THEN E'\nКлики ленда не использую: их мало или трекер их не считает.' ELSE '' END$b$);

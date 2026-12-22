-- 1.2.0: ранний отсев по кликам ленда, сверка расхода, почасовой контроль трат, подъём ставки под потолком.
SET search_path = opt, public;

ALTER TABLE campaign_cfg
  ADD COLUMN max_cpm    float8 CHECK (max_cpm > 0),                 -- потолок ставки кампании из .env; NULL = ставку не поднимать
  ADD COLUMN day_limit  float8,                                     -- дневной лимит кампании в YouTarget; NULL = неизвестен
  ADD COLUMN bid_since  date NOT NULL DEFAULT current_date,         -- с какого дня действует нынешняя ставка кампании
  ADD COLUMN ramp_hold  date,                                       -- до этого дня ставку не поднимаем
  ADD COLUMN ramp_step  float8 NOT NULL DEFAULT 0.25 CHECK (ramp_step > 0 AND ramp_step <= 0.5),
  ADD COLUMN ramp_fill  float8 NOT NULL DEFAULT 0.6 CHECK (ramp_fill > 0 AND ramp_fill <= 1), -- тратим меньше этой доли лимита: объёма не хватает
  ADD COLUMN tol_click  float8 NOT NULL DEFAULT 2.5 CHECK (tol_click >= 1),   -- допуск шире, чем у лида: клик только косвенный признак
  ADD COLUMN pace_checked_at timestamptz;
ALTER TABLE decision DROP CONSTRAINT decision_action_check;
ALTER TABLE decision ADD CONSTRAINT decision_action_check CHECK (action IN ('kill','restore','retest','weight','pause','resume','bid'));

-- Визиты и клики ленда по зонам из отчёта Keitaro. Зона '' = метка не подставилась
CREATE TABLE zone_visit (
  campaign_id text NOT NULL REFERENCES campaign_cfg, zone_id text NOT NULL, stat_date date NOT NULL,
  visits bigint NOT NULL CHECK (visits >= 0), lp_clicks bigint NOT NULL CHECK (lp_clicks >= 0), bots bigint NOT NULL DEFAULT 0,
  loaded_at timestamptz NOT NULL DEFAULT now(), PRIMARY KEY (campaign_id, zone_id, stat_date));
-- Итог кампании за день по данным самой сети: сверяем с суммой зон
CREATE TABLE campaign_spend (
  campaign_id text NOT NULL REFERENCES campaign_cfg, stat_date date NOT NULL, spend numeric(14,6) NOT NULL CHECK (spend >= 0),
  loaded_at timestamptz NOT NULL DEFAULT now(), PRIMARY KEY (campaign_id, stat_date));

-- Неподставленный макрос ({zone_id}, [zone], %zone%) это не зона
CREATE FUNCTION clean_zone(z text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN v ~ '^(\{.*\}|\[[A-Za-z_][A-Za-z0-9_.-]*\]|%%?[A-Za-z_][A-Za-z0-9_.-]*%%?|\$\{?[A-Za-z_][A-Za-z0-9_.-]*\}?)$' THEN '' ELSE v END
  FROM (SELECT replace(replace(replace(replace(replace(replace(coalesce(trim(z),''),'%3A',':'),'%3a',':'),'%7B','{'),'%7b','{'),'%7D','}'),'%7d','}') AS v) x
$$;

CREATE OR REPLACE FUNCTION ingest(p_subid text, p_campaign text, p_zone text, p_clicked_at timestamptz,
                       p_status text, p_conv_id text, p_at timestamptz, p_amount numeric DEFAULT NULL)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE t text; camp text; z text; only_one text;
BEGIN
  SELECT type INTO t FROM opt.status_map WHERE status = lower(trim(p_status));
  IF NOT FOUND THEN
    INSERT INTO opt.unknown_status(status) VALUES (coalesce(lower(trim(p_status)),'<пусто>'))
      ON CONFLICT (status) DO UPDATE SET seen=unknown_status.seen+1, last_seen=now();
    RETURN 'unknown_status';
  END IF;
  IF t IS NULL THEN RETURN 'ignored'; END IF;
  IF coalesce(trim(p_subid),'')='' THEN RETURN 'no_subid'; END IF;
  z := opt.clean_zone(p_zone);
  SELECT campaign_id INTO camp FROM opt.campaign_cfg WHERE campaign_id=trim(p_campaign);
  -- ID кампании не передан, но зона в формате YouTarget и кампания одна: привязка однозначна
  IF camp IS NULL AND coalesce(trim(p_campaign),'')='' AND z ~ '^[0-9]+:' THEN
    SELECT CASE WHEN count(*)=1 THEN min(campaign_id) END INTO only_one FROM opt.campaign_cfg WHERE network='youtarget' AND mode<>'off';
    camp := only_one;
  END IF;
  INSERT INTO opt.click(subid,campaign_id,zone_id,clicked_at)
  VALUES (trim(p_subid), coalesce(camp,'other'), z, coalesce(p_clicked_at,p_at,now())) ON CONFLICT DO NOTHING;

  IF t IN ('qualified','unqualified') THEN
    INSERT INTO opt.qual_log VALUES (coalesce(nullif(p_conv_id,''), trim(p_subid)||':qual'), trim(p_subid), t='qualified', coalesce(p_at,now()))
    ON CONFLICT (conv_id) DO UPDATE SET ok=excluded.ok, at=excluded.at;
    IF (SELECT ok FROM opt.qual_log WHERE subid=trim(p_subid) ORDER BY at DESC, ok LIMIT 1) THEN t := 'qualified';
    ELSE  -- откат; купивший лид остаётся квалифицированным
      DELETE FROM opt.event e WHERE e.subid=trim(p_subid) AND e.type='qualified'
        AND NOT EXISTS (SELECT 1 FROM opt.event s WHERE s.subid=e.subid AND s.type='sale');
      t := 'message';
    END IF;
  END IF;
  INSERT INTO opt.event(subid,type,ext_id,happened_at,amount)
  SELECT trim(p_subid), x, CASE WHEN x='sale' THEN coalesce(p_conv_id,'') ELSE '' END, coalesce(p_at,now()), CASE WHEN x='sale' THEN p_amount END
  FROM unnest(CASE t WHEN 'sale' THEN ARRAY['message','qualified','sale'] WHEN 'qualified' THEN ARRAY['message','qualified'] ELSE ARRAY[t] END) x
  ON CONFLICT DO NOTHING;
  RETURN 'ok';
END $$;

-- Отчёт Keitaro report/build за один день одной кампании. Необязательный источник: сбой расчёту не мешает
CREATE FUNCTION load_visits(p_campaign text, p_day date, p jsonb, p_zone_col text, p_camp_col text DEFAULT NULL) RETURNS int LANGUAGE plpgsql AS $$
DECLARE n int := 0; num text := '^[0-9]+([.][0-9]+)?$'; got int; why text; solo boolean;
BEGIN
  IF jsonb_typeof(p->'rows') = 'array' THEN
    got := jsonb_array_length(p->'rows');
    IF EXISTS (SELECT 1 FROM jsonb_array_elements(p->'rows') x WHERE coalesce(x->>'clicks','') !~ num OR coalesce(x->>'lp_clicks','') !~ num) THEN why := 'в отчёте нет clicks или lp_clicks';
    -- зоны, не влезшие в ответ, выглядели бы как «ноль визитов»: неполному отчёту верить нельзя
    ELSIF (CASE WHEN p->>'total' ~ num THEN (p->>'total')::numeric > got ELSE got >= 50000 END) THEN why := format('отчёт обрезан: строк %s из %s', got, coalesce(p->>'total','?')); END IF;
  ELSE why := left(coalesce(p->>'error',p->>'message','неожиданный ответ'),120); END IF;
  IF why IS NOT NULL THEN
    PERFORM opt.notify('warn','visits:'||p_campaign||':'||to_char(current_date,'IYYY-IW'), format('Кампания %s: клики ленда из Keitaro не загружены (%s). Зоны сужу только по лидам, это медленнее.',p_campaign,why));
    RETURN 0;
  END IF;
  SELECT count(*)=1 INTO solo FROM opt.campaign_cfg WHERE network='youtarget' AND mode<>'off';
  DELETE FROM opt.zone_visit WHERE campaign_id=p_campaign AND stat_date=p_day;
  INSERT INTO opt.zone_visit(campaign_id,zone_id,stat_date,visits,lp_clicks,bots)
  SELECT p_campaign, z, p_day, sum((x->>'clicks')::numeric)::bigint, sum((x->>'lp_clicks')::numeric)::bigint,
         sum(CASE WHEN x->>'bots' ~ num THEN (x->>'bots')::numeric ELSE 0 END)::bigint
  FROM jsonb_array_elements(p->'rows') x, opt.clean_zone(x->>p_zone_col) z, opt.clean_zone(x->>p_camp_col) k
  -- та же привязка, что у лидов: по ID кампании, а без него по виду зоны, если кампания одна
  WHERE p_camp_col IS NULL OR k=p_campaign OR (k='' AND solo AND z ~ '^[0-9]+:') GROUP BY z;
  GET DIAGNOSTICS n = ROW_COUNT;
  -- визитов не было: это тоже факт. Строка-отметка, что день загружен
  IF n = 0 THEN INSERT INTO opt.zone_visit(campaign_id,zone_id,stat_date,visits,lp_clicks) VALUES (p_campaign,'',p_day,0,0); END IF;
  RETURN n;
END $$;

CREATE FUNCTION load_totals(p_campaign text, p jsonb) RETURNS int LANGUAGE plpgsql AS $$
DECLARE n int := 0;
BEGIN
  IF jsonb_typeof(p->'items') = 'array' THEN
    INSERT INTO opt.campaign_spend(campaign_id,stat_date,spend)
    SELECT p_campaign, left(i->>'datetime',10)::date, v::numeric FROM (
      SELECT i, CASE jsonb_typeof(i->'advspent') WHEN 'object' THEN i->'advspent'->>'current' ELSE i->>'advspent' END AS v FROM jsonb_array_elements(p->'items') i) x
    WHERE i->>'datetime' ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}' AND v ~ '^[0-9]+([.][0-9]+)?$'
    ON CONFLICT (campaign_id,stat_date) DO UPDATE SET spend=excluded.spend, loaded_at=now();
    GET DIAGNOSTICS n = ROW_COUNT;
  END IF;
  RETURN n;
END $$;

CREATE FUNCTION load_limits(p_campaign text, p jsonb) RETURNS void LANGUAGE sql AS $$
  UPDATE opt.campaign_cfg SET day_limit = CASE WHEN p->>'limit_money_day' ~ '^[0-9]+([.][0-9]+)?$' THEN nullif((p->>'limit_money_day')::float8,0) END
  WHERE campaign_id=p_campaign AND p ? 'limit_money_day'
$$;

-- Расход за день по самому полному разрезу сети. Итог больше суммы зон вдвое похож на другую валюту: ему не верим
CREATE VIEW v_day_spend AS
SELECT campaign_id, stat_date, coalesce(z.spend,0)::float8 AS zones, t.spend::float8 AS total,
       (CASE WHEN t.spend > coalesce(z.spend,0) AND t.spend <= 2*z.spend THEN t.spend ELSE coalesce(z.spend,0) END)::float8 AS spend
FROM (SELECT campaign_id, stat_date, sum(spend) AS spend FROM opt.zone_spend GROUP BY 1,2) z FULL JOIN opt.campaign_spend t USING (campaign_id, stat_date);

-- Клики зоны за те же дни, что и расход: только дни, за которые отчёт Keitaro загружен, и только полные
CREATE VIEW v_zone_click AS
SELECT s.campaign_id, s.zone_id, sum(s.spend)::float8 AS spend, sum(s.impressions)::float8 AS imps,
       coalesce(sum(v.visits),0)::bigint AS visits, coalesce(sum(v.lp_clicks),0)::bigint AS lp_clicks
FROM opt.zone_spend s JOIN opt.campaign_cfg c USING (campaign_id)
JOIN (SELECT DISTINCT campaign_id, stat_date FROM opt.zone_visit WHERE loaded_at >= stat_date+1) d USING (campaign_id, stat_date)
LEFT JOIN opt.zone_visit v USING (campaign_id, zone_id, stat_date)
LEFT JOIN opt.zone_state st USING (campaign_id, zone_id)
WHERE s.stat_date < current_date AND s.stat_date >= current_date-c.lookback_days AND s.stat_date >= coalesce(st.stats_from,'2000-01-01')
GROUP BY 1,2;

-- Можно ли верить кликам и сколько должен стоить клик.
-- seen: Keitaro видит визиты хотя бы половины заметных зон. usable: клики ленда вообще считаются и их не меньше, чем лидов.
-- Доля клик → лид берётся по зонам с лидами: накрученные клики мусорных зон иначе занизили бы цель и погубили честные.
CREATE FUNCTION click_basis(p_campaign text) RETURNS TABLE (loaded boolean, seen boolean, usable boolean, match float8, ctr float8, cr float8, target_click float8, blind_spend float8, spend float8)
LANGUAGE sql STABLE AS $$
  WITH z AS (SELECT k.*, coalesce(m.n,0) AS leads FROM opt.v_zone_click k LEFT JOIN (
      SELECT k.zone_id, count(DISTINCT e.subid) AS n FROM opt.click k JOIN opt.event e USING (subid) JOIN opt.campaign_cfg c USING (campaign_id)
      WHERE k.campaign_id=p_campaign AND e.type='message' AND k.clicked_at < current_date AND k.clicked_at >= current_date-c.lookback_days
        AND k.clicked_at::date IN (SELECT stat_date FROM opt.zone_visit WHERE campaign_id=p_campaign) GROUP BY 1) m USING (zone_id) WHERE k.campaign_id=p_campaign),
  a AS (SELECT count(*) AS n, sum(imps) AS imps, sum(visits)::float8 AS visits, sum(lp_clicks)::float8 AS clicks, sum(leads)::float8 AS leads, sum(spend) AS spend,
      count(*) FILTER (WHERE imps >= 200) AS big, count(*) FILTER (WHERE imps >= 200 AND visits >= 0.3*imps) AS big_seen,
      sum(spend) FILTER (WHERE imps >= 200 AND visits < 0.05*imps) AS blind,
      sum(leads) FILTER (WHERE leads > 0)::float8 AS l1, sum(lp_clicks) FILTER (WHERE leads > 0)::float8 AS c1 FROM z),
  b AS (SELECT a.*, CASE WHEN big >= 5 THEN big_seen >= 0.5*big WHEN imps >= 1000 THEN visits >= 0.3*imps END AS s,
      least(0.5, greatest(0.04, (coalesce(l1,0)+8)/(coalesce(c1,0)+100))) AS r FROM a)
  SELECT coalesce(n,0) > 0, s, coalesce(s AND clicks >= 50 AND clicks >= leads, false), visits/nullif(imps,0), clicks/nullif(visits,0), r, r*c.target_msg, coalesce(blind,0), coalesce(spend,0)
  FROM b, opt.campaign_cfg c WHERE c.campaign_id=p_campaign
$$;

-- Отсев по кликам. Только отключает и только зоны без единого лида: клики легко накрутить, поэтому хвалить за них нельзя
-- Сводки считаем один раз: иначе планировщик пересчитывает их для каждой зоны, и на сотнях зон расчёт длится часами.
CREATE FUNCTION click_kills(p_campaign text) RETURNS TABLE (zone_id text, rule text, t_spend float8, events bigint, expected float8, p float8) LANGUAGE sql STABLE SET enable_nestloop = off SET jit = off AS $$
  WITH b AS MATERIALIZED (SELECT * FROM opt.click_basis(p_campaign)),
  k AS MATERIALIZED (SELECT * FROM opt.v_zone_click WHERE campaign_id=p_campaign),
  v AS MATERIALIZED (SELECT z.zone_id FROM opt.v_zone z WHERE z.campaign_id=p_campaign AND z.msgs=0 AND z.quals=0 AND z.sales=0)
  SELECT x.zone_id, x.rule, x.spend, x.n, x.e, x.p FROM (
    SELECT k.zone_id, r.rule, k.spend, r.n, r.e, opt.poisson_cdf(r.n, r.e) AS p, r.a, row_number() OVER (PARTITION BY k.zone_id ORDER BY r.ord) AS o
    FROM k JOIN v ON v.zone_id=k.zone_id CROSS JOIN b JOIN opt.campaign_cfg c ON c.campaign_id=p_campaign
    CROSS JOIN LATERAL (VALUES
      -- показы списаны, а визитов почти нет, хотя остальные зоны Keitaro видит: страница у посетителя не открывается
      (1,'no_visits',  k.visits,    0.2*b.match*k.imps,               c.alpha_strict, b.seen AND k.imps >= 300 AND k.visits < 0.05*k.imps),
      (2,'click_cost', k.lp_clicks, k.spend/(b.target_click*c.tol_click), c.alpha,    b.usable AND k.visits >= 0.3*k.imps)) r(ord,rule,n,e,a,on_)
    WHERE r.on_) x WHERE x.p <= x.a AND x.o = 1
$$;

-- Потолки кампании считаются по полному расходу, а не по сумме зон
CREATE OR REPLACE VIEW v_campaign_status AS
WITH a AS (
  SELECT c.*,
    (SELECT coalesce(sum(spend),0)::float8 FROM opt.v_day_spend s WHERE s.campaign_id=c.campaign_id
       AND s.stat_date >= current_date-c.lookback_days AND s.stat_date < current_date-c.sale_lag_days AND s.stat_date <= c.quality_through) AS spend_matured,
    (SELECT count(DISTINCT e.subid) FROM opt.event e JOIN opt.click k USING (subid) WHERE k.campaign_id=c.campaign_id AND e.type='sale'
       AND k.clicked_at >= current_date-c.lookback_days) AS sales,
    (SELECT coalesce(sum(spend),0)::float8 FROM opt.v_day_spend s WHERE s.campaign_id=c.campaign_id
       AND s.stat_date >= current_date-c.lookback_days AND s.stat_date < current_date) AS spend,
    (SELECT coalesce(sum(spend),0)::float8 FROM opt.v_day_spend s WHERE s.campaign_id=c.campaign_id
       AND s.stat_date >= current_date-7 AND s.stat_date < current_date) AS spend_7d,
    (SELECT min(stat_date) FROM opt.v_day_spend s WHERE s.campaign_id=c.campaign_id AND s.spend>0) AS first_day,
    (SELECT count(DISTINCT e.subid) FROM opt.event e JOIN opt.click k USING (subid) WHERE k.campaign_id=c.campaign_id AND e.type='message'
       AND k.clicked_at >= current_date-c.lookback_days AND k.clicked_at < current_date) AS leads,
    (SELECT count(DISTINCT e.subid) FROM opt.event e JOIN opt.click k USING (subid) WHERE k.campaign_id=c.campaign_id AND e.type='message'
       AND k.clicked_at >= current_date-7 AND k.clicked_at < current_date) AS leads_7d,
    (SELECT count(DISTINCT e.subid) FROM opt.event e JOIN opt.click k USING (subid) WHERE k.campaign_id=c.campaign_id AND e.type='qualified'
       AND k.clicked_at >= current_date-c.lookback_days AND k.clicked_at < current_date) AS quals,
    (SELECT count(DISTINCT e.subid) FROM opt.event e JOIN opt.click k USING (subid) WHERE k.campaign_id=c.campaign_id AND e.type='sale'
       AND k.clicked_at >= current_date-c.lookback_days AND k.clicked_at < current_date-c.sale_lag_days AND k.clicked_at < c.quality_through+1) AS sales_matured,
    opt.eff_mode(c) AS eff
  FROM opt.campaign_cfg c)
SELECT campaign_id, eff AS mode, spend, leads, quals, sales, spend_7d, leads_7d, spend_matured,
  spend/nullif(leads,0) AS cost_per_lead, spend_7d/nullif(leads_7d,0) AS cost_per_lead_7d, spend/nullif(quals,0) AS cost_per_qual, spend/nullif(sales,0) AS cac,
  target_msg, target_qual, target_sale, max_cac, paused_at,
  CASE WHEN opt.poisson_cdf(sales_matured, spend_matured/max_cac) <= alpha THEN 'stop'
       WHEN opt.poisson_cdf(sales_matured, spend_matured/target_sale) <= alpha THEN 'above_target' ELSE 'ok' END AS sale_status,
  -- остановка по лидам: только после недели работы, чтобы чистка зон успела сработать
  CASE WHEN first_day <= current_date-7 AND spend_7d >= lead_stop_spend
         AND opt.poisson_cdf(leads_7d, spend_7d/(target_msg*max_cac/target_sale)) <= alpha THEN 'stop'
       WHEN opt.poisson_cdf(leads_7d, spend_7d/target_msg) <= alpha THEN 'above_target' ELSE 'ok' END AS lead_status,
  sales_matured
FROM a WHERE network='youtarget';

CREATE OR REPLACE FUNCTION health(p_campaign text) RETURNS jsonb LANGUAGE sql STABLE AS $$
  WITH c AS (SELECT * FROM opt.campaign_cfg WHERE campaign_id = p_campaign),
  d AS (SELECT
    (SELECT extract(epoch FROM now()-spend_loaded_at)/3600 FROM c) AS spend_age_h,
    (SELECT extract(epoch FROM now()-events_loaded_at)/3600 FROM c) AS events_age_h,
    (SELECT sum(spend) FROM opt.zone_spend WHERE campaign_id=p_campaign AND stat_date=current_date-1)::float8 AS spend_y,
    (SELECT sum(spend) FROM opt.zone_spend WHERE campaign_id=p_campaign AND stat_date BETWEEN current_date-8 AND current_date-2)::float8 AS spend_b,
    (SELECT count(*) FROM opt.event e JOIN opt.click k USING(subid) WHERE k.campaign_id=p_campaign AND e.type='message'
        AND k.clicked_at >= current_date-1 AND k.clicked_at < current_date) AS msg_y,
    (SELECT count(*) FROM opt.event e JOIN opt.click k USING(subid) WHERE k.campaign_id=p_campaign AND e.type='message'
        AND k.clicked_at >= current_date-8 AND k.clicked_at < current_date-1) AS msg_b,
    (SELECT sum(spend) FROM opt.zone_spend WHERE campaign_id=p_campaign AND stat_date < current_date AND stat_date >= current_date-8)::float8 AS spend_all,
    (SELECT avg((k.zone_id<>'')::int) FROM opt.event e JOIN opt.click k USING(subid) WHERE k.campaign_id=p_campaign
        AND e.type='message' AND k.clicked_at >= current_date-3)::float8 AS match_rate),
  x AS (SELECT d.*, c.target_msg, c.max_cac, c.target_sale,
          CASE WHEN spend_b > 0 AND msg_b > 0 AND spend_y > 0 THEN opt.poisson_cdf(msg_y, 0.5*msg_b*spend_y/spend_b) END AS p_drop
        FROM d, c),
  b AS (SELECT * FROM opt.click_basis(p_campaign)),
  f AS (SELECT x.*, b.seen, b.match, b.blind_spend/nullif(b.spend,0) AS blind,
      coalesce(spend_age_h < 3 AND events_age_h < 3, false) AS fresh,
      coalesce(match_rate >= 0.9, true) AS matched,
      coalesce(p_drop > 0.01, true) AS funnel_alive,
      -- новая кампания: расход уже заметен, а лидов нет вообще. Похоже на неработающий постбэк, а не на плохие зоны
      NOT (coalesce(spend_all,0) >= 15*target_msg*max_cac/target_sale AND msg_y + msg_b = 0) AS ever_alive,
      -- Keitaro не видит визитов большинства зон. Если лиды с зонами всё же приходят, решать можно по ним
      coalesce(b.seen, true) OR coalesce(match_rate >= 0.9, false) AS visible
    FROM x LEFT JOIN b ON true)
  SELECT jsonb_build_object('spend_age_h', round(spend_age_h::numeric,1), 'events_age_h', round(events_age_h::numeric,1),
    'match_rate', round(match_rate::numeric,2), 'msg_yesterday', msg_y, 'spend_yesterday', round(coalesce(spend_y,0)::numeric,2), 'p_drop', p_drop,
    'fresh', fresh, 'matched', matched, 'funnel_alive', funnel_alive, 'ever_alive', ever_alive, 'visible', visible, 'visits_match', round(match::numeric,2), 'blind_share', round(blind::numeric,2),
    'healthy', fresh AND matched AND funnel_alive AND ever_alive AND visible) FROM f
$$;

CREATE OR REPLACE FUNCTION decide(p_campaign text) RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE c opt.campaign_cfg; h jsonb; r bigint; md text; st text; total7 float8; used7 float8; cap float8; big boolean; big_used boolean; z record;
BEGIN
  IF current_setting('TimeZone') <> 'Europe/Moscow' THEN RAISE EXCEPTION 'Сессия должна быть в Europe/Moscow, сейчас %', current_setting('TimeZone'); END IF;
  SELECT * INTO STRICT c FROM opt.campaign_cfg WHERE campaign_id = p_campaign FOR UPDATE;
  md := opt.eff_mode(c);
  h := opt.health(p_campaign);
  INSERT INTO opt.run(campaign_id, healthy, health) VALUES (p_campaign, (h->>'healthy')::bool, h) RETURNING id INTO r;
  IF md = 'off' OR NOT (h->>'healthy')::bool THEN RETURN r; END IF;
  -- недоехавшее вчерашнее решение устарело: пересчитываем на свежих данных
  UPDATE opt.decision SET status='expired' WHERE campaign_id=p_campaign AND level='zone' AND status='queued' AND rule<>'rollback'; -- #9: откат заказал человек, он не устаревает
  st := CASE md WHEN 'shadow' THEN 'shadow' ELSE 'queued' END;

  SELECT coalesce(sum(spend_7d),0) INTO total7 FROM opt.v_zone WHERE campaign_id=p_campaign AND (state<>'killed' OR since >= current_date);
  SELECT coalesce(sum(v.spend_7d),0) INTO used7 FROM opt.v_zone v WHERE v.campaign_id=p_campaign AND EXISTS (
    SELECT 1 FROM opt.decision d WHERE d.campaign_id=p_campaign AND d.level='zone' AND d.unit_id=v.zone_id
      AND d.action='kill' AND d.status IN ('sending','applied') AND d.created_at >= current_date);
  cap := greatest(c.max_kill_share * total7, c.kill_floor);
  big_used := false;

  -- 1. отключение: собственный провал зоны или провал источника при том, что сама зона не лучше лимита
  FOR z IN
    WITH src AS (
      SELECT s.source_id, k.* FROM (
        SELECT source_id, sum(spend) sp, sum(spend_quality) sq, sum(spend_matured) sm, sum(msgs)::bigint m, sum(quals_closed)::bigint q, sum(sales_matured)::bigint sa
        FROM opt.v_zone WHERE campaign_id=p_campaign AND source_id<>'' AND (state<>'killed' OR kill_rule LIKE 'source_%')
        GROUP BY 1 HAVING count(*) >= 3) s
      CROSS JOIN LATERAL opt.kill_test(c, c.alpha_strict, s.sp, s.sq, s.sm, s.m, s.q, s.sa) k)
    SELECT v.zone_id, v.spend_7d, v.weight, coalesce(k.rule, ck.rule, 'source_'||src.rule) AS rule, coalesce(k.t_spend, ck.t_spend, src.t_spend) t_spend,
           coalesce(k.events, ck.events, src.events) events, coalesce(k.expected, ck.expected, src.expected) expected, coalesce(k.p, ck.p, src.p) p
    FROM opt.v_zone v
    LEFT JOIN LATERAL opt.kill_test(c, c.alpha, v.spend, v.spend_quality, v.spend_matured, v.msgs, v.quals_closed, v.sales_matured) k ON true
    LEFT JOIN opt.click_kills(p_campaign) ck ON ck.zone_id=v.zone_id
    LEFT JOIN src ON src.source_id=v.source_id AND v.sales=0 AND v.msgs < v.spend/(c.target_msg*c.tol_msg)
    WHERE v.campaign_id=p_campaign AND v.state<>'killed' AND NOT v.locked AND (k.rule IS NOT NULL OR ck.rule IS NOT NULL OR src.rule IS NOT NULL)
    ORDER BY v.spend_7d DESC, coalesce(k.p, ck.p, src.p), v.zone_id
  LOOP
    big := z.spend_7d > cap;
    -- зона крупнее суточного лимита: нужен строгий порог, и не больше одной в день
    CONTINUE WHEN big AND (big_used OR z.p > c.alpha_strict);
    CONTINUE WHEN NOT big AND used7 + z.spend_7d > cap;
    INSERT INTO opt.decision(run_id,campaign_id,unit_id,action,rule,spend,events,expected,p_value,old_weight,status)
    VALUES (r,p_campaign,z.zone_id,'kill',z.rule,z.t_spend,z.events,z.expected,z.p,z.weight,st) ON CONFLICT DO NOTHING;
    IF FOUND THEN IF big THEN big_used := true; ELSE used7 := used7 + z.spend_7d; END IF; END IF;
  END LOOP;

  -- 2. возврат: после отключения пришла продажа, и тест больше не проваливается
  INSERT INTO opt.decision(run_id,campaign_id,unit_id,action,rule,spend,events,old_weight,status)
  SELECT r,p_campaign,v.zone_id,'restore',CASE WHEN v.last_sale_at > v.since THEN 'late_sale' ELSE 'late_lead' END,v.spend,v.sales,v.weight,st FROM opt.v_zone v
  WHERE v.campaign_id=p_campaign AND v.state='killed' AND NOT v.locked
    AND (v.last_sale_at > v.since OR (v.kill_rule IN ('click_cost','no_visits') AND v.msgs > 0))  -- отсеяли по кликам, а лид всё же пришёл
    AND NOT EXISTS (SELECT 1 FROM opt.kill_test(c,c.alpha,v.spend,v.spend_quality,v.spend_matured,v.msgs,v.quals_closed,v.sales_matured))
  ON CONFLICT DO NOTHING;

  -- 3. повторный тест: одна попытка на зону, до 5 в день, только если провал был неявным
  INSERT INTO opt.decision(run_id,campaign_id,unit_id,action,rule,old_weight,new_weight,status)
  SELECT r,p_campaign,s.zone_id,'retest','cooldown',s.weight,s.weight,st FROM -- на прежней ставке: на 30% зона могла бы не выиграть ни одного показа
     opt.zone_state s
  WHERE s.campaign_id=p_campaign AND s.state='killed' AND NOT s.locked AND s.stats_from='2000-01-01'
    AND s.kill_p > 0.005 AND s.kill_rule NOT LIKE 'source_%' AND s.since < now() - make_interval(days => c.retest_days)
    AND NOT opt.in_holdout(s.zone_id, c.holdout_percent) AND c.coeff_scale IS NOT NULL
  ORDER BY s.since LIMIT 5 ON CONFLICT DO NOTHING;

  -- 4. ставку снизили, а win-rate рухнул: зону не отключили, а тихо задушили. Возвращаем ставку, судить её будет обычный тест
  IF c.coeff_scale IS NOT NULL THEN
    INSERT INTO opt.decision(run_id,campaign_id,unit_id,action,rule,spend,old_weight,new_weight,status)
    SELECT r,p_campaign,x.zone_id,'weight','win_rate',v.spend,x.new_weight,x.old_weight,st
    FROM opt.collapsed(p_campaign) x JOIN opt.v_zone v ON v.campaign_id=p_campaign AND v.zone_id=x.zone_id AND NOT v.locked
    WHERE NOT EXISTS (SELECT 1 FROM opt.decision d WHERE d.run_id=r AND d.unit_id=x.zone_id) ON CONFLICT DO NOTHING;
  END IF;

  -- 5. коэффициент = ценность показа * bid_share / базовый CPM. От показов, а не от расхода: расход сам зависит от коэффициента
  IF c.coeff_scale IS NOT NULL THEN
    INSERT INTO opt.decision(run_id,campaign_id,unit_id,action,rule,spend,events,old_weight,new_weight,status)
    SELECT r,p_campaign,q.zone_id,'weight','value_'||c.bid_event,q.spend,q.n,q.weight,greatest(q.w,coalesce(q.floor,0)),st
    FROM (SELECT v.zone_id, v.spend, v.weight, ev.n,
                 -- вероятность таких слабых цифр, если бы на нынешней ставке событие стоило ровно по цели
                 opt.poisson_cdf(ev.n, v.imps*c.base_cpm/1000*v.weight/ev.target) AS p_ok,
                 -- ниже этой ставки win-rate уже падал
                 (SELECT max(d.new_weight) FROM opt.decision d WHERE d.campaign_id=p_campaign AND d.unit_id=v.zone_id AND d.rule='win_rate'
                    AND d.status='applied' AND d.applied_at > now()-make_interval(days => c.retest_days)) AS floor,
                 round(least(c.weight_max, greatest(c.weight_min, c.bid_share * ev.target * (ev.n + c.prior_spend/ev.target)
                   / (v.imps*c.base_cpm/1000 + c.prior_spend)))::numeric,2)::float8 AS w
          FROM opt.v_zone v
          CROSS JOIN LATERAL (SELECT CASE c.bid_event WHEN 'message' THEN v.msgs ELSE v.quals END AS n,
                                     CASE c.bid_event WHEN 'message' THEN c.target_msg ELSE c.target_qual END AS target) ev
          WHERE v.campaign_id=p_campaign AND v.state<>'killed' AND NOT v.locked AND v.imps >= c.weight_min_imps) q
    WHERE abs(greatest(q.w,coalesce(q.floor,0)) - q.weight) >= c.weight_step - 1e-9
      AND (q.w > q.weight OR q.p_ok <= c.alpha_cut)  -- снижаем только при свидетельствах, что событие дороже цели
      AND NOT EXISTS (SELECT 1 FROM opt.decision d WHERE d.run_id=r AND d.unit_id=q.zone_id)
    ON CONFLICT DO NOTHING;
  END IF;
  RETURN r;
END $$;

UPDATE click SET zone_id=clean_zone(zone_id) WHERE zone_id<>clean_zone(zone_id);

CREATE OR REPLACE FUNCTION sync_config(p jsonb) RETURNS int LANGUAGE plpgsql AS $$
DECLARE id text; n int := 0; ov text;
  m text := coalesce(nullif(p->>'mode',''),'auto');
  tm float8 := coalesce(nullif(p->>'target_lead','')::float8, 0.69);
  tq float8 := coalesce(nullif(p->>'target_qual','')::float8, 2.78);
  ts float8 := coalesce(nullif(p->>'target_cac','')::float8, 100);
  mx float8 := coalesce(nullif(p->>'max_cac','')::float8, 200);
  cpm float8 := coalesce(nullif(p->>'base_cpm','')::float8, 1.5);
  top float8 := nullif(p->>'max_cpm','')::float8;
  ho int := coalesce(nullif(p->>'holdout_percent','')::int, 0);
BEGIN
  -- новая кампания подчиняется уже включённому рубильнику: make off и make shadow действуют и на неё
  SELECT min(override_mode) INTO ov FROM opt.campaign_cfg WHERE network='youtarget' AND managed HAVING count(*)=count(override_mode) AND count(DISTINCT override_mode)=1;
  FOR id IN SELECT DISTINCT trim(x) FROM unnest(string_to_array(coalesce(p->>'campaign_ids',''), ',')) x WHERE trim(x) <> '' LOOP
    IF id !~ '^[0-9]+$' THEN RAISE EXCEPTION 'YOUTARGET_CAMPAIGN_IDS: "%" не похоже на ID кампании', id; END IF;
    INSERT INTO opt.campaign_cfg AS c (campaign_id,mode,target_msg,target_qual,target_sale,max_cac,base_cpm,holdout_percent,initial_msg,initial_qual,initial_cpm,override_mode,max_cpm)
    VALUES (id,m,tm,tq,ts,mx,cpm,ho,tm,tq,cpm,ov,top)
    ON CONFLICT (campaign_id) DO UPDATE SET managed=true, max_cpm=top, mode=m, target_sale=ts, max_cac=mx, holdout_percent=ho,
      target_msg  = CASE WHEN c.initial_msg  IS DISTINCT FROM tm THEN tm ELSE c.target_msg END,
      target_qual = CASE WHEN c.initial_qual IS DISTINCT FROM tq THEN tq ELSE c.target_qual END,
      base_cpm    = CASE WHEN c.initial_cpm  IS DISTINCT FROM cpm THEN cpm ELSE c.base_cpm END,
      initial_msg=tm, initial_qual=tq, initial_cpm=cpm, updated_at=now();
    n := n+1;
  END LOOP;
  IF n = 0 THEN RAISE EXCEPTION 'YOUTARGET_CAMPAIGN_IDS пуст: автопилоту нечем управлять'; END IF;
  -- кампании, убранные из .env, выходят из управления; неотправленное по ним отменяется
  UPDATE opt.campaign_cfg SET mode='off', managed=false, updated_at=now() WHERE network='youtarget' AND managed
    AND NOT campaign_id = ANY (SELECT trim(x) FROM unnest(string_to_array(p->>'campaign_ids', ',')) x);
  UPDATE opt.decision d SET status='expired', api_response=jsonb_build_object('why','кампания убрана из .env')
    FROM opt.campaign_cfg c WHERE c.campaign_id=d.campaign_id AND NOT c.managed AND d.status IN ('queued','waiting');
  RETURN n;
END $$;

CREATE OR REPLACE FUNCTION load_campaign(p_campaign text, p jsonb) RETURNS void LANGUAGE plpgsql AS $$
DECLARE c opt.campaign_cfg; cost float8 := nullif(p->>'cost','')::float8;
BEGIN
  SELECT * INTO STRICT c FROM opt.campaign_cfg WHERE campaign_id=p_campaign;
  IF cost > 0 AND cost/c.base_cpm BETWEEN 0.2 AND 5 THEN UPDATE opt.campaign_cfg SET bid_since=CASE WHEN abs(cost/base_cpm-1) > 0.005 THEN current_date ELSE bid_since END, base_cpm=cost WHERE campaign_id=p_campaign;
  ELSIF cost > 0 THEN PERFORM opt.notify('warn','cost:'||p_campaign||':'||cost,
    format('Кампания %s: ставка в кабинете %s сильно отличается от BASE_CPM %s. Проверьте валюту; пока считаю по BASE_CPM.',p_campaign,cost,c.base_cpm)); END IF;
  -- автопилот остановил, а кампания работает: её запустил человек, неделю не спорим
  IF (p->>'is_running')::boolean AND c.paused_at < now()-interval '1 hour'
     AND NOT EXISTS (SELECT 1 FROM opt.decision WHERE campaign_id=p_campaign AND action IN ('pause','resume') AND status IN ('queued','sending')) THEN
    UPDATE opt.campaign_cfg SET paused_at=NULL, paused_rule=NULL WHERE campaign_id=p_campaign;
    INSERT INTO opt.decision(campaign_id,level,unit_id,action,rule,status,applied_at) VALUES (p_campaign,'campaign',p_campaign,'resume','manual','applied',now());
    PERFORM opt.notify('info','manualstart:'||p_campaign||':'||current_date, format('Кампания %s запущена вручную. Неделю не останавливаю её из-за цены, зоны чищу как обычно.',p_campaign));
  END IF;
  IF p->>'optimization_type' IS NOT NULL THEN PERFORM opt.notify('alert','optim:'||p_campaign||':'||current_date,
    format('Кампания %s: включена оптимизация YouTarget (%s). Она блокирует коэффициенты, выключите её.',p_campaign,p->>'optimization_type')); END IF;
END $$;

CREATE OR REPLACE FUNCTION claim_calls(p_limit int DEFAULT 100)
RETURNS TABLE (decision_id bigint, seq int, method text, path text, body jsonb, verify_path text) LANGUAGE plpgsql AS $$
DECLARE lost text;
BEGIN
  -- n8n упал посередине: PUT идемпотентны, повторяем
  UPDATE opt.decision SET status='queued' WHERE status='sending' AND claimed_at < now() - interval '15 minutes';
  -- #4, #5: очередь не переживает ни удаление кампании из .env, ни закрепление зоны. Исключение: откат, заказанный человеком
  UPDATE opt.decision d SET status='expired', api_response=jsonb_build_object('why','кампания убрана из .env')
    FROM opt.campaign_cfg c WHERE c.campaign_id=d.campaign_id AND NOT c.managed AND d.status IN ('queued','waiting');
  UPDATE opt.decision d SET status='expired', api_response=jsonb_build_object('why','зона закреплена: '||coalesce(z.lock_reason,'вручную'))
    FROM opt.zone_state z WHERE z.campaign_id=d.campaign_id AND z.zone_id=d.unit_id AND z.locked AND d.level='zone' AND d.status='queued'
      AND (d.rule<>'rollback' OR z.lock_reason='manual');
  -- #1: неподтверждённый запуск повторяется сутки. Дольше нельзя: старая команда «старт» могла бы включить расход через неделю
  FOR lost IN UPDATE opt.decision d SET status='expired', api_response=coalesce(d.api_response,'{}')||'{"why":"запуск не подтверждён за сутки"}'
      WHERE d.level='campaign' AND d.action='resume' AND d.status='queued' AND d.attempts>0 AND d.created_at < now()-interval '1 day' RETURNING d.campaign_id LOOP
    PERFORM opt.notify('alert','resume:'||lost||':'||current_date, format('Кампания %s: сутки не удаётся запустить, больше не пробую. Проверьте баланс, модерацию и лимиты, затем: ctl.sh resume %s.',lost,lost));
  END LOOP;
  -- #7: чужая отправка завершилась, откат можно ставить в очередь
  UPDATE opt.decision d SET status='queued' WHERE d.status='waiting'
    AND NOT EXISTS (SELECT 1 FROM opt.decision x WHERE x.campaign_id=d.campaign_id AND x.level=d.level AND x.unit_id=d.unit_id AND x.status IN ('queued','sending'));
  RETURN QUERY
  WITH q AS (
    SELECT d.*, c.coeff_scale, c.canary_filter, c.canary_coeff,
           d.action IN ('kill','restore','retest') AS f, d.action IN ('weight','retest') AS w,
           -- #2: у пробной записи своя очередь. Перепроверка (retest) пробной не бывает и место не занимает
           row_number() OVER (PARTITION BY d.campaign_id, d.level, CASE WHEN d.action='retest' THEN 'r' WHEN d.action IN ('kill','restore') THEN 'f' ELSE 'w' END ORDER BY d.id) AS n,
           -- пробная запись этого вида уже в пути: ждём её подтверждения
           EXISTS (SELECT 1 FROM opt.decision x WHERE x.campaign_id=d.campaign_id AND x.level='zone' AND x.status='sending' AND x.action IN ('kill','restore','retest')) AS f_busy,
           EXISTS (SELECT 1 FROM opt.decision x WHERE x.campaign_id=d.campaign_id AND x.level='zone' AND x.status='sending' AND x.action IN ('weight','retest')) AS w_busy
    FROM opt.decision d JOIN opt.campaign_cfg c USING (campaign_id)
    WHERE d.status='queued' AND opt.eff_mode(c)='auto'
      -- остановка кампании бережёт деньги: идёт мимо предохранителя и повторяется до успеха
      AND (d.action IN ('pause','resume') OR (d.attempts < 3 AND (c.breaker_until IS NULL OR c.breaker_until < now())))
      AND (d.level='campaign' OR c.net_editable IS NOT FALSE)
      AND (d.claimed_at IS NULL OR d.claimed_at < now() - interval '5 minutes')
  ), pick AS (
    SELECT q.id FROM q WHERE q.level='campaign'
       OR (q.f AND NOT q.w AND (q.canary_filter OR (q.n=1 AND NOT q.f_busy)))
       OR (q.w AND NOT q.f AND q.coeff_scale IS NOT NULL AND (q.canary_coeff OR (q.n=1 AND NOT q.w_busy)))
       OR (q.f AND q.w AND q.canary_filter AND q.canary_coeff AND q.coeff_scale IS NOT NULL)
    ORDER BY q.level, q.id LIMIT p_limit
  ), upd AS (
    UPDATE opt.decision d SET status='sending', claimed_at=now(), attempts=d.attempts+1
    WHERE d.id IN (SELECT pick.id FROM pick) AND d.status='queued' RETURNING d.*
  )
  SELECT u.id, k.seq, k.method, k.path, k.body,
         CASE u.level WHEN 'campaign' THEN '/campaigns/'||u.campaign_id
           ELSE format('/selective_coeffs?campaign_id=%s&date_from=%s&date_to=%s&currency_num=840&per_page=100&search_term=%s',
                       u.campaign_id, current_date-29, current_date, replace(u.unit_id,':','%3A')) END
  FROM upd u JOIN opt.campaign_cfg c USING (campaign_id)
  CROSS JOIN LATERAL (
    SELECT 1, 'PUT', '/selective_coeffs', jsonb_build_object('campaign_id',u.campaign_id::bigint,'zone_id',u.unit_id,'mode','percent','coeff',u.new_weight*c.coeff_scale)
      WHERE u.action IN ('weight','retest')
    UNION ALL SELECT 2, 'PUT', '/selective_coeffs/filter', jsonb_build_object('campaign_id',u.campaign_id::bigint,'zone_id',u.unit_id,'enabled',u.action<>'kill')
      WHERE u.action IN ('kill','restore','retest')
    UNION ALL SELECT 1, 'PUT', '/campaigns/'||u.campaign_id||'/cost_update', jsonb_build_object('cost',u.new_weight) WHERE u.action='bid'
    UNION ALL SELECT 1, 'POST', '/campaigns/batch/status', jsonb_build_object('ids',jsonb_build_array(u.campaign_id::bigint),'status',CASE u.action WHEN 'pause' THEN 'stop' ELSE 'start' END)
      WHERE u.action IN ('pause','resume')
  ) k(seq,method,path,body)
  ORDER BY u.level, u.id, k.seq;
END $$;

CREATE OR REPLACE FUNCTION finish_decision(p_id bigint, p_codes int[], p_verify jsonb) RETURNS text LANGUAGE plpgsql AS $$
DECLARE d opt.decision; c opt.campaign_cfg; item jsonb; ok boolean; verified boolean := false; why text;
BEGIN
  SELECT * INTO d FROM opt.decision WHERE id=p_id AND status='sending' FOR UPDATE;
  IF d.id IS NULL THEN RETURN 'not_sending'; END IF;
  SELECT * INTO STRICT c FROM opt.campaign_cfg WHERE campaign_id=d.campaign_id FOR UPDATE;
  ok := coalesce(array_length(p_codes,1),0) > 0 AND NOT EXISTS (SELECT 1 FROM unnest(p_codes) x WHERE x IS NULL OR x NOT BETWEEN 200 AND 299);
  IF NOT ok THEN why := 'HTTP '||coalesce(array_to_string(p_codes,',','нет ответа'),'нет ответа');
  ELSIF d.action='bid' THEN
    verified := CASE WHEN p_verify->>'cost' ~ '^[0-9]+([.][0-9]+)?$' THEN abs((p_verify->>'cost')::float8 - d.new_weight) <= 0.005 END;
    IF verified IS NOT TRUE THEN ok := false; why := format('ставка в кабинете %s, ожидалась %s', coalesce(p_verify->>'cost','неизвестна'), d.new_weight); END IF;
  ELSIF d.level='campaign' THEN
    -- #1: и остановка, и запуск подтверждаются чтением; нет признака = не подтверждено
    verified := (p_verify->>'is_running') = CASE d.action WHEN 'pause' THEN 'false' ELSE 'true' END;
    IF verified IS NOT TRUE THEN ok := false; why := CASE d.action WHEN 'pause' THEN 'кампания не остановилась' ELSE 'кампания не запустилась' END; END IF;
  ELSE
    -- #8: годится только массив items; в нём у нашей зоны проверяемые поля обязаны быть нужного типа
    IF jsonb_typeof(p_verify->'items') IS DISTINCT FROM 'array' THEN ok := false; why := 'контрольное чтение не удалось';
    ELSE SELECT x INTO item FROM jsonb_array_elements(p_verify->'items') x WHERE x->>'zone_id'=d.unit_id LIMIT 1; END IF;
    IF ok AND item IS NOT NULL THEN
      IF (d.action IN ('kill','restore','retest') AND jsonb_typeof(item->'enabled') IS DISTINCT FROM 'boolean')
         OR (d.action IN ('weight','retest') AND coalesce(item->>'coeff','') !~ '^-?[0-9]+([.][0-9]+)?$') THEN
        ok := false; why := 'контрольное чтение вернуло зону в неожиданном виде';
      ELSE
        verified := (d.action NOT IN ('kill','restore','retest') OR (item->>'enabled')::boolean = (d.action<>'kill'))
                AND (d.action NOT IN ('weight','retest') OR abs((item->>'coeff')::float8/c.coeff_scale - d.new_weight) <= 0.0051);
        IF verified IS NOT TRUE THEN ok := false; why := format('в сети enabled=%s coeff=%s, ожидалось другое',item->>'enabled',item->>'coeff'); END IF;
      END IF;
    END IF; -- зоны нет в выдаче за 30 дней: верим кодам ответа, но canary этим не подтверждаем
  END IF;

  IF NOT ok THEN
    UPDATE opt.decision SET status=CASE WHEN attempts>=3 AND (level='zone' OR action='bid') THEN 'failed' ELSE 'queued' END, api_response=jsonb_build_object('codes',p_codes,'why',why) WHERE id=p_id;
    UPDATE opt.campaign_cfg SET fail_streak=fail_streak+1 WHERE campaign_id=d.campaign_id RETURNING * INTO c;
    IF c.fail_streak >= 3 THEN
      UPDATE opt.campaign_cfg SET breaker_until=now()+interval '6 hours', fail_streak=0, canary_filter=false, canary_coeff=false WHERE campaign_id=d.campaign_id;
      PERFORM opt.notify('alert','breaker:'||d.campaign_id||':'||to_char(now(),'YYYY-MM-DD HH24'),
        format('Кампания %s: 3 ошибки записи подряд, изменения остановлены на 6 часов. Последняя: %s',d.campaign_id,why));
    END IF;
    RETURN 'retry: '||why;
  END IF;

  UPDATE opt.decision SET status='applied', applied_at=now(), api_response=jsonb_build_object('codes',p_codes,'verified',verified) WHERE id=p_id;
  UPDATE opt.campaign_cfg SET fail_streak=0, breaker_until=NULL,
    canary_filter = canary_filter OR (verified AND d.level='zone' AND d.action IN ('kill','restore','retest')),
    canary_coeff  = canary_coeff  OR (verified AND d.level='zone' AND d.action IN ('weight','retest')),
    paused_at   = CASE d.action WHEN 'pause' THEN now()  WHEN 'resume' THEN NULL ELSE paused_at END,
    paused_rule = CASE d.action WHEN 'pause' THEN d.rule WHEN 'resume' THEN NULL ELSE paused_rule END
  WHERE campaign_id=d.campaign_id;
  IF d.action='bid' THEN UPDATE opt.campaign_cfg SET base_cpm=d.new_weight, bid_since=current_date WHERE campaign_id=d.campaign_id; END IF;
  IF d.level='campaign' THEN RETURN 'applied'; END IF;

  INSERT INTO opt.zone_state AS s (campaign_id, zone_id, state, weight, stats_from, kill_rule, kill_p)
  VALUES (d.campaign_id, d.unit_id, CASE d.action WHEN 'kill' THEN 'killed' WHEN 'retest' THEN 'probation' ELSE 'active' END,
          coalesce(d.new_weight, d.old_weight, 1), CASE d.action WHEN 'retest' THEN current_date ELSE '2000-01-01'::date END,
          CASE d.action WHEN 'kill' THEN d.rule END, CASE d.action WHEN 'kill' THEN d.p_value END)
  ON CONFLICT (campaign_id, zone_id) DO UPDATE SET
    state      = CASE d.action WHEN 'weight' THEN s.state ELSE excluded.state END,
    weight     = CASE WHEN d.action IN ('kill','restore') THEN s.weight ELSE excluded.weight END,
    stats_from = CASE d.action WHEN 'retest' THEN excluded.stats_from ELSE s.stats_from END,
    kill_rule  = CASE d.action WHEN 'weight' THEN s.kill_rule ELSE excluded.kill_rule END,
    kill_p     = CASE d.action WHEN 'weight' THEN s.kill_p ELSE excluded.kill_p END,
    since      = CASE d.action WHEN 'weight' THEN s.since ELSE now() END;
  RETURN 'applied';
END $$;

-- Отметки «к этому часу потрачено столько»: без них не понять, сколько ушло с момента последнего лида.
CREATE TABLE spend_point(campaign_id text NOT NULL REFERENCES campaign_cfg ON DELETE CASCADE, at timestamptz NOT NULL, spend float8 NOT NULL, PRIMARY KEY(campaign_id, at));

-- Молчат ли лиды за день p_day к моменту p_until. Сравниваем с худшей допустимой ценой лида и с половиной обычного числа лидов
-- к этому же часу: ночью конверсия бывает в разы ниже, и это не поломка.
CREATE FUNCTION pace_test(p_campaign text, p_day date, p_until timestamptz, p_spend float8, OUT n bigint, OUT spent float8, OUT lam float8, OUT bad boolean) LANGUAGE plpgsql STABLE AS $$
DECLARE c opt.campaign_cfg; s opt.v_campaign_status; lim float8; days int; known boolean; t0 timestamptz; s0 float8; l0 float8;
BEGIN
  SELECT * INTO STRICT c FROM opt.campaign_cfg WHERE campaign_id=p_campaign; SELECT * INTO STRICT s FROM opt.v_campaign_status WHERE campaign_id=p_campaign;
  SELECT count(*) INTO days FROM opt.v_day_spend WHERE campaign_id=p_campaign AND stat_date BETWEEN p_day-7 AND p_day-1 AND spend > 0;
  known := days >= 3 AND s.leads_7d >= 5;
  lim := c.target_msg*c.max_cac/c.target_sale;
  lim := CASE WHEN known THEN greatest(lim, 2*s.cost_per_lead_7d) ELSE 3*lim END;  -- сравнивать не с чем: терпим втрое дольше
  SELECT count(DISTINCT e.subid), max(k.clicked_at) INTO n, t0 FROM opt.event e JOIN opt.click k USING (subid) WHERE k.campaign_id=p_campaign AND e.type='message' AND k.clicked_at >= p_day AND k.clicked_at < p_day+1;
  spent := p_spend; lam := p_spend/lim;
  IF known THEN lam := least(lam, opt.usual_leads(p_campaign,p_day,p_day::timestamptz,p_until)/days/2); END IF;
  bad := n < 0.3*lam AND opt.poisson_cdf(n,lam) <= CASE WHEN known THEN c.alpha_strict ELSE c.alpha_strict/10 END;
  IF bad OR NOT known OR t0 IS NULL THEN RETURN; END IF;
  -- утром лиды были, потом пропали: считаем только деньги после последнего лида
  SELECT p.spend INTO s0 FROM opt.spend_point p WHERE p.campaign_id=p_campaign AND p.at >= t0 AND p.at < p_day+1 ORDER BY p.at LIMIT 1;
  IF s0 IS NULL THEN RETURN; END IF;
  l0 := least((p_spend-s0)/lim, opt.usual_leads(p_campaign,p_day,t0,p_until)/days/2);
  IF exp(-l0) <= c.alpha_strict/10 THEN n := 0; spent := p_spend-s0; lam := l0; bad := true; END IF;
END $$;
-- лиды за 7 прошлых дней, пришедшие в то же время суток
CREATE FUNCTION usual_leads(p_campaign text, p_day date, a timestamptz, b timestamptz) RETURNS float8 LANGUAGE sql STABLE AS $$
  SELECT count(DISTINCT e.subid)::float8 FROM opt.event e JOIN opt.click k USING (subid) WHERE k.campaign_id=p_campaign AND e.type='message' AND k.clicked_at >= p_day-7 AND k.clicked_at < p_day
    AND k.clicked_at-date_trunc('day',k.clicked_at) >= a-p_day::timestamptz AND k.clicked_at-date_trunc('day',k.clicked_at) < b-p_day::timestamptz
$$;

-- Каждый час: деньги сегодня уходят, а лидов нет. Не ждём завтрашнего расчёта.
CREATE FUNCTION pace_guard(p_campaign text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE c opt.campaign_cfg; x record; d date; sp float8; upto timestamptz; st text; act text; r text; h float8; base float8; days int; probe boolean;
BEGIN
  SELECT * INTO STRICT c FROM opt.campaign_cfg WHERE campaign_id=p_campaign FOR UPDATE;
  IF opt.eff_mode(c)='off' OR coalesce(least(c.spend_loaded_at,c.events_loaded_at),'-infinity') < now()-interval '2 hours' OR c.pace_checked_at >= c.spend_loaded_at THEN RETURN NULL; END IF;
  UPDATE opt.campaign_cfg SET pace_checked_at=c.spend_loaded_at WHERE campaign_id=p_campaign;
  st := CASE opt.eff_mode(c) WHEN 'auto' THEN 'queued' ELSE 'shadow' END;
  IF c.paused_at IS NOT NULL AND c.paused_rule IS DISTINCT FROM 'tracking_today' THEN RETURN NULL; END IF;

  d := coalesce(c.paused_at::date, current_date);  -- после остановки судим по дню остановки
  SELECT coalesce(sum(spend),0) INTO sp FROM opt.v_day_spend WHERE campaign_id=p_campaign AND stat_date=d;
  IF c.paused_at IS NULL THEN
    IF c.spend_loaded_at < current_date THEN RETURN NULL; END IF;
    DELETE FROM opt.spend_point WHERE campaign_id=p_campaign AND at < current_date-3;
    INSERT INTO opt.spend_point VALUES (p_campaign, c.spend_loaded_at, sp) ON CONFLICT DO NOTHING;
    -- расход загружен позже лидов, а диалог начинается не мгновенно: последние минуты без лидов ни о чём не говорят
    upto := greatest(current_date::timestamptz, least(c.spend_loaded_at, c.events_loaded_at-interval '10 minutes'));
    SELECT * INTO x FROM opt.pace_test(p_campaign, d, upto, coalesce(sp*extract(epoch FROM upto-current_date)/nullif(extract(epoch FROM c.spend_loaded_at-current_date),0),0));
  ELSE SELECT * INTO x FROM opt.pace_test(p_campaign, d, c.paused_at, sp); END IF;

  IF c.paused_at IS NOT NULL THEN
    IF NOT x.bad AND EXISTS (SELECT 1 FROM opt.event e JOIN opt.click k USING (subid) WHERE k.campaign_id=p_campaign AND e.type='message' AND e.received_at > c.paused_at) THEN r := 'leads_back';
    -- лидов так и нет: наутро один пробный запуск. Не помог, значит, нужен человек
    ELSIF current_date > d AND extract(hour FROM now()) >= 10 AND NOT EXISTS (SELECT 1 FROM opt.decision q WHERE q.campaign_id=p_campaign AND q.rule='probe' AND q.created_at > now()-interval '7 days') THEN r := 'probe';
    ELSE RETURN NULL; END IF;
    INSERT INTO opt.decision(campaign_id,level,unit_id,action,rule,spend,events,expected,status) VALUES (p_campaign,'campaign',p_campaign,'resume',r,x.spent,x.n,x.lam,st) ON CONFLICT DO NOTHING;
    IF FOUND THEN PERFORM opt.notify('alert','pace_'||r||':'||p_campaign||':'||current_date, CASE r WHEN 'probe' THEN format('Кампания %s: пробный запуск после вчерашней остановки. Если лидов снова не будет, остановлю и дождусь вас.',p_campaign)
      ELSE format('Кампания %s: лиды за %s дошли, запускаю снова.',p_campaign,to_char(d,'DD.MM')) END); END IF;
    RETURN r;
  END IF;

  IF x.bad AND NOT EXISTS (SELECT 1 FROM opt.decision q WHERE q.campaign_id=p_campaign AND q.created_at >= current_date AND
       ((q.action='pause' AND q.rule='tracking_today') OR (q.action='resume' AND q.rule='manual'))) THEN  -- человек сегодня уже запустил сам: не спорим
    probe := NOT EXISTS (SELECT 1 FROM opt.decision q WHERE q.campaign_id=p_campaign AND q.rule='probe' AND q.created_at > now()-interval '6 days');
    INSERT INTO opt.decision(campaign_id,level,unit_id,action,rule,spend,events,expected,p_value,status)
      VALUES (p_campaign,'campaign',p_campaign,'pause','tracking_today',x.spent,x.n,x.lam,opt.poisson_cdf(x.n,x.lam),st) ON CONFLICT DO NOTHING;
    PERFORM opt.notify('alert','pace:'||p_campaign||':'||current_date, format('Кампания %s: %sостанавливаю, лиды пропали. Потрачено $%s, лидов %s, а даже в плохой день их было бы около %s. Проверьте прелендер, бота и постбэк. Если лиды опоздали, запущу сам%s',
      p_campaign, CASE WHEN st='shadow' THEN '[shadow, только запись] ' ELSE '' END, round(x.spent::numeric,2), x.n, round(x.lam::numeric),
      CASE WHEN probe THEN ', иначе завтра в 10:00 сделаю один пробный запуск.' ELSE format('. Пробный запуск уже был, теперь жду вас: sh scripts/ctl.sh resume %s', p_campaign) END));
    RETURN 'pause';
  END IF;

  SELECT avg(spend), count(*) INTO base, days FROM opt.v_day_spend WHERE campaign_id=p_campaign AND stat_date BETWEEN current_date-7 AND current_date-1 AND spend > 0;
  h := extract(epoch FROM c.spend_loaded_at-current_date)/3600;
  IF h >= 3 AND sp >= 10 AND days >= 3 AND sp/h*24 > 2*base THEN
    PERFORM opt.notify('warn','spike:'||p_campaign||':'||current_date, format('Кампания %s: тратим вдвое быстрее обычного. За %s ч $%s, к концу дня будет около $%s против $%s в среднем. Проверьте дневной лимит.',
      p_campaign, round(h::numeric), round(sp::numeric,2), round((sp/h*24)::numeric), round(base::numeric)));
    RETURN 'spike';
  END IF;
  RETURN NULL;
END $$;

-- Раз в день: объёма не хватает, а лид дешевле цели. Поднимаем ставку кампании шагом, не выше MAX_CPM.
CREATE FUNCTION ramp(p_campaign text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE c opt.campaign_cfg; s opt.v_campaign_status; lb opt.decision; st text; n_days int; sp float8; fill float8; wr float8; new float8; why text; r text;
  la bigint; sa float8; ia float8; ib float8; dear boolean;
BEGIN
  UPDATE opt.decision SET status='expired' WHERE campaign_id=p_campaign AND action='bid' AND status='queued';
  SELECT * INTO STRICT c FROM opt.campaign_cfg WHERE campaign_id=p_campaign FOR UPDATE;
  IF c.max_cpm IS NULL OR c.paused_at IS NOT NULL OR opt.eff_mode(c)='off' THEN RETURN NULL; END IF;
  st := CASE opt.eff_mode(c) WHEN 'auto' THEN 'queued' ELSE 'shadow' END;
  SELECT * INTO STRICT s FROM opt.v_campaign_status WHERE campaign_id=p_campaign;
  SELECT * INTO lb FROM opt.decision WHERE campaign_id=p_campaign AND action='bid' AND status='applied' ORDER BY applied_at DESC, id DESC LIMIT 1;
  IF abs(lb.new_weight/c.base_cpm-1) > 0.005 THEN lb := NULL; END IF;  -- ставку с тех пор сменил человек
  n_days := current_date-1-c.bid_since;                               -- полных дней на нынешней ставке

  IF lb.id IS NOT NULL AND c.base_cpm > c.max_cpm*1.005 THEN r := 'cap'; new := c.max_cpm; why := 'потолок MAX_CPM снижен';
  ELSIF n_days < 2 THEN RETURN NULL;
  END IF;
  -- цена лида именно на нынешней ставке, а не за неделю: неделя помнит прежнюю, дешёвую
  SELECT count(DISTINCT e.subid) INTO la FROM opt.event e JOIN opt.click k USING (subid) WHERE k.campaign_id=p_campaign AND e.type='message' AND k.clicked_at >= c.bid_since+1 AND k.clicked_at < current_date;
  SELECT coalesce(sum(spend),0) INTO sa FROM opt.v_day_spend WHERE campaign_id=p_campaign AND stat_date > c.bid_since AND stat_date < current_date;
  dear := opt.poisson_cdf(la, sa/c.target_msg) <= c.alpha_cut;

  IF r IS NULL AND lb.rule='ramp' THEN  -- оправдал ли себя прошлый шаг
    SELECT coalesce(sum(impressions) FILTER (WHERE stat_date > c.bid_since),0)::float8/n_days, coalesce(sum(impressions) FILTER (WHERE stat_date < c.bid_since),0)::float8/3 INTO ia, ib
      FROM opt.zone_spend WHERE campaign_id=p_campaign AND stat_date >= c.bid_since-3 AND stat_date < current_date AND stat_date <> c.bid_since;
    IF dear THEN why := format('лид стал дороже цели: $%s, лидов %s',round(sa::numeric,2),la);
    ELSIF n_days = 2 AND ib > 0 AND ia < 1.1*ib THEN why := 'показов почти не прибавилось'; END IF;
    IF why IS NOT NULL THEN r := 'ramp_back'; new := lb.old_weight; END IF;
  END IF;

  IF r IS NULL THEN
    IF dear OR c.day_limit IS NULL OR coalesce(c.ramp_hold > current_date, false) OR s.lead_status<>'ok' OR s.sale_status<>'ok' OR s.leads_7d < 10 THEN RETURN NULL; END IF;
    SELECT avg(coalesce(d.spend,0)) INTO sp FROM generate_series(greatest(c.bid_since+1,current_date-3),current_date-1,interval '1 day') g LEFT JOIN opt.v_day_spend d ON d.campaign_id=p_campaign AND d.stat_date=g::date;
    fill := sp/c.day_limit;
    SELECT win_rate INTO wr FROM opt.v_win_rate WHERE campaign_id=p_campaign;
    IF fill >= c.ramp_fill OR coalesce(wr,0) >= 0.6 THEN RETURN NULL; END IF;  -- объёма хватает или ставка уже выигрывает: дело не в ней
    -- выше ставка, дороже показ: лид подорожает не меньше, чем во столько же раз. Запас до цели и есть предел шага
    new := round(least(c.base_cpm*(1+c.ramp_step), c.max_cpm, c.base_cpm*c.target_msg/s.cost_per_lead_7d)::numeric,3);
    IF new < c.base_cpm*1.05 THEN RETURN NULL; END IF;
    r := 'ramp'; why := format('тратим %s%% дневного лимита, лид $%s при цели $%s',round((fill*100)::numeric),round(s.cost_per_lead_7d::numeric,2),round(c.target_msg::numeric,2));
  END IF;
  INSERT INTO opt.decision(campaign_id,level,unit_id,action,rule,spend,events,old_weight,new_weight,status) VALUES (p_campaign,'campaign','bid','bid',r,s.spend_7d,s.leads_7d,c.base_cpm,new,st) ON CONFLICT DO NOTHING;
  IF r='ramp_back' THEN UPDATE opt.campaign_cfg SET ramp_hold=current_date+14 WHERE campaign_id=p_campaign; END IF;
  RETURN format('%sставка кампании $%s → $%s: %s', CASE WHEN st='shadow' THEN '[shadow] ' ELSE '' END, round(c.base_cpm::numeric,3), round(new::numeric,3), why);
END $$;

CREATE OR REPLACE FUNCTION daily_run(p_campaign text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c opt.campaign_cfg; r bigint; h jsonb; locked int; g text; s opt.v_campaign_status; md text; txt text; rp text; b record; z float8; t float8;
BEGIN
  SELECT * INTO STRICT c FROM opt.campaign_cfg WHERE campaign_id=p_campaign FOR UPDATE;
  md := opt.eff_mode(c);
  IF md='off' THEN RETURN '{"status":"off"}'; END IF;
  IF c.last_day_done = current_date THEN RETURN '{"status":"already_done"}'; END IF;
  h := opt.health(p_campaign);
  g := opt.guard_campaign(p_campaign, h);
  IF NOT (h->>'healthy')::boolean THEN
    INSERT INTO opt.run(campaign_id,healthy,health) VALUES (p_campaign,false,h) RETURNING id INTO r;
    PERFORM opt.notify('alert','health:'||p_campaign||':'||current_date, format('Кампания %s: решения не принимаю, данным нельзя верить (%s). Повторю через час.', p_campaign,
      concat_ws(', ', CASE WHEN NOT (h->>'fresh')::boolean THEN 'данные устарели' END, CASE WHEN NOT (h->>'matched')::boolean THEN 'у лидов нет зоны' END,
        CASE WHEN NOT (h->>'funnel_alive')::boolean THEN 'лиды резко упали' END, CASE WHEN NOT (h->>'ever_alive')::boolean THEN 'лидов нет совсем' END,
        CASE WHEN NOT (h->>'visible')::boolean THEN 'Keitaro не видит визитов большинства зон: проверьте {zone_id} в ссылке и сам трекер' END)));
    RETURN jsonb_build_object('status','unhealthy','health',h,'guard',g);
  END IF;
  SELECT count(*) INTO locked FROM opt.lock_manual(p_campaign);
  IF md='auto' THEN PERFORM opt.calibrate(p_campaign); END IF;
  r := opt.decide(p_campaign);
  rp := opt.ramp(p_campaign);
  SELECT * INTO b FROM opt.click_basis(p_campaign);
  SELECT sum(zones), sum(total) INTO z, t FROM opt.v_day_spend WHERE campaign_id=p_campaign AND stat_date BETWEEN current_date-7 AND current_date-1 AND total IS NOT NULL;
  UPDATE opt.campaign_cfg SET last_day_done=current_date WHERE campaign_id=p_campaign;
  SELECT * INTO STRICT s FROM opt.v_campaign_status WHERE campaign_id=p_campaign;
  SELECT format(E'Кампания %s, %s%s\nВчера: $%s, лидов %s\nЗа 7 дней: $%s, лид $%s (цель $%s)\nВсего: $%s, квалификаций %s, продаж %s, CAC %s\nРешения: отключить %s, вернуть %s, перепроверить %s, ставка %s%s%s%s',
      p_campaign, to_char(current_date,'DD.MM'), CASE WHEN md='shadow' THEN ' [shadow]' ELSE '' END,
      h->>'spend_yesterday', h->>'msg_yesterday', round(s.spend_7d::numeric,2), coalesce(round(s.cost_per_lead_7d::numeric,2)::text,'—'), round(s.target_msg::numeric,2),
      round(s.spend::numeric,2), s.quals, s.sales, coalesce('$'||round(s.cac::numeric,0),'—'),
      count(*) FILTER (WHERE action='kill'), count(*) FILTER (WHERE action='restore'), count(*) FILTER (WHERE action='retest'), count(*) FILTER (WHERE action='weight'),
      CASE WHEN count(*) FILTER (WHERE rule='win_rate') > 0 THEN format(', из них возвращено из-за обвала win-rate %s',count(*) FILTER (WHERE rule='win_rate')) ELSE '' END
        || coalesce((SELECT format(E'\nWin-rate за 7 дней: %s%%%s', round((w.win_rate*100)::numeric,1), CASE WHEN w.win_rate < 0.1 THEN '. Ставка ниже рынка: объём ограничивает она, а не бюджет. '||CASE WHEN c.max_cpm IS NULL THEN 'Поднимите её сами или задайте потолок MAX_CPM.' ELSE 'Поднимаю сам, пока лид дешевле цели.' END ELSE '' END)
             FROM opt.v_win_rate w WHERE w.campaign_id=p_campaign),''),
      CASE WHEN locked>0 THEN format(E'\nЗакреплено после ручных правок: %s',locked) ELSE '' END,
      CASE WHEN s.lead_status<>'ok' THEN E'\nЛид дороже цели: зоны чистятся, но проверьте прелендер и бота.' ELSE '' END)
    INTO txt FROM opt.decision WHERE run_id=r;
  txt := txt || CASE WHEN rp IS NOT NULL THEN E'\n'||upper(left(rp,1))||substr(rp,2) ELSE '' END
    || CASE WHEN b.usable THEN format(E'\nЛендинг: CTR %s%%, клик $%s (цель $%s)', round((b.ctr*100)::numeric,1), coalesce(round((b.spend/nullif(b.ctr*b.match*(SELECT sum(imps) FROM opt.v_zone_click WHERE campaign_id=p_campaign),0))::numeric,3)::text,'—'), round(b.target_click::numeric,3))
            WHEN b.loaded AND b.spend >= 5 THEN E'\nКлики ленда не использую: их мало или Keitaro их не считает.' ELSE '' END
    || CASE WHEN b.blind_spend > 0.05*b.spend AND b.blind_spend >= 1 THEN format(E'\nKeitaro не видит визитов на $%s расхода (%s%%).', round(b.blind_spend::numeric,2), round((100*b.blind_spend/b.spend)::numeric)) ELSE '' END
    || CASE WHEN t > 2*z AND t > 5 THEN format(E'\nИтог кампании $%s вдвое больше суммы зон $%s: похоже на другую валюту, считаю по зонам.', round(t::numeric,2), round(z::numeric,2))
            WHEN t > 1.05*z AND t-z >= 1 THEN format(E'\nОтчёт по зонам неполный: $%s из $%s. Потолки считаю по полной сумме.', round(z::numeric,2), round(t::numeric,2)) ELSE '' END;
  PERFORM opt.notify('info','run:'||p_campaign||':'||current_date, txt);
  RETURN jsonb_build_object('status','done','run',r,'guard',g,'locked',locked);
END $$;

CREATE OR REPLACE FUNCTION watchdog() RETURNS void LANGUAGE plpgsql AS $$
DECLARE c record;
BEGIN
  FOR c IN SELECT x.*, (SELECT count(*) FROM opt.zone_net n WHERE n.campaign_id=x.campaign_id) AS net_zones FROM opt.campaign_cfg x
           WHERE network='youtarget' AND opt.eff_mode(x)<>'off' LOOP
    BEGIN PERFORM opt.pace_guard(c.campaign_id);  -- раз на каждую загрузку расхода, то есть раз в час
    EXCEPTION WHEN OTHERS THEN PERFORM opt.notify('alert','pace_error:'||c.campaign_id||':'||current_date, format('Кампания %s: ошибка контроля трат: %s',c.campaign_id,SQLERRM)); END;
    IF greatest(now()-coalesce(c.spend_loaded_at,c.created_at), now()-coalesce(c.events_loaded_at,c.created_at)) > interval '3 hours' THEN
      PERFORM opt.notify('alert','stale:'||c.campaign_id||':'||current_date||':'||(extract(hour FROM now())::int/6),
        format('Кампания %s: данные не обновляются больше 3 часов (YouTarget: %s, Keitaro: %s).',c.campaign_id,
          coalesce(to_char(c.spend_loaded_at,'DD.MM HH24:MI'),'ни разу'), coalesce(to_char(c.events_loaded_at,'DD.MM HH24:MI'),'ни разу'))); END IF;
    IF c.net_editable IS FALSE THEN PERFORM opt.notify('alert','editable:'||c.campaign_id||':'||current_date,
      format('Кампания %s: YouTarget запрещает менять зоны (%s). Выключите автоправила и оптимизацию.',c.campaign_id,coalesce(c.net_lock_reason,'причина не указана'))); END IF;
    IF c.coeff_scale IS NULL AND c.net_zones >= 5 THEN PERFORM opt.notify('warn','scale:'||c.campaign_id||':'||current_date,
      format('Кампания %s: не удалось определить единицу коэффициента. Зоны отключаю, ставку не меняю.',c.campaign_id)); END IF;
    IF extract(hour FROM now()) >= 12 AND c.last_day_done IS DISTINCT FROM current_date AND c.created_at < current_date THEN
      PERFORM opt.notify('alert','late:'||c.campaign_id||':'||current_date, format('Кампания %s: сегодняшний расчёт ещё не выполнен.',c.campaign_id)); END IF;
    IF (SELECT count(*) FROM opt.event e JOIN opt.click k USING (subid) WHERE k.campaign_id=c.campaign_id AND e.type='message' AND k.clicked_at BETWEEN now()-interval '7 days' AND now()-interval '3 days') >= 10
       AND NOT EXISTS (SELECT 1 FROM opt.event e JOIN opt.click k USING (subid) WHERE k.campaign_id=c.campaign_id AND e.type IN ('qualified','sale') AND e.received_at > now()-interval '3 days') THEN
      PERFORM opt.notify('warn','upload:'||c.campaign_id||':'||current_date, format('Кампания %s: 3 дня нет ни одной квалификации. Проверьте выгрузку из CRM; проверка качества зон ждёт.',c.campaign_id)); END IF;
    IF EXISTS (SELECT 1 FROM opt.decision d WHERE d.campaign_id=c.campaign_id AND d.status='failed' AND d.claimed_at > now()-interval '1 day') THEN
      PERFORM opt.notify('warn','failed:'||c.campaign_id||':'||current_date, format('Кампания %s: часть решений не применилась после 3 попыток, завтра пересчитаю.',c.campaign_id)); END IF;
  END LOOP;
  PERFORM opt.notify('warn','status:'||status||':'||current_date, format('Keitaro прислал незнакомый статус «%s» (%s раз). Добавьте его в opt.status_map.',status,seen))
    FROM opt.unknown_status WHERE last_seen > now()-interval '1 day';
  DELETE FROM opt.outbox WHERE sent_at < now()-interval '60 days';
  DELETE FROM opt.run r WHERE started_at < now()-interval '180 days' AND NOT EXISTS (SELECT 1 FROM opt.decision d WHERE d.run_id=r.id);
END $$;

-- Сразу после загрузки у Postgres нет статистики по новым строкам: он ждёт одну зону вместо тысячи, выбирает вложенные циклы,
-- и расчёт на тысяче зон зависает. Без них и без JIT время растёт линейно: 5 000 зон за секунды. Новую функцию по зонам добавляйте так же.
DO $$ DECLARE f text; BEGIN
  FOR f IN SELECT p.oid::regprocedure FROM pg_proc p WHERE p.pronamespace='opt'::regnamespace AND (p.prosrc ~ 'v_zone' OR p.proname IN ('daily_run','run_all','ramp','pace_test','pace_guard','usual_leads','watchdog')) LOOP
    EXECUTE 'ALTER FUNCTION '||f||' SET enable_nestloop = off'; EXECUTE 'ALTER FUNCTION '||f||' SET jit = off';
  END LOOP;
END $$;

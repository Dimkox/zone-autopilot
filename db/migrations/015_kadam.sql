-- 015: четвёртая сеть Kadam (partners.kadam.net, Advertiser API v1). Только чтение / shadow. Префикс ID кампаний: kd (например kd123456).
-- Единица управления: площадка site_id (macrosId в POST /stats/sites; token_1 = site_id в источнике Binom Kadam_9).
-- Модель оплаты: 0 = CPC, 2 = CPM, 4 = CPA Target. Расход берётся из поля spending отчёта по площадкам (деньги, уже посчитанные сетью),
-- поэтому модель оплаты на сумму не влияет. Если spending нет, считаем по модели: CPM = views * CPM / 1000, иначе clicks * CPC.
SET search_path = opt, public;

ALTER TABLE campaign_cfg DROP CONSTRAINT campaign_cfg_network;
ALTER TABLE campaign_cfg ADD CONSTRAINT campaign_cfg_network CHECK (network IN ('youtarget','reacheffect','trafficstars','kadam','other'));

-- модель оплаты Kadam: CPC / CPM / CPA Target (для справки и проверки расчёта)
ALTER TABLE campaign_cfg ADD COLUMN net_pay_model text;

DROP VIEW opt.v_campaign_status;
ALTER TABLE campaign_cfg DROP COLUMN net_id;
ALTER TABLE campaign_cfg ADD COLUMN net_id text GENERATED ALWAYS AS (regexp_replace(campaign_id,'^(re|ts|kd)','')) STORED;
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
FROM a WHERE network<>'other';


CREATE OR REPLACE FUNCTION net_name(p text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE p
    WHEN 'reacheffect' THEN 'ReachEffect'
    WHEN 'trafficstars' THEN 'TrafficStars'
    WHEN 'kadam' THEN 'Kadam'
    ELSE 'YouTarget'
  END
$$;

-- ===== Настройки: четыре сети одним вызовом ================================================================
CREATE OR REPLACE FUNCTION sync_config(p jsonb) RETURNS int LANGUAGE plpgsql AS $$
DECLARE x record; id text; n int := 0; ov text; cpm float8; top float8; keep text[] := '{}';
  m text := coalesce(nullif(p->>'mode',''),'auto');
  tm float8 := coalesce(nullif(p->>'target_lead','')::float8, 0.69);
  tq float8 := coalesce(nullif(p->>'target_qual','')::float8, 2.78);
  ts float8 := coalesce(nullif(p->>'target_cac','')::float8, 100);
  mx float8 := coalesce(nullif(p->>'max_cac','')::float8, 200);
  ho int := coalesce(nullif(p->>'holdout_percent','')::int, 0);
  g_tm float8; g_ts float8; g_mx float8; o record;
BEGIN
  PERFORM count(*) FROM opt.campaign_targets(p->>'campaign_targets');  -- проверить формат до записи
  SELECT min(override_mode) INTO ov FROM opt.campaign_cfg WHERE network<>'other' AND managed HAVING count(*)=count(override_mode) AND count(DISTINCT override_mode)=1;
  FOR x IN
    SELECT DISTINCT v.net, v.var, trim(i) AS i
    FROM (VALUES
      ('youtarget','YOUTARGET_CAMPAIGN_IDS',p->>'campaign_ids'),
      ('reacheffect','REACHEFFECT_CAMPAIGN_IDS',p->>'re_campaign_ids'),
      ('trafficstars','TRAFFICSTARS_CAMPAIGN_IDS',p->>'ts_campaign_ids'),
      ('kadam','KADAM_CAMPAIGN_IDS',p->>'kd_campaign_ids')
    ) v(net,var,ids),
    unnest(string_to_array(coalesce(v.ids,''),',')) i
    WHERE trim(i)<>''
    ORDER BY 1 DESC, 3
  LOOP
    IF x.net='reacheffect' THEN x.i := regexp_replace(x.i,'^re',''); END IF;
    IF x.net='trafficstars' THEN x.i := regexp_replace(x.i,'^ts',''); END IF;
    IF x.net='kadam' THEN x.i := regexp_replace(x.i,'^kd',''); END IF;
    IF x.i !~ '^[0-9]+$' THEN RAISE EXCEPTION '%: "%" не похоже на ID кампании', x.var, x.i; END IF;
    id := CASE x.net WHEN 'reacheffect' THEN 're' WHEN 'trafficstars' THEN 'ts' WHEN 'kadam' THEN 'kd' ELSE '' END || x.i;
    g_tm := tm; g_ts := ts; g_mx := mx;
    SELECT * INTO o FROM opt.campaign_targets(p->>'campaign_targets') t WHERE t.campaign_id=id LIMIT 1;
    IF FOUND THEN g_tm := o.lead; g_ts := o.cac; g_mx := o.mx; END IF;
    cpm := coalesce(
      CASE
        WHEN x.net='reacheffect' THEN nullif(p->>'re_base_cpm','')::float8
        WHEN x.net='trafficstars' THEN nullif(p->>'ts_base_cpm','')::float8
        WHEN x.net='kadam' THEN nullif(p->>'kd_base_cpm','')::float8
      END,
      nullif(p->>'base_cpm','')::float8, 1.5
    );
    top := CASE x.net
      WHEN 'reacheffect' THEN nullif(trunc(nullif(p->>'re_max_cpm','')::numeric,2),0)::float8
      WHEN 'trafficstars' THEN nullif(p->>'ts_max_cpm','')::float8
      WHEN 'kadam' THEN nullif(p->>'kd_max_cpm','')::float8
      ELSE nullif(p->>'max_cpm','')::float8
    END;
    INSERT INTO opt.campaign_cfg AS c (campaign_id,network,mode,target_msg,target_qual,target_sale,max_cac,base_cpm,holdout_percent,initial_msg,initial_qual,initial_cpm,override_mode,max_cpm,coeff_scale,traffic_type)
    VALUES (id,x.net,m,g_tm,tq,g_ts,g_mx,cpm,ho,g_tm,tq,cpm,ov,top,CASE WHEN x.net IN ('reacheffect','trafficstars','kadam') THEN 1 END,
            CASE WHEN x.net='trafficstars' THEN 'preroll' ELSE 'popunder' END)
    ON CONFLICT (campaign_id) DO UPDATE SET managed=true, max_cpm=top, mode=m, target_sale=g_ts, max_cac=g_mx, holdout_percent=ho,
      target_msg  = CASE WHEN c.initial_msg  IS DISTINCT FROM g_tm THEN g_tm ELSE c.target_msg END,
      target_qual = CASE WHEN c.initial_qual IS DISTINCT FROM tq THEN tq ELSE c.target_qual END,
      base_cpm    = CASE WHEN c.initial_cpm  IS DISTINCT FROM cpm THEN cpm ELSE c.base_cpm END,
      initial_msg=g_tm, initial_qual=tq, initial_cpm=cpm, updated_at=now();
    n := n+1; keep := keep||id;
  END LOOP;
  -- вызов без ключа kd_campaign_ids (старый воркфлоу) кампании Kadam не трогает
  IF NOT (p ? 'kd_campaign_ids') THEN
    keep := keep || ARRAY(SELECT campaign_id FROM opt.campaign_cfg WHERE network='kadam' AND managed);
  END IF;
  IF n = 0 AND cardinality(keep) = 0 THEN RAISE EXCEPTION 'YOUTARGET_CAMPAIGN_IDS, REACHEFFECT_CAMPAIGN_IDS, TRAFFICSTARS_CAMPAIGN_IDS и KADAM_CAMPAIGN_IDS пусты: автопилоту нечем управлять'; END IF;
  UPDATE opt.campaign_cfg SET mode='off', managed=false, updated_at=now() WHERE network<>'other' AND managed AND NOT campaign_id = ANY (keep);
  UPDATE opt.decision d SET status='expired', api_response=jsonb_build_object('why','кампания убрана из .env')
    FROM opt.campaign_cfg c WHERE c.campaign_id=d.campaign_id AND NOT c.managed AND d.status IN ('queued','waiting');
  RETURN n;
END $$;

-- ===== Чей это лид или визит ================================================================================
CREATE OR REPLACE FUNCTION campaign_of(p_campaign text, p_zone text) RETURNS text LANGUAGE sql STABLE AS $$
  SELECT CASE
    WHEN k <> '' THEN coalesce(
      -- явный префикс сети (re123, ts1723313, kd123456) однозначен
      CASE WHEN k ~ '^(re|ts|kd)[0-9]+$' THEN (SELECT campaign_id FROM opt.campaign_cfg WHERE network<>'other' AND campaign_id=k) END,
      -- один номер в двух кабинетах: зона YouTarget всегда вида «площадка:место», у ReachEffect/TrafficStars/Kadam нет
      CASE WHEN p_zone <> '' AND p_zone !~ '^[0-9]+:' THEN (
        SELECT campaign_id FROM opt.campaign_cfg WHERE network IN ('reacheffect','trafficstars','kadam') AND net_id=k ORDER BY campaign_id LIMIT 1
      ) END,
      (SELECT campaign_id FROM opt.campaign_cfg WHERE network<>'other' AND campaign_id=k),
      (SELECT campaign_id FROM opt.campaign_cfg WHERE network IN ('reacheffect','trafficstars','kadam') AND net_id=k ORDER BY campaign_id LIMIT 1)
    )
    WHEN p_zone ~ '^[0-9]+:' THEN (SELECT CASE WHEN count(*)=1 THEN min(campaign_id) END FROM opt.campaign_cfg WHERE network='youtarget' AND mode<>'off') END
  FROM opt.clean_zone(p_campaign) k
$$;

-- ===== Сбор из Kadam (только чтение) =======================================================================
-- Сутки Kadam: часовой пояс аккаунта (GET /me -> timezone, смещение от UTC). По умолчанию UTC.
CREATE FUNCTION kd_days() RETURNS TABLE (campaign_id text, net_id text, day text) LANGUAGE sql STABLE AS $$
  SELECT c.campaign_id, c.net_id, to_char((now() AT TIME ZONE coalesce(c.net_tz,'UTC'))::date - g, 'YYYY-MM-DD')
  FROM opt.campaign_cfg c, generate_series(0, CASE WHEN c.spend_loaded_at IS NULL THEN 29 ELSE 3 END) g
  WHERE c.network='kadam' AND c.mode<>'off'
  ORDER BY 1, 3
$$;

-- Число из ответа Kadam: "12", 12, "$0.32", "1 234.5". Иначе NULL.
CREATE FUNCTION kd_num(p text) RETURNS numeric LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN v ~ '^-?[0-9]+([.][0-9]+)?$' THEN v::numeric END
  FROM (SELECT regexp_replace(coalesce(trim(p),''), '[^0-9.-]', '', 'g') AS v) x
$$;

CREATE FUNCTION load_kd_spend(p_campaign text, p_day date, p jsonb) RETURNS int LANGUAGE plpgsql AS $$
DECLARE
  body jsonb;
  rows jsonb;
  model text;
  n int := 0;
  blank float8;
  whole float8;
BEGIN
  IF p IS NULL THEN
    body := '{}'::jsonb; rows := '[]'::jsonb;
  ELSIF jsonb_typeof(p) = 'array' THEN
    body := '{}'::jsonb; rows := p;
  ELSIF jsonb_typeof(p) = 'object' THEN
    IF p ? 'success' AND (p->>'success') = 'false' THEN
      RAISE EXCEPTION 'Kadam: ошибка ответа %', left(p::text, 300);
    END IF;
    body := CASE WHEN jsonb_typeof(p->'data') = 'object' THEN p->'data' ELSE p END;
    rows := coalesce(body->'rows', '[]'::jsonb);
    IF jsonb_typeof(rows) <> 'array' THEN RAISE EXCEPTION 'Kadam: неожиданный ответ %', left(p::text, 300); END IF;
  ELSE
    RAISE EXCEPTION 'Kadam: неожиданный ответ %', left(p::text, 300);
  END IF;
  SELECT net_pay_model INTO model FROM opt.campaign_cfg WHERE campaign_id=p_campaign;

  -- ответ обрезан: не затираем уже загруженный день неполными данными
  IF coalesce((body->>'isHasNextPage')::boolean, false) THEN
    PERFORM opt.notify('warn','kdpage:'||p_campaign||':'||p_day,
      format('Кампания %s: отчёт Kadam по площадкам за %s обрезан (есть следующая страница). День не перезаписан.', p_campaign, p_day));
    RETURN 0;
  END IF;

  DELETE FROM opt.zone_spend WHERE campaign_id=p_campaign AND stat_date=p_day;
  INSERT INTO opt.zone_spend(campaign_id, zone_id, stat_date, impressions, spend)
  SELECT p_campaign, z, p_day, sum(views)::bigint, sum(sp)
  FROM (
    SELECT trim(coalesce(x->>'macrosId', x->>'site_id', '')) AS z,
           greatest(coalesce(opt.kd_num(x->>'views'), 0), 0) AS views,
           greatest(coalesce(
             opt.kd_num(x->>'spending'),
             CASE WHEN upper(coalesce(model,'')) = 'CPM'
               THEN coalesce(opt.kd_num(x->>'views'),0) * coalesce(opt.kd_num(x->>'CPM'),0) / 1000
               ELSE coalesce(opt.kd_num(x->>'clicks'),0) * coalesce(opt.kd_num(x->>'CPC'),0)
             END), 0) AS sp
    FROM jsonb_array_elements(rows) x
    WHERE x->>'macrosId' IS DISTINCT FROM 'fullResult'
  ) q
  GROUP BY z;
  GET DIAGNOSTICS n = ROW_COUNT;

  INSERT INTO opt.campaign_spend(campaign_id, stat_date, spend)
  SELECT p_campaign, p_day, coalesce(sum(spend),0) FROM opt.zone_spend WHERE campaign_id=p_campaign AND stat_date=p_day
  ON CONFLICT (campaign_id, stat_date) DO UPDATE SET spend = excluded.spend, loaded_at = now();

  -- площадки из чёрного списка Kadam: только отмечаем, ничего не меняем
  INSERT INTO opt.zone_net(campaign_id, zone_id, enabled, coeff_raw, bid_mode)
  SELECT p_campaign, z, bool_and(NOT bl), 1, 'percent'
  FROM (
    SELECT trim(coalesce(x->>'macrosId','')) AS z, coalesce((x->>'isInBlackList')::boolean, false) AS bl
    FROM jsonb_array_elements(rows) x
  ) q WHERE z <> ''
  GROUP BY z
  ON CONFLICT (campaign_id, zone_id) DO UPDATE SET enabled=excluded.enabled, coeff_raw=1, bid_mode='percent', seen_at=now();

  SELECT sum(spend) FILTER (WHERE zone_id=''), sum(spend) INTO blank, whole
  FROM opt.zone_spend WHERE campaign_id=p_campaign AND stat_date >= current_date-7;
  IF blank > 0 THEN
    INSERT INTO opt.zone_state(campaign_id,zone_id,locked,lock_reason) VALUES (p_campaign,'',true,'no_source') ON CONFLICT DO NOTHING;
    IF whole >= 5 AND blank >= 0.3*whole THEN
      PERFORM opt.notify('warn','nosource:'||p_campaign||':'||to_char(current_date,'IYYY-IW'),
        format('Кампания %s: %s%% расхода за неделю идёт без site_id. Такие показы отключить нельзя, на них автопилот не влияет.',p_campaign,round((100*blank/whole)::numeric)));
    END IF;
  END IF;
  RETURN n;
END $$;

-- Карточка GET /campaigns/{id}: ставка, модель оплаты, статус, дневной лимит, часовой пояс аккаунта
CREATE FUNCTION load_kd_campaign(p_campaign text, p jsonb, p_tz text DEFAULT NULL) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
  d jsonb;
  st int;
  bid text;
  pm text;
BEGIN
  IF p IS NULL OR jsonb_typeof(p) <> 'object' THEN RETURN; END IF;
  d := CASE WHEN jsonb_typeof(p->'data') = 'object' THEN p->'data' ELSE p END;
  IF p_tz IS NOT NULL AND EXISTS (SELECT 1 FROM pg_timezone_names WHERE name=p_tz) THEN
    UPDATE opt.campaign_cfg SET net_tz=p_tz WHERE campaign_id=p_campaign AND net_tz IS DISTINCT FROM p_tz;
  END IF;
  IF d ? 'status' AND d->>'status' ~ '^[0-9]+$' THEN
    st := (d->>'status')::int;
    -- 10 = Active; остальные статусы значат, что кампания не крутится
    PERFORM opt.load_campaign(p_campaign, jsonb_build_object('is_running', st = 10));
  END IF;
  IF d ? 'dayMoneyLimit' AND d->>'dayMoneyLimit' ~ '^[0-9]+([.][0-9]+)?$' THEN
    PERFORM opt.load_limits(p_campaign, jsonb_build_object('limit_money_day', d->>'dayMoneyLimit'));
  END IF;
  IF jsonb_typeof(d->'bids') = 'array' THEN
    SELECT x->>'bid' INTO bid FROM jsonb_array_elements(d->'bids') x WHERE x->>'bid' ~ '^[0-9]+([.][0-9]+)?$' ORDER BY (x->>'bid')::numeric DESC LIMIT 1;
    IF bid IS NOT NULL THEN PERFORM opt.load_campaign(p_campaign, jsonb_build_object('cost', bid)); END IF;
  END IF;
  pm := CASE d->>'cpType' WHEN '0' THEN 'CPC' WHEN '2' THEN 'CPM' WHEN '4' THEN 'CPA Target' END;
  IF pm IS NOT NULL THEN UPDATE opt.campaign_cfg SET net_pay_model=pm WHERE campaign_id=p_campaign; END IF;
  UPDATE opt.campaign_cfg SET net_editable=true, net_lock_reason=NULL WHERE campaign_id=p_campaign;
END $$;

DO $$ DECLARE f text; BEGIN
  FOR f IN SELECT p.oid::regprocedure FROM pg_proc p WHERE p.pronamespace='opt'::regnamespace AND p.proname IN ('sync_config','campaign_of','load_kd_spend','load_kd_campaign') LOOP
    EXECUTE 'ALTER FUNCTION '||f||' SET enable_nestloop = off';
    EXECUTE 'ALTER FUNCTION '||f||' SET jit = off';
  END LOOP;
END $$;

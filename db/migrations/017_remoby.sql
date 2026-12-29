-- 017: пятая сеть Remoby (https://api.remoby.com/v1, Public API). Только чтение / shadow. Префикс ID кампаний: rm (например rm19248528).
-- Единица «зона»: placement_id (POST /v1/advertiser/stats, group_by placement_id; token_11 = {{.PlacementID}} в источнике Binom Remoby_9).
-- token_6 = {{.CampaignID}}, token_1 = {{.TrafficUnitID}}.
-- Исключение и своя цена в Remoby задаются на traffic_unit_id (PATCH /v1/campaigns/{id}/traffic_units), а не на placement_id.
-- Поэтому здесь только чтение: расход и показы по placement_id, отметка исключённых traffic unit.
-- Сутки Remoby: по умолчанию UTC (timezone_shift=0), как дни TrafficStars и Kadam.
SET search_path = opt, public;

ALTER TABLE campaign_cfg DROP CONSTRAINT campaign_cfg_network;
ALTER TABLE campaign_cfg ADD CONSTRAINT campaign_cfg_network CHECK (network IN ('youtarget','reacheffect','trafficstars','kadam','remoby','other'));

DROP VIEW opt.v_campaign_status;
ALTER TABLE campaign_cfg DROP COLUMN net_id;
ALTER TABLE campaign_cfg ADD COLUMN net_id text GENERATED ALWAYS AS (regexp_replace(campaign_id,'^(re|ts|kd|rm)','')) STORED;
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
    WHEN 'remoby' THEN 'Remoby'
    ELSE 'YouTarget'
  END
$$;

-- ===== Настройки: пять сетей. sync_config_015 из 015 правится на месте: обёртка 016 (формат трафика Kadam) вызывает её по имени.
CREATE OR REPLACE FUNCTION sync_config_015(p jsonb) RETURNS int LANGUAGE plpgsql AS $$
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
      ('kadam','KADAM_CAMPAIGN_IDS',p->>'kd_campaign_ids'),
      ('remoby','REMOBY_CAMPAIGN_IDS',p->>'rm_campaign_ids')
    ) v(net,var,ids),
    unnest(string_to_array(coalesce(v.ids,''),',')) i
    WHERE trim(i)<>''
    ORDER BY 1 DESC, 3
  LOOP
    IF x.net='reacheffect' THEN x.i := regexp_replace(x.i,'^re',''); END IF;
    IF x.net='trafficstars' THEN x.i := regexp_replace(x.i,'^ts',''); END IF;
    IF x.net='kadam' THEN x.i := regexp_replace(x.i,'^kd',''); END IF;
    IF x.net='remoby' THEN x.i := regexp_replace(x.i,'^rm',''); END IF;
    IF x.i !~ '^[0-9]+$' THEN RAISE EXCEPTION '%: "%" не похоже на ID кампании', x.var, x.i; END IF;
    id := CASE x.net WHEN 'reacheffect' THEN 're' WHEN 'trafficstars' THEN 'ts' WHEN 'kadam' THEN 'kd' WHEN 'remoby' THEN 'rm' ELSE '' END || x.i;
    g_tm := tm; g_ts := ts; g_mx := mx;
    SELECT * INTO o FROM opt.campaign_targets(p->>'campaign_targets') t WHERE t.campaign_id=id LIMIT 1;
    IF FOUND THEN g_tm := o.lead; g_ts := o.cac; g_mx := o.mx; END IF;
    cpm := coalesce(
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
    END;
    INSERT INTO opt.campaign_cfg AS c (campaign_id,network,mode,target_msg,target_qual,target_sale,max_cac,base_cpm,holdout_percent,initial_msg,initial_qual,initial_cpm,override_mode,max_cpm,coeff_scale,traffic_type)
    VALUES (id,x.net,m,g_tm,tq,g_ts,g_mx,cpm,ho,g_tm,tq,cpm,ov,top,CASE WHEN x.net IN ('reacheffect','trafficstars','kadam','remoby') THEN 1 END,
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
  -- вызов без ключа rm_campaign_ids (старый воркфлоу) кампании Remoby не трогает
  IF NOT (p ? 'rm_campaign_ids') THEN
    keep := keep || ARRAY(SELECT campaign_id FROM opt.campaign_cfg WHERE network='remoby' AND managed);
  END IF;
  IF n = 0 AND cardinality(keep) = 0 THEN RAISE EXCEPTION 'YOUTARGET_CAMPAIGN_IDS, REACHEFFECT_CAMPAIGN_IDS, TRAFFICSTARS_CAMPAIGN_IDS, KADAM_CAMPAIGN_IDS и REMOBY_CAMPAIGN_IDS пусты: автопилоту нечем управлять'; END IF;
  UPDATE opt.campaign_cfg SET mode='off', managed=false, updated_at=now() WHERE network<>'other' AND managed AND NOT campaign_id = ANY (keep);
  UPDATE opt.decision d SET status='expired', api_response=jsonb_build_object('why','кампания убрана из .env')
    FROM opt.campaign_cfg c WHERE c.campaign_id=d.campaign_id AND NOT c.managed AND d.status IN ('queued','waiting');
  RETURN n;
END $$;

-- ===== Чей это лид или визит ================================================================================

CREATE OR REPLACE FUNCTION campaign_of(p_campaign text, p_zone text) RETURNS text LANGUAGE sql STABLE AS $$
  SELECT CASE
    WHEN k <> '' THEN coalesce(
      -- явный префикс сети (re123, ts1723313, kd123456, rm123456) однозначен
      CASE WHEN k ~ '^(re|ts|kd|rm)[0-9]+$' THEN (SELECT campaign_id FROM opt.campaign_cfg WHERE network<>'other' AND campaign_id=k) END,
      -- один номер в двух кабинетах: зона YouTarget всегда вида «площадка:место», у ReachEffect/TrafficStars/Kadam/Remoby нет
      CASE WHEN p_zone <> '' AND p_zone !~ '^[0-9]+:' THEN (
        SELECT campaign_id FROM opt.campaign_cfg WHERE network IN ('reacheffect','trafficstars','kadam','remoby') AND net_id=k ORDER BY campaign_id LIMIT 1
      ) END,
      (SELECT campaign_id FROM opt.campaign_cfg WHERE network<>'other' AND campaign_id=k),
      (SELECT campaign_id FROM opt.campaign_cfg WHERE network IN ('reacheffect','trafficstars','kadam','remoby') AND net_id=k ORDER BY campaign_id LIMIT 1)
    )
    WHEN p_zone ~ '^[0-9]+:' THEN (SELECT CASE WHEN count(*)=1 THEN min(campaign_id) END FROM opt.campaign_cfg WHERE network='youtarget' AND mode<>'off') END
  FROM opt.clean_zone(p_campaign) k
$$;


-- ===== Сбор из Remoby (только чтение) =======================================================================
-- Сутки Remoby: UTC, если не задан другой net_tz.
CREATE FUNCTION rm_days() RETURNS TABLE (campaign_id text, net_id text, day text) LANGUAGE sql STABLE AS $$
  SELECT c.campaign_id, c.net_id, to_char((now() AT TIME ZONE coalesce(c.net_tz,'UTC'))::date - g, 'YYYY-MM-DD')
  FROM opt.campaign_cfg c, generate_series(0, CASE WHEN c.spend_loaded_at IS NULL THEN 29 ELSE 3 END) g
  WHERE c.network='remoby' AND c.mode<>'off'
  ORDER BY 1, 3
$$;

-- Число из ответа Remoby. Иначе NULL.
CREATE FUNCTION rm_num(p text) RETURNS numeric LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN v ~ '^-?[0-9]+([.][0-9]+)?$' THEN v::numeric END
  FROM (SELECT trim(coalesce(p,'')) AS v) x
$$;

-- p: ответ POST /v1/advertiser/stats за один день одной кампании, group_by [placement_id, traffic_unit_id],
-- columns [impressions, clicks, cost]. Зона = placement_id. placement_id 0 или пусто = зона без ID.
-- Необязательное поле excluded_traffic_units: список traffic_unit_id со статусом excluded
-- (GET /v1/campaigns/{id}/traffic_units). Нужно только чтобы отметить уже исключённые площадки.
CREATE FUNCTION load_rm_spend(p_campaign text, p_day date, p jsonb) RETURNS int LANGUAGE plpgsql AS $$
DECLARE
  rows jsonb;
  excl text[] := '{}';
  n int := 0;
  blank float8;
  whole float8;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM opt.campaign_cfg WHERE campaign_id=p_campaign AND network='remoby') THEN
    RAISE EXCEPTION 'Remoby: кампания % не найдена', p_campaign;
  END IF;
  IF p IS NULL THEN
    rows := '[]'::jsonb;
  ELSIF jsonb_typeof(p) = 'array' THEN
    rows := p;
  ELSIF jsonb_typeof(p) = 'object' THEN
    IF p ? 'title' AND p ? 'status' AND NOT (p ? 'rows') THEN
      RAISE EXCEPTION 'Remoby: ошибка ответа %', left(p::text, 300);
    END IF;
    rows := coalesce(p->'rows', '[]'::jsonb);
    IF jsonb_typeof(rows) <> 'array' THEN RAISE EXCEPTION 'Remoby: неожиданный ответ %', left(p::text, 300); END IF;
    IF jsonb_typeof(p->'excluded_traffic_units') = 'array' THEN
      excl := ARRAY(SELECT jsonb_array_elements_text(p->'excluded_traffic_units'));
    END IF;
  ELSE
    RAISE EXCEPTION 'Remoby: неожиданный ответ %', left(p::text, 300);
  END IF;

  -- ответ обрезан (больше 100 000 строк): не затираем уже загруженный день неполными данными
  IF jsonb_typeof(p) = 'object' AND coalesce((p->>'truncated')::boolean, false) THEN
    PERFORM opt.notify('warn','rmtrunc:'||p_campaign||':'||p_day,
      format('Кампания %s: статистика Remoby за %s обрезана (truncated). День не перезаписан.', p_campaign, p_day));
    RETURN 0;
  END IF;

  DELETE FROM opt.zone_spend WHERE campaign_id=p_campaign AND stat_date=p_day;
  INSERT INTO opt.zone_spend(campaign_id, zone_id, stat_date, impressions, spend)
  SELECT p_campaign, z, p_day, sum(imp)::bigint, sum(sp)
  FROM (
    SELECT CASE WHEN trim(coalesce(x->>'placement_id','')) IN ('', '0') THEN '' ELSE trim(x->>'placement_id') END AS z,
           greatest(coalesce(opt.rm_num(x->>'impressions'), 0), 0) AS imp,
           greatest(coalesce(opt.rm_num(x->>'cost'), 0), 0) AS sp
    FROM jsonb_array_elements(rows) x
  ) q
  GROUP BY z;
  GET DIAGNOSTICS n = ROW_COUNT;

  INSERT INTO opt.campaign_spend(campaign_id, stat_date, spend)
  SELECT p_campaign, p_day, coalesce(sum(spend),0) FROM opt.zone_spend WHERE campaign_id=p_campaign AND stat_date=p_day
  ON CONFLICT (campaign_id, stat_date) DO UPDATE SET spend = excluded.spend, loaded_at = now();

  -- placement исключён, только если все его traffic unit исключены. Ничего не меняем в Remoby.
  INSERT INTO opt.zone_net(campaign_id, zone_id, enabled, coeff_raw, bid_mode)
  SELECT p_campaign, z, NOT bool_and(tu <> '' AND tu = ANY (excl)), 1, 'percent'
  FROM (
    SELECT CASE WHEN trim(coalesce(x->>'placement_id','')) IN ('', '0') THEN '' ELSE trim(x->>'placement_id') END AS z,
           trim(coalesce(x->>'traffic_unit_id','')) AS tu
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
        format('Кампания %s: %s%% расхода за неделю идёт без placement_id. Такие показы отключить нельзя, на них автопилот не влияет.',p_campaign,round((100*blank/whole)::numeric)));
    END IF;
  END IF;
  RETURN n;
END $$;

-- Карточка из GET /v1/campaigns?id={id}: {"items":[{id,status,price,pricing_model,limit_daily_budget,...}]} или сама карточка.
-- Работает только active. Ставка price: CPM за 1000 показов или CPC за клик, смотря по pricing_model.
CREATE FUNCTION load_rm_campaign(p_campaign text, p jsonb, p_tz text DEFAULT NULL) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
  d jsonb;
  st text;
BEGIN
  IF p IS NULL OR jsonb_typeof(p) <> 'object' THEN RETURN; END IF;
  IF p ? 'title' AND p ? 'status' AND jsonb_typeof(p->'status') = 'number' AND NOT (p ? 'items') THEN RETURN; END IF;
  IF jsonb_typeof(p->'items') = 'array' THEN
    SELECT x INTO d FROM jsonb_array_elements(p->'items') x
     WHERE 'rm' || (x->>'id') = p_campaign OR x->>'id' = p_campaign LIMIT 1;
    IF d IS NULL THEN RETURN; END IF;
  ELSE
    d := p;
  END IF;
  IF p_tz IS NOT NULL AND EXISTS (SELECT 1 FROM pg_timezone_names WHERE name=p_tz) THEN
    UPDATE opt.campaign_cfg SET net_tz=p_tz WHERE campaign_id=p_campaign AND net_tz IS DISTINCT FROM p_tz;
  END IF;
  st := d->>'status';
  IF st IS NOT NULL THEN
    PERFORM opt.load_campaign(p_campaign, jsonb_build_object('is_running', st = 'active'));
  END IF;
  IF d->>'limit_daily_budget' ~ '^[0-9]+([.][0-9]+)?$' THEN
    PERFORM opt.load_limits(p_campaign, jsonb_build_object('limit_money_day', d->>'limit_daily_budget'));
  END IF;
  IF d->>'price' ~ '^[0-9]+([.][0-9]+)?$' THEN
    PERFORM opt.load_campaign(p_campaign, jsonb_build_object('cost', d->>'price'));
  END IF;
  IF d->>'pricing_model' IS NOT NULL THEN
    UPDATE opt.campaign_cfg SET net_pay_model=d->>'pricing_model' WHERE campaign_id=p_campaign;
  END IF;
  -- managed-кампании ведёт менеджер Remoby: менять их через API нельзя
  IF d->>'managed_type' = 'managed' THEN
    UPDATE opt.campaign_cfg SET net_editable=false, net_lock_reason='кампанию ведёт менеджер Remoby' WHERE campaign_id=p_campaign;
  ELSE
    UPDATE opt.campaign_cfg SET net_editable=true, net_lock_reason=NULL WHERE campaign_id=p_campaign;
  END IF;
END $$;

DO $$ DECLARE f text; BEGIN
  FOR f IN SELECT p.oid::regprocedure FROM pg_proc p WHERE p.pronamespace='opt'::regnamespace AND p.proname IN ('sync_config_015','campaign_of','rm_days','load_rm_spend','load_rm_campaign') LOOP
    EXECUTE 'ALTER FUNCTION '||f||' SET enable_nestloop = off';
    EXECUTE 'ALTER FUNCTION '||f||' SET jit = off';
  END LOOP;
END $$;

-- Третья сеть: TrafficStars (только чтение / shadow). Префикс ID кампаний: ts (например ts1723313).
-- Единица управления: площадка {adspot_id} (spot_id в отчёте by-spot).
SET search_path = opt, public;

ALTER TABLE campaign_cfg DROP CONSTRAINT campaign_cfg_network;
ALTER TABLE campaign_cfg ADD CONSTRAINT campaign_cfg_network CHECK (network IN ('youtarget','reacheffect','trafficstars','other'));

DROP VIEW opt.v_campaign_status;
ALTER TABLE campaign_cfg DROP COLUMN net_id;
ALTER TABLE campaign_cfg ADD COLUMN net_id text GENERATED ALWAYS AS (regexp_replace(campaign_id,'^(re|ts)','')) STORED;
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
    ELSE 'YouTarget'
  END
$$;

-- ===== Настройки: три сети одним вызовом ===================================================================
CREATE OR REPLACE FUNCTION sync_config(p jsonb) RETURNS int LANGUAGE plpgsql AS $$
DECLARE x record; id text; n int := 0; ov text; cpm float8; top float8; keep text[] := '{}';
  m text := coalesce(nullif(p->>'mode',''),'auto');
  tm float8 := coalesce(nullif(p->>'target_lead','')::float8, 0.69);
  tq float8 := coalesce(nullif(p->>'target_qual','')::float8, 2.78);
  ts float8 := coalesce(nullif(p->>'target_cac','')::float8, 100);
  mx float8 := coalesce(nullif(p->>'max_cac','')::float8, 200);
  ho int := coalesce(nullif(p->>'holdout_percent','')::int, 0);
BEGIN
  SELECT min(override_mode) INTO ov FROM opt.campaign_cfg WHERE network<>'other' AND managed HAVING count(*)=count(override_mode) AND count(DISTINCT override_mode)=1;
  FOR x IN
    SELECT DISTINCT v.net, v.var, trim(i) AS i
    FROM (VALUES
      ('youtarget','YOUTARGET_CAMPAIGN_IDS',p->>'campaign_ids'),
      ('reacheffect','REACHEFFECT_CAMPAIGN_IDS',p->>'re_campaign_ids'),
      ('trafficstars','TRAFFICSTARS_CAMPAIGN_IDS',p->>'ts_campaign_ids')
    ) v(net,var,ids),
    unnest(string_to_array(coalesce(v.ids,''),',')) i
    WHERE trim(i)<>''
    ORDER BY 1 DESC, 3
  LOOP
    IF x.net='reacheffect' THEN x.i := regexp_replace(x.i,'^re',''); END IF;
    IF x.net='trafficstars' THEN x.i := regexp_replace(x.i,'^ts',''); END IF;
    IF x.i !~ '^[0-9]+$' THEN RAISE EXCEPTION '%: "%" не похоже на ID кампании', x.var, x.i; END IF;
    id := CASE x.net WHEN 'reacheffect' THEN 're' WHEN 'trafficstars' THEN 'ts' ELSE '' END || x.i;
    cpm := coalesce(
      CASE
        WHEN x.net='reacheffect' THEN nullif(p->>'re_base_cpm','')::float8
        WHEN x.net='trafficstars' THEN nullif(p->>'ts_base_cpm','')::float8
      END,
      nullif(p->>'base_cpm','')::float8, 1.5
    );
    top := CASE x.net
      WHEN 'reacheffect' THEN nullif(trunc(nullif(p->>'re_max_cpm','')::numeric,2),0)::float8
      WHEN 'trafficstars' THEN nullif(p->>'ts_max_cpm','')::float8
      ELSE nullif(p->>'max_cpm','')::float8
    END;
    INSERT INTO opt.campaign_cfg AS c (campaign_id,network,mode,target_msg,target_qual,target_sale,max_cac,base_cpm,holdout_percent,initial_msg,initial_qual,initial_cpm,override_mode,max_cpm,coeff_scale)
    VALUES (id,x.net,m,tm,tq,ts,mx,cpm,ho,tm,tq,cpm,ov,top,CASE WHEN x.net IN ('reacheffect','trafficstars') THEN 1 END)
    ON CONFLICT (campaign_id) DO UPDATE SET managed=true, max_cpm=top, mode=m, target_sale=ts, max_cac=mx, holdout_percent=ho,
      target_msg  = CASE WHEN c.initial_msg  IS DISTINCT FROM tm THEN tm ELSE c.target_msg END,
      target_qual = CASE WHEN c.initial_qual IS DISTINCT FROM tq THEN tq ELSE c.target_qual END,
      base_cpm    = CASE WHEN c.initial_cpm  IS DISTINCT FROM cpm THEN cpm ELSE c.base_cpm END,
      initial_msg=tm, initial_qual=tq, initial_cpm=cpm, updated_at=now();
    n := n+1; keep := keep||id;
  END LOOP;
  IF n = 0 THEN RAISE EXCEPTION 'YOUTARGET_CAMPAIGN_IDS, REACHEFFECT_CAMPAIGN_IDS и TRAFFICSTARS_CAMPAIGN_IDS пусты: автопилоту нечем управлять'; END IF;
  UPDATE opt.campaign_cfg SET mode='off', managed=false, updated_at=now() WHERE network<>'other' AND managed AND NOT campaign_id = ANY (keep);
  UPDATE opt.decision d SET status='expired', api_response=jsonb_build_object('why','кампания убрана из .env')
    FROM opt.campaign_cfg c WHERE c.campaign_id=d.campaign_id AND NOT c.managed AND d.status IN ('queued','waiting');
  RETURN n;
END $$;

-- ===== Чей это лид или визит ================================================================================
CREATE OR REPLACE FUNCTION campaign_of(p_campaign text, p_zone text) RETURNS text LANGUAGE sql STABLE AS $$
  SELECT CASE
    WHEN k <> '' THEN coalesce(
      -- явный префикс сети (re123, ts1723313) однозначен
      CASE WHEN k ~ '^(re|ts)[0-9]+$' THEN (SELECT campaign_id FROM opt.campaign_cfg WHERE network<>'other' AND campaign_id=k) END,
      -- один номер в двух кабинетах: зона YouTarget всегда вида «площадка:место», у ReachEffect/TrafficStars нет
      CASE WHEN p_zone <> '' AND p_zone !~ '^[0-9]+:' THEN (
        SELECT campaign_id FROM opt.campaign_cfg WHERE network IN ('reacheffect','trafficstars') AND net_id=k ORDER BY campaign_id LIMIT 1
      ) END,
      (SELECT campaign_id FROM opt.campaign_cfg WHERE network<>'other' AND campaign_id=k),
      (SELECT campaign_id FROM opt.campaign_cfg WHERE network IN ('reacheffect','trafficstars') AND net_id=k ORDER BY campaign_id LIMIT 1)
    )
    WHEN p_zone ~ '^[0-9]+:' THEN (SELECT CASE WHEN count(*)=1 THEN min(campaign_id) END FROM opt.campaign_cfg WHERE network='youtarget' AND mode<>'off') END
  FROM opt.clean_zone(p_campaign) k
$$;

-- ===== Кэш OAuth-токенов (TrafficStars ротирует refresh_token при каждом обновлении) =======================
CREATE TABLE net_token (
  network       text PRIMARY KEY,
  access_token  text,
  refresh_token text NOT NULL,
  expires_at    timestamptz,
  seed_hash     text,
  updated_at    timestamptz NOT NULL DEFAULT now()
);

CREATE FUNCTION get_net_token(p_network text, p_env_refresh text)
RETURNS TABLE (access_token text, refresh_token text, needs_refresh boolean) LANGUAGE plpgsql AS $$
DECLARE
  r opt.net_token;
  h text := md5(coalesce(p_env_refresh,''));
BEGIN
  SELECT * INTO r FROM opt.net_token WHERE network=p_network;
  IF NOT FOUND OR (coalesce(p_env_refresh,'')<>'' AND r.seed_hash IS DISTINCT FROM h) THEN
    -- новый или обновлённый в .env токен: сбрасываем кэш
    RETURN QUERY SELECT NULL::text, coalesce(nullif(p_env_refresh,''), r.refresh_token), true;
    RETURN;
  END IF;
  IF r.access_token IS NOT NULL AND r.expires_at IS NOT NULL AND r.expires_at > now() + interval '1 hour' THEN
    RETURN QUERY SELECT r.access_token, r.refresh_token, false;
  ELSE
    RETURN QUERY SELECT NULL::text, r.refresh_token, true;
  END IF;
END $$;

CREATE FUNCTION save_net_token(p_network text, p_access text, p_refresh text, p_expires_in int, p_env_refresh text)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE
  ttl int := greatest(coalesce(p_expires_in, 3600), 60);
  rt  text := coalesce(nullif(p_refresh,''), nullif(p_env_refresh,''));
BEGIN
  IF coalesce(p_access,'') = '' THEN RAISE EXCEPTION '%: пустой access_token', p_network; END IF;
  IF rt IS NULL THEN RAISE EXCEPTION '%: пустой refresh_token', p_network; END IF;
  INSERT INTO opt.net_token(network, access_token, refresh_token, expires_at, seed_hash, updated_at)
  VALUES (p_network, p_access, rt, now() + make_interval(secs => ttl), md5(coalesce(p_env_refresh,'')), now())
  ON CONFLICT (network) DO UPDATE SET
    access_token  = excluded.access_token,
    refresh_token = excluded.refresh_token,
    expires_at    = excluded.expires_at,
    seed_hash     = excluded.seed_hash,
    updated_at    = now();
  RETURN p_access;
END $$;

-- ===== Сбор из TrafficStars (только чтение) ================================================================
CREATE FUNCTION ts_days() RETURNS TABLE (campaign_id text, net_id text, day text) LANGUAGE sql STABLE AS $$
  SELECT c.campaign_id, c.net_id, to_char((now() AT TIME ZONE coalesce(c.net_tz,'UTC'))::date - g, 'YYYY-MM-DD')
  FROM opt.campaign_cfg c, generate_series(0, CASE WHEN c.spend_loaded_at IS NULL THEN 29 ELSE 3 END) g
  WHERE c.network='trafficstars' AND c.mode<>'off'
  ORDER BY 1, 3
$$;

CREATE FUNCTION load_ts_spend(p_campaign text, p_day date, p jsonb) RETURNS int LANGUAGE plpgsql AS $$
DECLARE
  rows jsonb;
  n int := 0;
  total_spend numeric := 0;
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

  INSERT INTO opt.zone_spend(campaign_id, zone_id, stat_date, impressions, spend)
  SELECT p_campaign,
         trim(coalesce(x->>'spot_id', '')),
         p_day,
         sum(greatest(coalesce((x->>'impressions')::numeric, 0), 0))::bigint,
         sum(greatest(coalesce((x->>'amount')::numeric, 0), 0))
  FROM jsonb_array_elements(rows) x
  GROUP BY 2
  ON CONFLICT (campaign_id, zone_id, stat_date) DO UPDATE
    SET impressions = excluded.impressions, spend = excluded.spend, loaded_at = now();
  GET DIAGNOSTICS n = ROW_COUNT;

  SELECT coalesce(sum(greatest(coalesce((x->>'amount')::numeric, 0), 0)), 0) INTO total_spend
  FROM jsonb_array_elements(rows) x;
  IF n > 0 OR total_spend > 0 THEN
    INSERT INTO opt.campaign_spend(campaign_id, stat_date, spend) VALUES (p_campaign, p_day, total_spend)
    ON CONFLICT (campaign_id, stat_date) DO UPDATE SET spend = excluded.spend, loaded_at = now();
  END IF;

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

CREATE FUNCTION load_ts_campaign(p_campaign text, p jsonb) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
  is_run boolean;
  cpm_val text;
  excl text[] := '{}';
BEGIN
  IF p IS NULL OR jsonb_typeof(p) <> 'object' THEN RETURN; END IF;
  IF jsonb_typeof(p->'active') = 'boolean' THEN
    is_run := (p->>'active')::boolean AND coalesce(p->>'status','') NOT IN ('paused','disabled','rejected');
  END IF;
  IF p ? 'max_daily' AND p->>'max_daily' ~ '^[0-9]+([.][0-9]+)?$' THEN
    PERFORM opt.load_limits(p_campaign, jsonb_build_object('limit_money_day', p->>'max_daily'));
  END IF;
  cpm_val := coalesce(nullif(p->>'price',''), nullif(p->>'ecpm',''));
  PERFORM opt.load_campaign(p_campaign, jsonb_strip_nulls(jsonb_build_object('cost', cpm_val, 'is_running', is_run)));

  IF jsonb_typeof(p->'exclude_spots') = 'array' THEN
    SELECT coalesce(array_agg(trim(x)), '{}') INTO excl FROM jsonb_array_elements_text(p->'exclude_spots') x;
  END IF;
  INSERT INTO opt.zone_net(campaign_id, zone_id, enabled, coeff_raw, bid_mode)
  SELECT p_campaign, z, NOT z = ANY (excl), 1, 'percent'
  FROM (SELECT DISTINCT zone_id AS z FROM opt.zone_spend WHERE campaign_id=p_campaign AND zone_id<>'') q
  ON CONFLICT (campaign_id, zone_id) DO UPDATE SET enabled=excluded.enabled, coeff_raw=1, bid_mode='percent', seen_at=now();
  UPDATE opt.campaign_cfg SET net_editable=true, net_lock_reason=NULL WHERE campaign_id=p_campaign;
END $$;

-- Защита от вложенных циклов для новых/обновлённых функций
DO $$ DECLARE f text; BEGIN
  FOR f IN SELECT p.oid::regprocedure FROM pg_proc p WHERE p.pronamespace='opt'::regnamespace AND p.proname IN ('sync_config','campaign_of','load_ts_spend','load_ts_campaign') LOOP
    EXECUTE 'ALTER FUNCTION '||f||' SET enable_nestloop = off';
    EXECUTE 'ALTER FUNCTION '||f||' SET jit = off';
  END LOOP;
END $$;

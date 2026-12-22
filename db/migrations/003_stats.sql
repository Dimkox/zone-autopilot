SET search_path = opt, public;

-- P(X <= k) для Пуассона, счёт в логарифмах
CREATE FUNCTION poisson_cdf(k bigint, lambda float8) RETURNS float8 LANGUAGE plpgsql IMMUTABLE STRICT AS $$
DECLARE lt float8; s float8 := 0;
BEGIN
  IF k < 0 THEN RETURN 0; END IF;
  IF lambda <= 0 OR k > lambda + 10*sqrt(lambda) + 10 THEN RETURN 1; END IF;
  lt := -lambda;
  FOR i IN 0..k LOOP
    IF i > 0 THEN lt := lt + ln(lambda) - ln(i::float8); END IF;
    IF lt > -700 THEN s := s + exp(lt); END IF;
  END LOOP;
  RETURN least(s, 1);
END $$;

CREATE FUNCTION in_holdout(p_zone text, p_percent int) RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
  SELECT ('x'||substr(md5('holdout:'||p_zone),1,7))::bit(28)::int % 100 < p_percent
$$;

-- Накопленные цифры по зоне за полные сутки
CREATE VIEW v_zone AS
WITH z AS (
  SELECT s.campaign_id, s.zone_id, min(s.source_id) AS source_id,
         sum(s.spend)::float8 AS spend, sum(s.impressions)::float8 AS imps,
         coalesce(sum(s.spend) FILTER (WHERE s.stat_date <= c.quality_through),0)::float8 AS spend_quality,
         coalesce(sum(s.spend) FILTER (WHERE s.stat_date < current_date - c.sale_lag_days AND s.stat_date <= c.quality_through),0)::float8 AS spend_matured,
         coalesce(sum(s.spend) FILTER (WHERE s.stat_date >= current_date - 7),0)::float8 AS spend_7d
  FROM opt.zone_spend s JOIN opt.campaign_cfg c USING (campaign_id)
  LEFT JOIN opt.zone_state st USING (campaign_id, zone_id)
  WHERE s.stat_date < current_date AND s.stat_date >= current_date - c.lookback_days
    AND s.stat_date >= coalesce(st.stats_from, '2000-01-01')
  GROUP BY 1,2
), e AS (
  SELECT k.campaign_id, k.zone_id,
         count(DISTINCT e.subid) FILTER (WHERE e.type='message')   AS msgs,
         count(DISTINCT e.subid) FILTER (WHERE e.type='qualified') AS quals,
         count(DISTINCT e.subid) FILTER (WHERE e.type='sale')      AS sales,
         max(e.received_at)      FILTER (WHERE e.type='sale')      AS last_sale_at
  FROM opt.click k JOIN opt.event e USING (subid) JOIN opt.campaign_cfg c USING (campaign_id)
  LEFT JOIN opt.zone_state st USING (campaign_id, zone_id)
  WHERE k.clicked_at >= current_date - c.lookback_days AND k.clicked_at < current_date
    AND k.clicked_at >= coalesce(st.stats_from, '2000-01-01')
  GROUP BY 1,2
)
SELECT z.*, coalesce(e.msgs,0) msgs, coalesce(e.quals,0) quals, coalesce(e.sales,0) sales, e.last_sale_at,
       coalesce(st.state,'active') state, coalesce(st.weight,1) weight,
       coalesce(st.locked,false) OR opt.in_holdout(z.zone_id, c.holdout_percent) AS locked,
       opt.in_holdout(z.zone_id, c.holdout_percent) AS holdout,
       st.since, st.kill_rule, coalesce(st.stats_from,'2000-01-01') stats_from
FROM z JOIN opt.campaign_cfg c USING (campaign_id)
LEFT JOIN e USING (campaign_id, zone_id) LEFT JOIN opt.zone_state st USING (campaign_id, zone_id);

-- Самое сильное сработавшее правило; пустой результат = отключать не за что
CREATE FUNCTION kill_test(c opt.campaign_cfg, p_alpha float8, spend float8, spend_quality float8, spend_matured float8,
                          msgs bigint, quals bigint, sales bigint)
RETURNS TABLE (rule text, t_spend float8, events bigint, expected float8, p float8) LANGUAGE sql STABLE AS $$
  SELECT * FROM (
    SELECT r, s, n, s/lim AS e, opt.poisson_cdf(n, s/lim) AS p
    FROM (VALUES ('msg_cost',  spend,         msgs,  c.target_msg*c.tol_msg),
                 ('qual_cost', spend_quality, quals, c.target_qual*c.tol_qual),
                 ('sale_cost', spend_matured, sales, c.target_sale*c.tol_sale)) v(r,s,n,lim)
  ) q WHERE p <= p_alpha ORDER BY p LIMIT 1
$$;

CREATE FUNCTION health(p_campaign text) RETURNS jsonb LANGUAGE sql STABLE AS $$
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
  f AS (SELECT *,
      coalesce(spend_age_h < 3 AND events_age_h < 3, false) AS fresh,
      coalesce(match_rate >= 0.9, true) AS matched,
      coalesce(p_drop > 0.01, true) AS funnel_alive,
      -- новая кампания: расход уже заметен, а лидов нет вообще. Похоже на неработающий постбэк, а не на плохие зоны
      NOT (coalesce(spend_all,0) >= 15*target_msg*max_cac/target_sale AND msg_y + msg_b = 0) AS ever_alive
    FROM x)
  SELECT jsonb_build_object('spend_age_h', round(spend_age_h::numeric,1), 'events_age_h', round(events_age_h::numeric,1),
    'match_rate', round(match_rate::numeric,2), 'msg_yesterday', msg_y, 'spend_yesterday', round(coalesce(spend_y,0)::numeric,2), 'p_drop', p_drop,
    'fresh', fresh, 'matched', matched, 'funnel_alive', funnel_alive, 'ever_alive', ever_alive,
    'healthy', fresh AND matched AND funnel_alive AND ever_alive) FROM f
$$;

-- Кампания целиком против цели и потолка: по продажам за период и по лидам за 7 дней
CREATE VIEW v_campaign_status AS
WITH a AS (
  SELECT c.*,
    (SELECT coalesce(sum(spend),0)::float8 FROM opt.zone_spend s WHERE s.campaign_id=c.campaign_id
       AND s.stat_date >= current_date-c.lookback_days AND s.stat_date < current_date-c.sale_lag_days AND s.stat_date <= c.quality_through) AS spend_matured,
    (SELECT count(DISTINCT e.subid) FROM opt.event e JOIN opt.click k USING (subid) WHERE k.campaign_id=c.campaign_id AND e.type='sale'
       AND k.clicked_at >= current_date-c.lookback_days) AS sales,
    (SELECT coalesce(sum(spend),0)::float8 FROM opt.zone_spend s WHERE s.campaign_id=c.campaign_id
       AND s.stat_date >= current_date-c.lookback_days AND s.stat_date < current_date) AS spend,
    (SELECT coalesce(sum(spend),0)::float8 FROM opt.zone_spend s WHERE s.campaign_id=c.campaign_id
       AND s.stat_date >= current_date-7 AND s.stat_date < current_date) AS spend_7d,
    (SELECT min(stat_date) FROM opt.zone_spend s WHERE s.campaign_id=c.campaign_id AND s.spend>0) AS first_day,
    (SELECT count(DISTINCT e.subid) FROM opt.event e JOIN opt.click k USING (subid) WHERE k.campaign_id=c.campaign_id AND e.type='message'
       AND k.clicked_at >= current_date-c.lookback_days AND k.clicked_at < current_date) AS leads,
    (SELECT count(DISTINCT e.subid) FROM opt.event e JOIN opt.click k USING (subid) WHERE k.campaign_id=c.campaign_id AND e.type='message'
       AND k.clicked_at >= current_date-7 AND k.clicked_at < current_date) AS leads_7d,
    (SELECT count(DISTINCT e.subid) FROM opt.event e JOIN opt.click k USING (subid) WHERE k.campaign_id=c.campaign_id AND e.type='qualified'
       AND k.clicked_at >= current_date-c.lookback_days AND k.clicked_at < current_date) AS quals
  FROM opt.campaign_cfg c)
SELECT campaign_id, coalesce(override_mode,mode) AS mode, spend, leads, quals, sales, spend_7d, leads_7d, spend_matured,
  spend/nullif(leads,0) AS cost_per_lead, spend_7d/nullif(leads_7d,0) AS cost_per_lead_7d, spend/nullif(quals,0) AS cost_per_qual, spend/nullif(sales,0) AS cac,
  target_msg, target_qual, target_sale, max_cac, paused_at,
  CASE WHEN opt.poisson_cdf(sales, spend_matured/max_cac) <= alpha THEN 'stop'
       WHEN opt.poisson_cdf(sales, spend_matured/target_sale) <= alpha THEN 'above_target' ELSE 'ok' END AS sale_status,
  -- остановка по лидам: только после недели работы, чтобы чистка зон успела сработать
  CASE WHEN first_day <= current_date-7 AND spend_7d >= lead_stop_spend
         AND opt.poisson_cdf(leads_7d, spend_7d/(target_msg*max_cac/target_sale)) <= alpha THEN 'stop'
       WHEN opt.poisson_cdf(leads_7d, spend_7d/target_msg) <= alpha THEN 'above_target' ELSE 'ok' END AS lead_status
FROM a WHERE network='youtarget';

CREATE VIEW v_holdout AS
SELECT campaign_id, holdout, count(*) zones, sum(spend) spend, sum(msgs) leads, sum(quals) quals,
       sum(spend)/nullif(sum(msgs),0) AS cost_per_lead, sum(spend)/nullif(sum(quals),0) AS cost_per_qual
FROM opt.v_zone GROUP BY 1,2;

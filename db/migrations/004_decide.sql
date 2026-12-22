SET search_path = opt, public;

-- Ручные правки в кабинете важнее автоматики: расхождение закрепляет зону
CREATE FUNCTION lock_manual(p_campaign text) RETURNS SETOF text LANGUAGE sql AS $$
  INSERT INTO opt.zone_state AS s (campaign_id, zone_id, state, weight, locked, lock_reason)
  SELECT n.campaign_id, n.zone_id, CASE WHEN n.enabled THEN 'active' ELSE 'killed' END,
         coalesce(n.coeff_raw/c.coeff_scale, z.weight, 1), true, 'manual'
  FROM opt.zone_net n JOIN opt.campaign_cfg c USING (campaign_id) LEFT JOIN opt.zone_state z USING (campaign_id, zone_id)
  WHERE n.campaign_id=p_campaign AND NOT coalesce(z.locked,false) AND n.seen_at > coalesce(z.since,'-infinity')
    AND (n.enabled <> (coalesce(z.state,'active')<>'killed') OR n.bid_mode <> 'percent'
         OR (n.enabled AND c.coeff_scale IS NOT NULL AND abs(n.coeff_raw/c.coeff_scale-coalesce(z.weight,1)) > 0.0051))
    -- решение в пути или применённое вокруг снимка: это наша правка, а не ручная. 30 минут запаса, потому что
    -- сбор мог прочитать страницу до записи, а сохранить её после
    AND NOT EXISTS (SELECT 1 FROM opt.decision d WHERE d.campaign_id=n.campaign_id AND d.level='zone' AND d.unit_id=n.zone_id
                    AND (d.status='sending' OR (d.attempts>0 AND d.status IN ('queued','failed','expired') AND d.claimed_at > n.seen_at - interval '2 days') OR d.applied_at > n.seen_at - interval '30 minutes'))
  ON CONFLICT (campaign_id, zone_id) DO UPDATE SET locked=true, lock_reason='manual', state=excluded.state, weight=excluded.weight, since=now()
  RETURNING s.zone_id
$$;

CREATE FUNCTION decide(p_campaign text) RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE c opt.campaign_cfg; h jsonb; r bigint; md text; st text; total7 float8; used7 float8; cap float8; big boolean; big_used boolean; z record;
BEGIN
  IF current_setting('TimeZone') <> 'Europe/Moscow' THEN RAISE EXCEPTION 'Сессия должна быть в Europe/Moscow, сейчас %', current_setting('TimeZone'); END IF;
  SELECT * INTO STRICT c FROM opt.campaign_cfg WHERE campaign_id = p_campaign FOR UPDATE;
  md := coalesce(c.override_mode, c.mode);
  h := opt.health(p_campaign);
  INSERT INTO opt.run(campaign_id, healthy, health) VALUES (p_campaign, (h->>'healthy')::bool, h) RETURNING id INTO r;
  IF md = 'off' OR NOT (h->>'healthy')::bool THEN RETURN r; END IF;
  -- недоехавшее вчерашнее решение устарело: пересчитываем на свежих данных
  UPDATE opt.decision SET status='expired' WHERE campaign_id=p_campaign AND level='zone' AND status='queued';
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
        SELECT source_id, sum(spend) sp, sum(spend_quality) sq, sum(spend_matured) sm, sum(msgs)::bigint m, sum(quals)::bigint q, sum(sales)::bigint sa
        FROM opt.v_zone WHERE campaign_id=p_campaign AND source_id<>'' AND (state<>'killed' OR kill_rule LIKE 'source_%')
        GROUP BY 1 HAVING count(*) >= 3) s
      CROSS JOIN LATERAL opt.kill_test(c, c.alpha_strict, s.sp, s.sq, s.sm, s.m, s.q, s.sa) k)
    SELECT v.zone_id, v.spend_7d, v.weight, coalesce(k.rule, 'source_'||src.rule) AS rule, coalesce(k.t_spend, src.t_spend) t_spend,
           coalesce(k.events, src.events) events, coalesce(k.expected, src.expected) expected, coalesce(k.p, src.p) p
    FROM opt.v_zone v
    LEFT JOIN LATERAL opt.kill_test(c, c.alpha, v.spend, v.spend_quality, v.spend_matured, v.msgs, v.quals, v.sales) k ON true
    LEFT JOIN src ON src.source_id=v.source_id AND v.sales=0 AND v.msgs < v.spend/(c.target_msg*c.tol_msg)
    WHERE v.campaign_id=p_campaign AND v.state<>'killed' AND NOT v.locked AND (k.rule IS NOT NULL OR src.rule IS NOT NULL)
    ORDER BY v.spend_7d DESC, coalesce(k.p, src.p), v.zone_id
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
  SELECT r,p_campaign,v.zone_id,'restore','late_sale',v.spend,v.sales,v.weight,st FROM opt.v_zone v
  WHERE v.campaign_id=p_campaign AND v.state='killed' AND NOT v.locked AND v.last_sale_at > v.since
    AND NOT EXISTS (SELECT 1 FROM opt.kill_test(c,c.alpha,v.spend,v.spend_quality,v.spend_matured,v.msgs,v.quals,v.sales))
  ON CONFLICT DO NOTHING;

  -- 3. повторный тест: одна попытка на зону, до 5 в день, только если провал был неявным
  INSERT INTO opt.decision(run_id,campaign_id,unit_id,action,rule,old_weight,new_weight,status)
  SELECT r,p_campaign,s.zone_id,'retest','cooldown',s.weight,c.weight_min,st FROM opt.zone_state s
  WHERE s.campaign_id=p_campaign AND s.state='killed' AND NOT s.locked AND s.stats_from='2000-01-01'
    AND s.kill_p > 0.005 AND s.kill_rule NOT LIKE 'source_%' AND s.since < now() - make_interval(days => c.retest_days)
    AND NOT opt.in_holdout(s.zone_id, c.holdout_percent) AND c.coeff_scale IS NOT NULL
  ORDER BY s.since LIMIT 5 ON CONFLICT DO NOTHING;

  -- 4. коэффициент = ценность показа * bid_share / базовый CPM. От показов, а не от расхода: расход сам зависит от коэффициента
  IF c.coeff_scale IS NOT NULL THEN
    INSERT INTO opt.decision(run_id,campaign_id,unit_id,action,rule,spend,events,old_weight,new_weight,status)
    SELECT r,p_campaign,q.zone_id,'weight','value_'||c.bid_event,q.spend,q.n,q.weight,q.w,st
    FROM (SELECT v.zone_id, v.spend, v.weight, ev.n,
                 round(least(c.weight_max, greatest(c.weight_min, c.bid_share * ev.target * (ev.n + c.prior_spend/ev.target)
                   / (v.imps*c.base_cpm/1000 + c.prior_spend)))::numeric,2)::float8 AS w
          FROM opt.v_zone v
          CROSS JOIN LATERAL (SELECT CASE c.bid_event WHEN 'message' THEN v.msgs ELSE v.quals END AS n,
                                     CASE c.bid_event WHEN 'message' THEN c.target_msg ELSE c.target_qual END AS target) ev
          WHERE v.campaign_id=p_campaign AND v.state<>'killed' AND NOT v.locked AND v.imps >= c.weight_min_imps) q
    WHERE abs(q.w - q.weight) >= c.weight_step - 1e-9
      AND NOT EXISTS (SELECT 1 FROM opt.decision d WHERE d.run_id=r AND d.unit_id=q.zone_id)
    ON CONFLICT DO NOTHING;
  END IF;
  RETURN r;
END $$;

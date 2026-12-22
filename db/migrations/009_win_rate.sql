-- Win-rate: снижение ставки может не удешевить зону, а лишить её показов. Это то же отключение, только без проверки на 5%.
SET search_path = opt, public;

ALTER TABLE zone_spend ADD COLUMN bids bigint CHECK (bids >= 0);      -- наших ставок в аукционах; NULL = сеть не отдала
ALTER TABLE campaign_cfg ADD COLUMN alpha_cut float8 NOT NULL DEFAULT 0.2 CHECK (alpha_cut > 0 AND alpha_cut <= 1);
ALTER TABLE campaign_cfg ADD COLUMN collapse_share float8 NOT NULL DEFAULT 0.5 CHECK (collapse_share > 0 AND collapse_share < 1); -- win-rate упал вдвое сильнее ставки

-- Ответ POST /stat/report/nested за один день: зоны, показы, ставки. Необязательный источник: сбой расчёту не мешает
CREATE FUNCTION load_bids(p_campaign text, p_day date, p jsonb) RETURNS int LANGUAGE plpgsql AS $$
DECLARE n int := 0;
BEGIN
  IF jsonb_typeof(p->'items') = 'array' THEN
    UPDATE opt.zone_spend s SET bids=x.b FROM (
      SELECT i->>'zone' AS z, CASE jsonb_typeof(i->'bids') WHEN 'number' THEN (i->>'bids')::float8 WHEN 'object' THEN CASE jsonb_typeof(i->'bids'->'current') WHEN 'number' THEN (i->'bids'->>'current')::float8 END END::bigint AS b
      FROM jsonb_array_elements(p->'items') i) x
    WHERE s.campaign_id=p_campaign AND s.stat_date=p_day AND s.zone_id=x.z AND x.b >= s.impressions;
    GET DIAGNOSTICS n = ROW_COUNT;
  END IF;
  IF n = 0 AND EXISTS (SELECT 1 FROM opt.zone_spend WHERE campaign_id=p_campaign AND stat_date=p_day AND impressions >= 1000) THEN
    PERFORM opt.notify('warn','bids:'||p_campaign||':'||to_char(current_date,'IYYY-IW'), format('Кампания %s: YouTarget не отдал win-rate по зонам. Слежу за показами, это грубее.',p_campaign));
  END IF;
  RETURN n;
END $$;

CREATE VIEW v_win_rate AS
SELECT campaign_id, sum(impressions)::float8/sum(bids) AS win_rate, sum(bids) AS bids, count(DISTINCT zone_id) AS zones
FROM opt.zone_spend WHERE bids > 0 AND stat_date >= current_date-7 AND stat_date < current_date GROUP BY 1;

-- Зоны, где последнее снижение ставки уронило win-rate сильнее, чем саму ставку. Нужно два полных дня после снижения.
-- Нет данных о ставках в аукционах: сравниваем показы в день. Общий сдвиг кампании вычитается по зонам, которые не трогали.
CREATE FUNCTION collapsed(p_campaign text) RETURNS TABLE (zone_id text, old_weight float8, new_weight float8, before float8, after float8) LANGUAGE sql STABLE AS $$
  WITH ch AS (
    SELECT d.unit_id, d.action, d.old_weight, d.new_weight, d.applied_at::date AS day, row_number() OVER (PARTITION BY d.unit_id ORDER BY d.applied_at DESC, d.id DESC) AS n
    FROM opt.decision d WHERE d.campaign_id=p_campaign AND d.level='zone' AND d.status='applied'
  ), start AS (SELECT min(stat_date) AS d FROM opt.zone_spend WHERE campaign_id=p_campaign
  ), cut AS (
    SELECT a.unit_id, a.old_weight, a.new_weight, a.day, greatest(a.day-7, coalesce(b.day+1,'2000-01-01'), start.d) AS since
    FROM ch a CROSS JOIN start LEFT JOIN ch b ON b.unit_id=a.unit_id AND b.n=2
    JOIN opt.zone_state z ON z.campaign_id=p_campaign AND z.zone_id=a.unit_id AND z.state<>'killed' AND NOT z.locked AND abs(z.weight-a.new_weight) < 0.0051
    WHERE a.n=1 AND a.action='weight' AND a.new_weight < a.old_weight AND a.day <= current_date-3
  ), m AS (
    SELECT cut.*, coalesce(sum(s.impressions) FILTER (WHERE s.stat_date < cut.day),0)::float8/nullif(cut.day-cut.since,0) AS ib, coalesce(sum(s.impressions) FILTER (WHERE s.stat_date > cut.day),0)::float8/(current_date-1-cut.day) AS ia,
      sum(s.impressions) FILTER (WHERE s.stat_date < cut.day) AS nb,
      sum(s.impressions) FILTER (WHERE s.stat_date < cut.day AND s.bids>0)::float8/sum(s.bids) FILTER (WHERE s.stat_date < cut.day) AS wb, sum(s.impressions) FILTER (WHERE s.stat_date > cut.day AND s.bids>0)::float8/sum(s.bids) FILTER (WHERE s.stat_date > cut.day) AS wa
    FROM cut JOIN opt.zone_spend s ON s.campaign_id=p_campaign AND s.zone_id=cut.unit_id AND s.stat_date >= cut.since AND s.stat_date < current_date
    GROUP BY 1,2,3,4,5
  ), r AS (
    SELECT m.*, t.ib AS tib, t.ia AS tia, CASE WHEN m.wb>0 AND m.wa IS NOT NULL THEN m.wa/m.wb/coalesce(nullif(t.wa/nullif(t.wb,0),0),1) ELSE m.ia/nullif(m.ib,0)/coalesce(nullif(t.ia/nullif(t.ib,0),0),1) END AS k
    FROM m CROSS JOIN LATERAL (
      SELECT coalesce(sum(s.impressions) FILTER (WHERE s.stat_date < m.day),0)::float8/nullif(m.day-m.since,0) AS ib, coalesce(sum(s.impressions) FILTER (WHERE s.stat_date > m.day),0)::float8/(current_date-1-m.day) AS ia,
        sum(s.impressions) FILTER (WHERE s.stat_date < m.day AND s.bids>0)::float8/sum(s.bids) FILTER (WHERE s.stat_date < m.day) AS wb, sum(s.impressions) FILTER (WHERE s.stat_date > m.day AND s.bids>0)::float8/sum(s.bids) FILTER (WHERE s.stat_date > m.day) AS wa
      FROM opt.zone_spend s WHERE s.campaign_id=p_campaign AND s.stat_date >= m.since AND s.stat_date < current_date
        AND NOT EXISTS (SELECT 1 FROM ch WHERE ch.unit_id=s.zone_id AND ch.day >= m.since)) t
  )
  SELECT r.unit_id, r.old_weight, r.new_weight, coalesce(wb,r.ib), CASE WHEN wb>0 AND wa IS NOT NULL THEN wa ELSE r.ia END FROM r CROSS JOIN opt.campaign_cfg c
  WHERE c.campaign_id=p_campaign AND nb >= 1000 AND k < c.collapse_share*r.new_weight/r.old_weight
    AND (r.tib = 0 OR r.tia >= 0.2*r.tib)  -- вся кампания встала (баланс, лимит, пауза): это не про ставку зоны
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
    SELECT v.zone_id, v.spend_7d, v.weight, coalesce(k.rule, 'source_'||src.rule) AS rule, coalesce(k.t_spend, src.t_spend) t_spend,
           coalesce(k.events, src.events) events, coalesce(k.expected, src.expected) expected, coalesce(k.p, src.p) p
    FROM opt.v_zone v
    LEFT JOIN LATERAL opt.kill_test(c, c.alpha, v.spend, v.spend_quality, v.spend_matured, v.msgs, v.quals_closed, v.sales_matured) k ON true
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

CREATE OR REPLACE FUNCTION daily_run(p_campaign text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c opt.campaign_cfg; r bigint; h jsonb; locked int; g text; s opt.v_campaign_status; md text; txt text;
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
        CASE WHEN NOT (h->>'funnel_alive')::boolean THEN 'лиды резко упали' END, CASE WHEN NOT (h->>'ever_alive')::boolean THEN 'лидов нет совсем' END)));
    RETURN jsonb_build_object('status','unhealthy','health',h,'guard',g);
  END IF;
  SELECT count(*) INTO locked FROM opt.lock_manual(p_campaign);
  IF md='auto' THEN PERFORM opt.calibrate(p_campaign); END IF;
  r := opt.decide(p_campaign);
  UPDATE opt.campaign_cfg SET last_day_done=current_date WHERE campaign_id=p_campaign;
  SELECT * INTO STRICT s FROM opt.v_campaign_status WHERE campaign_id=p_campaign;
  SELECT format(E'Кампания %s, %s%s\nВчера: $%s, лидов %s\nЗа 7 дней: $%s, лид $%s (цель $%s)\nВсего: $%s, квалификаций %s, продаж %s, CAC %s\nРешения: отключить %s, вернуть %s, перепроверить %s, ставка %s%s%s%s',
      p_campaign, to_char(current_date,'DD.MM'), CASE WHEN md='shadow' THEN ' [shadow]' ELSE '' END,
      h->>'spend_yesterday', h->>'msg_yesterday', round(s.spend_7d::numeric,2), coalesce(round(s.cost_per_lead_7d::numeric,2)::text,'—'), round(s.target_msg::numeric,2),
      round(s.spend::numeric,2), s.quals, s.sales, coalesce('$'||round(s.cac::numeric,0),'—'),
      count(*) FILTER (WHERE action='kill'), count(*) FILTER (WHERE action='restore'), count(*) FILTER (WHERE action='retest'), count(*) FILTER (WHERE action='weight'),
      CASE WHEN count(*) FILTER (WHERE rule='win_rate') > 0 THEN format(', из них возвращено из-за обвала win-rate %s',count(*) FILTER (WHERE rule='win_rate')) ELSE '' END
        || coalesce((SELECT format(E'\nWin-rate за 7 дней: %s%%%s', round((w.win_rate*100)::numeric,1), CASE WHEN w.win_rate < 0.1 THEN '. Ставка ниже рынка: объём ограничивает она, а не бюджет. Поднять её можете только вы.' ELSE '' END)
             FROM opt.v_win_rate w WHERE w.campaign_id=p_campaign),''),
      CASE WHEN locked>0 THEN format(E'\nЗакреплено после ручных правок: %s',locked) ELSE '' END,
      CASE WHEN s.lead_status<>'ok' THEN E'\nЛид дороже цели: зоны чистятся, но проверьте прелендер и бота.' ELSE '' END)
    INTO txt FROM opt.decision WHERE run_id=r;
  PERFORM opt.notify('info','run:'||p_campaign||':'||current_date, txt);
  RETURN jsonb_build_object('status','done','run',r,'guard',g,'locked',locked);
END $$;

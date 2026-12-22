-- Исправления по issues #1, #2, #4-#9. Миграции 001-007 не меняются.
SET search_path = opt, public;

-- #4: членство в управляемом наборе отдельно от режима. Рубильник не воскрешает кампанию, убранную из .env
ALTER TABLE campaign_cfg ADD COLUMN managed boolean NOT NULL DEFAULT true;
UPDATE campaign_cfg SET managed = (mode <> 'off') WHERE network='youtarget';
CREATE FUNCTION eff_mode(c opt.campaign_cfg) RETURNS text LANGUAGE sql STABLE AS $$
  SELECT CASE WHEN c.managed THEN coalesce(c.override_mode, c.mode) ELSE 'off' END
$$;

-- #7: откат ждёт исхода отправки, которая уже в пути; ссылка на исходное решение не даёт задвоить откат
ALTER TABLE decision DROP CONSTRAINT decision_status_check;
ALTER TABLE decision ADD CONSTRAINT decision_status_check CHECK (status IN ('shadow','waiting','queued','sending','applied','failed','expired'));
ALTER TABLE decision ADD COLUMN rollback_of bigint REFERENCES decision;
CREATE UNIQUE INDEX decision_rollback_once ON decision (rollback_of) WHERE status IN ('waiting','queued','sending','applied');


CREATE OR REPLACE FUNCTION sync_config(p jsonb) RETURNS int LANGUAGE plpgsql AS $$
DECLARE id text; n int := 0; ov text;
  m text := coalesce(nullif(p->>'mode',''),'auto');
  tm float8 := coalesce(nullif(p->>'target_lead','')::float8, 0.69);
  tq float8 := coalesce(nullif(p->>'target_qual','')::float8, 2.78);
  ts float8 := coalesce(nullif(p->>'target_cac','')::float8, 100);
  mx float8 := coalesce(nullif(p->>'max_cac','')::float8, 200);
  cpm float8 := coalesce(nullif(p->>'base_cpm','')::float8, 1.5);
  ho int := coalesce(nullif(p->>'holdout_percent','')::int, 0);
BEGIN
  -- новая кампания подчиняется уже включённому рубильнику: make off и make shadow действуют и на неё
  SELECT min(override_mode) INTO ov FROM opt.campaign_cfg WHERE network='youtarget' AND managed HAVING count(*)=count(override_mode) AND count(DISTINCT override_mode)=1;
  FOR id IN SELECT DISTINCT trim(x) FROM unnest(string_to_array(coalesce(p->>'campaign_ids',''), ',')) x WHERE trim(x) <> '' LOOP
    IF id !~ '^[0-9]+$' THEN RAISE EXCEPTION 'YOUTARGET_CAMPAIGN_IDS: "%" не похоже на ID кампании', id; END IF;
    INSERT INTO opt.campaign_cfg AS c (campaign_id,mode,target_msg,target_qual,target_sale,max_cac,base_cpm,holdout_percent,initial_msg,initial_qual,initial_cpm,override_mode)
    VALUES (id,m,tm,tq,ts,mx,cpm,ho,tm,tq,cpm,ov)
    ON CONFLICT (campaign_id) DO UPDATE SET managed=true, mode=m, target_sale=ts, max_cac=mx, holdout_percent=ho,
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

-- #6: события и расход одного теста берутся из одних и тех же дней клика. quals и sales остаются для отчёта
CREATE OR REPLACE VIEW v_zone AS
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
         max(e.received_at)      FILTER (WHERE e.type='sale')      AS last_sale_at,
         -- те же дни клика, что у spend_quality и spend_matured
         count(DISTINCT e.subid) FILTER (WHERE e.type='qualified' AND k.clicked_at < c.quality_through + 1) AS quals_closed,
         count(DISTINCT e.subid) FILTER (WHERE e.type='sale' AND k.clicked_at < c.quality_through + 1 AND k.clicked_at < current_date - c.sale_lag_days) AS sales_matured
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
       st.since, st.kill_rule, coalesce(st.stats_from,'2000-01-01') stats_from,
       coalesce(e.quals_closed,0) quals_closed, coalesce(e.sales_matured,0) sales_matured
FROM z JOIN opt.campaign_cfg c USING (campaign_id)
LEFT JOIN e USING (campaign_id, zone_id) LEFT JOIN opt.zone_state st USING (campaign_id, zone_id);

CREATE OR REPLACE VIEW v_campaign_status AS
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
      AND (d.level='campaign' OR (d.attempts < 3 AND (c.breaker_until IS NULL OR c.breaker_until < now())))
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
    UPDATE opt.decision SET status=CASE WHEN attempts>=3 AND level='zone' THEN 'failed' ELSE 'queued' END, api_response=jsonb_build_object('codes',p_codes,'why',why) WHERE id=p_id;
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

CREATE OR REPLACE FUNCTION guard_campaign(p_campaign text, p_health jsonb) RETURNS text LANGUAGE plpgsql AS $$
DECLARE c opt.campaign_cfg; s opt.v_campaign_status; why text; act text; st text; bad_days int;
BEGIN
  SELECT * INTO STRICT c FROM opt.campaign_cfg WHERE campaign_id=p_campaign;
  SELECT * INTO STRICT s FROM opt.v_campaign_status WHERE campaign_id=p_campaign;
  IF NOT (p_health->>'fresh')::boolean THEN RETURN NULL; END IF;  -- по старым данным кампанию не трогаем
  IF c.paused_at IS NULL THEN
    SELECT count(DISTINCT day) INTO bad_days FROM opt.run WHERE campaign_id=p_campaign AND day >= current_date-1
      AND (health->>'funnel_alive')='false' AND (health->>'fresh')='true';
    why := CASE WHEN s.sale_status='stop' THEN 'cac_ceiling' WHEN NOT (p_health->>'ever_alive')::boolean THEN 'no_leads'
                WHEN s.lead_status='stop' THEN 'lead_ceiling' WHEN bad_days >= 2 THEN 'tracking_down' END;
    -- человек возобновил кампанию сам: неделю не спорим с ним о цене, но поломку трекинга всё равно ловим
    IF why IN ('cac_ceiling','lead_ceiling') AND EXISTS (SELECT 1 FROM opt.decision d WHERE d.campaign_id=p_campaign AND d.action='resume'
        AND d.rule='manual' AND d.status='applied' AND d.applied_at > now()-interval '7 days') THEN why := NULL; END IF;
    IF why IS NULL THEN RETURN NULL; END IF;
    act := 'pause';
  ELSIF c.paused_rule='cac_ceiling' AND s.sale_status<>'stop' AND EXISTS (
      SELECT 1 FROM opt.event e JOIN opt.click k USING (subid) WHERE k.campaign_id=p_campaign AND e.type='sale' AND e.received_at > c.paused_at) THEN
    act := 'resume'; why := 'late_sale';
  ELSE RETURN NULL; END IF;
  st := CASE opt.eff_mode(c) WHEN 'auto' THEN 'queued' WHEN 'shadow' THEN 'shadow' END;
  IF st IS NULL THEN RETURN NULL; END IF;
  INSERT INTO opt.decision(campaign_id,level,unit_id,action,rule,spend,events,status)
    VALUES (p_campaign,'campaign',p_campaign,act,why,s.spend,s.sales,st) ON CONFLICT DO NOTHING;
  PERFORM opt.notify('alert',act||':'||p_campaign||':'||current_date, format('Кампания %s: %s%s. %s Расход $%s, лидов %s, продаж %s.', p_campaign,
    CASE WHEN st='shadow' THEN '[shadow, только запись] ' ELSE '' END,
    CASE act WHEN 'pause' THEN 'останавливаю' ELSE 'возобновляю' END,
    CASE why WHEN 'cac_ceiling' THEN format('CAC с вероятностью 95%% выше потолка $%s.',c.max_cac)
             WHEN 'no_leads' THEN 'Заметный расход и ни одного лида: проверьте ссылку, бота и постбэк.'
             WHEN 'lead_ceiling' THEN 'Лид за 7 дней дороже потолка даже после чистки зон: менять прелендер, бота или гео.'
             WHEN 'tracking_down' THEN 'Лиды резко упали два дня подряд: похоже на поломку трекинга.'
             ELSE 'Пришли поздние продажи, CAC вернулся под потолок.' END,
    round(s.spend::numeric,2), s.leads, s.sales));
  RETURN act||':'||why;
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
  SELECT format(E'Кампания %s, %s%s\nВчера: $%s, лидов %s\nЗа 7 дней: $%s, лид $%s (цель $%s)\nВсего: $%s, квалификаций %s, продаж %s, CAC %s\nРешения: отключить %s, вернуть %s, перепроверить %s, ставка %s%s%s',
      p_campaign, to_char(current_date,'DD.MM'), CASE WHEN md='shadow' THEN ' [shadow]' ELSE '' END,
      h->>'spend_yesterday', h->>'msg_yesterday', round(s.spend_7d::numeric,2), coalesce(round(s.cost_per_lead_7d::numeric,2)::text,'—'), round(s.target_msg::numeric,2),
      round(s.spend::numeric,2), s.quals, s.sales, coalesce('$'||round(s.cac::numeric,0),'—'),
      count(*) FILTER (WHERE action='kill'), count(*) FILTER (WHERE action='restore'), count(*) FILTER (WHERE action='retest'), count(*) FILTER (WHERE action='weight'),
      CASE WHEN locked>0 THEN format(E'\nЗакреплено после ручных правок: %s',locked) ELSE '' END,
      CASE WHEN s.lead_status<>'ok' THEN E'\nЛид дороже цели: зоны чистятся, но проверьте прелендер и бота.' ELSE '' END)
    INTO txt FROM opt.decision WHERE run_id=r;
  PERFORM opt.notify('info','run:'||p_campaign||':'||current_date, txt);
  RETURN jsonb_build_object('status','done','run',r,'guard',g,'locked',locked);
END $$;

CREATE OR REPLACE FUNCTION run_all() RETURNS TABLE (campaign_id text, result jsonb) LANGUAGE plpgsql AS $$
DECLARE i text;
BEGIN
  FOR i IN SELECT x.campaign_id FROM opt.campaign_cfg x WHERE x.network='youtarget' AND opt.eff_mode(x)<>'off' ORDER BY 1 LOOP
    campaign_id := i;
    BEGIN result := opt.daily_run(i);
    EXCEPTION WHEN OTHERS THEN  -- сбой одной кампании не мешает остальным
      result := jsonb_build_object('status','error','error',SQLERRM);
      PERFORM opt.notify('alert','error:'||i||':'||current_date, format('Кампания %s: ошибка расчёта: %s',i,SQLERRM));
    END;
    RETURN NEXT;
  END LOOP;
END $$;

CREATE OR REPLACE FUNCTION watchdog() RETURNS void LANGUAGE plpgsql AS $$
DECLARE c record;
BEGIN
  FOR c IN SELECT x.*, (SELECT count(*) FROM opt.zone_net n WHERE n.campaign_id=x.campaign_id) AS net_zones FROM opt.campaign_cfg x
           WHERE network='youtarget' AND opt.eff_mode(x)<>'off' LOOP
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

-- #7: откат применённых решений расчёта. Возвращает, сколько откатов принято (в очереди или ждут чужой отправки).
-- Зоны, которые с тех пор закрепил человек, не трогаем: ручная правка новее.
CREATE OR REPLACE FUNCTION rollback_run(p_run bigint) RETURNS int LANGUAGE plpgsql AS $$
DECLARE d opt.decision; z opt.zone_state; busy boolean; n int := 0;
BEGIN
  PERFORM 1 FROM opt.campaign_cfg WHERE campaign_id=(SELECT campaign_id FROM opt.run WHERE id=p_run) FOR UPDATE;
  UPDATE opt.decision SET status='expired', api_response=jsonb_build_object('why','расчёт откачен') WHERE run_id=p_run AND status='queued';
  FOR d IN SELECT * FROM opt.decision WHERE run_id=p_run AND status='applied' AND level='zone' ORDER BY id LOOP
    SELECT * INTO z FROM opt.zone_state WHERE campaign_id=d.campaign_id AND zone_id=d.unit_id FOR UPDATE;
    CONTINUE WHEN z.locked AND z.lock_reason='manual';
    CONTINUE WHEN EXISTS (SELECT 1 FROM opt.decision x WHERE x.rollback_of=d.id AND x.status IN ('waiting','queued','sending','applied'));
    -- более новое, но ещё не отправленное решение по зоне уступает откату
    UPDATE opt.decision SET status='expired', api_response=jsonb_build_object('why','вытеснено откатом расчёта '||p_run)
      WHERE campaign_id=d.campaign_id AND level='zone' AND unit_id=d.unit_id AND status='queued' AND rule<>'rollback';
    busy := EXISTS (SELECT 1 FROM opt.decision x WHERE x.campaign_id=d.campaign_id AND x.level='zone' AND x.unit_id=d.unit_id AND x.status IN ('queued','sending'));
    INSERT INTO opt.decision(campaign_id,unit_id,action,rule,old_weight,new_weight,status,rollback_of)
    VALUES (d.campaign_id, d.unit_id, CASE d.action WHEN 'kill' THEN 'restore' WHEN 'weight' THEN 'weight' ELSE 'kill' END, 'rollback',
            coalesce(z.weight,d.new_weight), CASE d.action WHEN 'weight' THEN d.old_weight END, CASE WHEN busy THEN 'waiting' ELSE 'queued' END, d.id);
    UPDATE opt.zone_state SET locked=true, lock_reason='rollback' WHERE campaign_id=d.campaign_id AND zone_id=d.unit_id;
    n := n+1;
  END LOOP;
  RETURN n;
END $$;

-- Что стало с откатом расчёта: для пульта
CREATE FUNCTION rollback_status(p_run bigint) RETURNS TABLE (зона text, было text, откат text, состояние text) LANGUAGE sql STABLE AS $$
  SELECT d.unit_id, d.action||coalesce(' '||d.old_weight||' → '||d.new_weight,''), coalesce(x.action||coalesce(' '||x.new_weight,''),'—'),
    CASE x.status WHEN 'waiting' THEN 'ждёт исхода уже идущей отправки' WHEN 'queued' THEN CASE WHEN opt.eff_mode(c)='auto' THEN 'в очереди' ELSE 'в очереди, уйдёт в режиме auto' END
      WHEN 'sending' THEN 'отправляется' WHEN 'applied' THEN 'выполнен' WHEN 'failed' THEN 'не удался: '||coalesce(x.api_response->>'why','')
      WHEN 'expired' THEN 'отменён: '||coalesce(x.api_response->>'why','') ELSE CASE WHEN z.lock_reason='manual' THEN 'пропущен: зону закрепил человек' ELSE 'не заказан' END END
  FROM opt.decision d JOIN opt.campaign_cfg c USING (campaign_id) LEFT JOIN opt.zone_state z ON z.campaign_id=d.campaign_id AND z.zone_id=d.unit_id
  LEFT JOIN LATERAL (SELECT * FROM opt.decision x WHERE x.rollback_of=d.id ORDER BY x.id DESC LIMIT 1) x ON true
  WHERE d.run_id=p_run AND d.level='zone' AND d.status='applied' ORDER BY d.id
$$;

SET search_path = opt, public;

-- Выдаёт вызовы API для решений в очереди. Одна строка = один HTTP-запрос, порядок важен.
-- Пока запись в сеть не подтверждена чтением (canary), за раз уходит одно решение каждого вида.
CREATE FUNCTION claim_calls(p_limit int DEFAULT 100)
RETURNS TABLE (decision_id bigint, seq int, method text, path text, body jsonb, verify_path text) LANGUAGE plpgsql AS $$
BEGIN
  -- n8n упал посередине: PUT идемпотентны, повторяем
  UPDATE opt.decision SET status='queued' WHERE status='sending' AND claimed_at < now() - interval '15 minutes';
  RETURN QUERY
  WITH q AS (
    SELECT d.*, c.coeff_scale, c.canary_filter, c.canary_coeff,
           d.action IN ('kill','restore','retest') AS f, d.action IN ('weight','retest') AS w,
           row_number() OVER (PARTITION BY d.campaign_id, d.level, d.action IN ('kill','restore','retest') ORDER BY d.id) AS n,
           -- пробная запись этого вида уже в пути: ждём её подтверждения
           EXISTS (SELECT 1 FROM opt.decision x WHERE x.campaign_id=d.campaign_id AND x.level='zone' AND x.status='sending' AND x.action IN ('kill','restore','retest')) AS f_busy,
           EXISTS (SELECT 1 FROM opt.decision x WHERE x.campaign_id=d.campaign_id AND x.level='zone' AND x.status='sending' AND x.action IN ('weight','retest')) AS w_busy
    FROM opt.decision d JOIN opt.campaign_cfg c USING (campaign_id)
    WHERE d.status='queued' AND coalesce(c.override_mode,c.mode)='auto'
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

-- p_codes: HTTP-коды вызовов; p_verify: ответ контрольного чтения
CREATE FUNCTION finish_decision(p_id bigint, p_codes int[], p_verify jsonb) RETURNS text LANGUAGE plpgsql AS $$
DECLARE d opt.decision; c opt.campaign_cfg; item jsonb; ok boolean; verified boolean := false; why text;
BEGIN
  SELECT * INTO d FROM opt.decision WHERE id=p_id AND status='sending' FOR UPDATE;
  IF d.id IS NULL THEN RETURN 'not_sending'; END IF;
  SELECT * INTO STRICT c FROM opt.campaign_cfg WHERE campaign_id=d.campaign_id FOR UPDATE;
  ok := coalesce(array_length(p_codes,1),0) > 0 AND NOT EXISTS (SELECT 1 FROM unnest(p_codes) x WHERE x IS NULL OR x NOT BETWEEN 200 AND 299);
  IF NOT ok THEN why := 'HTTP '||coalesce(array_to_string(p_codes,',','нет ответа'),'нет ответа');
  ELSIF d.level='campaign' THEN
    verified := CASE d.action WHEN 'pause' THEN (p_verify->>'is_running')='false' ELSE true END;
    IF verified IS NOT TRUE THEN ok := false; why := 'кампания не остановилась'; END IF;
  ELSE
    SELECT x INTO item FROM jsonb_array_elements(CASE jsonb_typeof(p_verify->'items') WHEN 'array' THEN p_verify->'items' ELSE '[]' END) x WHERE x->>'zone_id'=d.unit_id;
    IF p_verify->'items' IS NULL THEN ok := false; why := 'контрольное чтение не удалось';
    ELSIF item IS NOT NULL THEN
      verified := (d.action NOT IN ('kill','restore','retest') OR (item->>'enabled')::boolean = (d.action<>'kill'))
              AND (d.action NOT IN ('weight','retest') OR abs((item->>'coeff')::float8/c.coeff_scale - d.new_weight) <= 0.0051);
      IF verified IS NOT TRUE THEN ok := false; why := format('в сети enabled=%s coeff=%s, ожидалось другое',item->>'enabled',item->>'coeff'); END IF;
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

-- 1.2.1. Решение проверяется ещё раз перед отправкой: issues #10, #11 и найденное рядом
SET search_path = opt, public;

-- Ставка, прочитанная в кабинете. base_cpm может от неё отличаться: при расхождении больше чем в 5 раз считаем по BASE_CPM и ждём человека
ALTER TABLE campaign_cfg ADD COLUMN net_cpm float8;

CREATE OR REPLACE FUNCTION load_campaign(p_campaign text, p jsonb) RETURNS void LANGUAGE plpgsql AS $$
DECLARE c opt.campaign_cfg; cost float8 := nullif(p->>'cost','')::float8;
BEGIN
  SELECT * INTO STRICT c FROM opt.campaign_cfg WHERE campaign_id=p_campaign;
  IF cost > 0 THEN UPDATE opt.campaign_cfg SET net_cpm=cost WHERE campaign_id=p_campaign; END IF;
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
  -- #10: ставка ждала отправки, а условия могли измениться. Проверяем их при каждой выдаче, в том числе при повторе после сбоя.
  -- Прошлая попытка дошла, а ответа мы не дождались: в кабинете уже новая ставка
  UPDATE opt.decision d SET status='applied', applied_at=d.claimed_at, api_response=coalesce(d.api_response,'{}')||'{"why":"ставка уже в кабинете"}'
    FROM opt.campaign_cfg c WHERE c.campaign_id=d.campaign_id AND d.action='bid' AND d.status='queued' AND d.attempts>0 AND abs(coalesce(c.net_cpm,c.base_cpm)/d.new_weight-1) <= 0.005;
  UPDATE opt.decision d SET status='expired', api_response=coalesce(d.api_response,'{}')||jsonb_build_object('why',x.why) FROM (
    SELECT b.id, CASE
      WHEN abs(coalesce(c.net_cpm,c.base_cpm)/b.old_weight-1) > 0.005 THEN format('ставка в кабинете уже %s, а не %s',coalesce(c.net_cpm,c.base_cpm),b.old_weight)
      WHEN b.new_weight <= b.old_weight THEN NULL  -- снижение безопасно при любых условиях
      WHEN c.max_cpm IS NULL THEN 'потолок MAX_CPM убран'
      WHEN b.new_weight > c.max_cpm THEN format('выше потолка MAX_CPM %s',c.max_cpm)
      WHEN coalesce(c.day_limit,0) <= 0 THEN 'дневного лимита в кабинете нет'
      WHEN opt.eff_mode(c) <> 'auto' THEN 'режим уже не auto'
      WHEN c.paused_at IS NOT NULL THEN 'кампания остановлена'
      WHEN b.created_at < current_date THEN 'решение вчерашнее' END AS why
    FROM opt.decision b JOIN opt.campaign_cfg c USING (campaign_id) WHERE b.action='bid' AND b.status='queued') x WHERE x.id=d.id AND x.why IS NOT NULL;
  -- FR-021: по кликам отключаем только зону без лидов. Лид пришёл, пока решение ждало, значит, его больше нет
  UPDATE opt.decision d SET status='expired', api_response=jsonb_build_object('why','пришёл лид')
    WHERE d.status='queued' AND d.action='kill' AND d.rule IN ('click_cost','no_visits') AND EXISTS (
      SELECT 1 FROM opt.click k JOIN opt.event e USING (subid) WHERE k.campaign_id=d.campaign_id AND k.zone_id=d.unit_id AND e.type IN ('message','qualified','sale') AND e.received_at >= d.created_at);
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
    verified := CASE WHEN p_verify->>'cost' ~ '^[0-9]+([.][0-9]+)?$' THEN abs((p_verify->>'cost')::float8/d.new_weight - 1) <= 0.005 END;  -- в долях: при CPM $0,1 полцента это целый шаг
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

  -- #10: в кабинете не наша и не прежняя ставка. Её сменил человек, пока мы писали: повтор затёр бы его решение
  IF NOT ok AND d.action='bid' AND p_verify->>'cost' ~ '^[0-9]+([.][0-9]+)?$' AND (p_verify->>'cost')::float8 > 0
     AND abs((p_verify->>'cost')::float8/d.new_weight - 1) > 0.005 AND abs((p_verify->>'cost')::float8/d.old_weight - 1) > 0.005 THEN
    why := format('ставку сменил человек: в кабинете %s',p_verify->>'cost');
    UPDATE opt.decision SET status='expired', api_response=jsonb_build_object('codes',p_codes,'why',why) WHERE id=p_id;
    PERFORM opt.load_campaign(d.campaign_id, jsonb_build_object('cost',p_verify->>'cost'));
    RETURN 'expired: '||why;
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
  IF d.action='bid' THEN UPDATE opt.campaign_cfg SET base_cpm=d.new_weight, net_cpm=d.new_weight, bid_since=current_date WHERE campaign_id=d.campaign_id; END IF;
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

CREATE OR REPLACE FUNCTION pace_guard(p_campaign text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE c opt.campaign_cfg; x record; d date; sp float8; upto timestamptz; st text; act text; r text; h float8; base float8; days int; probe boolean;
BEGIN
  SELECT * INTO STRICT c FROM opt.campaign_cfg WHERE campaign_id=p_campaign FOR UPDATE;
  -- #11: least() пропускает NULL, поэтому незагруженный источник проверяем отдельно. Пару не отмечаем: догрузится, проверим
  IF opt.eff_mode(c)='off' OR c.spend_loaded_at IS NULL OR c.events_loaded_at IS NULL OR least(c.spend_loaded_at,c.events_loaded_at) < now()-interval '2 hours' OR c.pace_checked_at >= c.spend_loaded_at THEN RETURN NULL; END IF;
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

CREATE OR REPLACE FUNCTION ramp(p_campaign text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE c opt.campaign_cfg; s opt.v_campaign_status; lb opt.decision; st text; n_days int; sp float8; fill float8; wr float8; new float8; why text; r text;
  la bigint; sa float8; ia float8; ib float8; dear boolean;
BEGIN
  UPDATE opt.decision SET status='expired' WHERE campaign_id=p_campaign AND action='bid' AND status='queued';
  SELECT * INTO STRICT c FROM opt.campaign_cfg WHERE campaign_id=p_campaign FOR UPDATE;
  IF c.max_cpm IS NULL OR c.paused_at IS NOT NULL OR opt.eff_mode(c)='off' OR abs(c.net_cpm/c.base_cpm-1) > 0.005 THEN RETURN NULL; END IF;  -- шаг от ставки, которой нет в кабинете, был бы скачком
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
    new := trunc(least(c.base_cpm*(1+c.ramp_step), c.max_cpm, c.base_cpm*c.target_msg/s.cost_per_lead_7d)::numeric,3);  -- вниз: округление вверх превысило бы потолок
    IF new < c.base_cpm*1.05 THEN RETURN NULL; END IF;
    r := 'ramp'; why := format('тратим %s%% дневного лимита, лид $%s при цели $%s',round((fill*100)::numeric),round(s.cost_per_lead_7d::numeric,2),round(c.target_msg::numeric,2));
  END IF;
  INSERT INTO opt.decision(campaign_id,level,unit_id,action,rule,spend,events,old_weight,new_weight,status) VALUES (p_campaign,'campaign','bid','bid',r,s.spend_7d,s.leads_7d,c.base_cpm,new,st) ON CONFLICT DO NOTHING;
  IF r='ramp_back' THEN UPDATE opt.campaign_cfg SET ramp_hold=current_date+14 WHERE campaign_id=p_campaign; END IF;
  RETURN format('%sставка кампании $%s → $%s: %s', CASE WHEN st='shadow' THEN '[shadow] ' ELSE '' END, round(c.base_cpm::numeric,3), round(new::numeric,3), why);
END $$;

-- Владелец снизил MAX_CPM ниже ставки, которую поднял автопилот. Это приказ, а не вывод из данных: не ждём ни утра, ни здоровых данных.
-- Ставку, поставленную человеком, не трогаем
CREATE FUNCTION enforce_cap(p_campaign text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE c opt.campaign_cfg; lb opt.decision;
BEGIN
  SELECT * INTO STRICT c FROM opt.campaign_cfg WHERE campaign_id=p_campaign FOR UPDATE;
  IF opt.eff_mode(c)<>'auto' OR c.max_cpm IS NULL OR c.base_cpm <= c.max_cpm*1.005 OR abs(c.net_cpm/c.base_cpm-1) > 0.005 THEN RETURN; END IF;
  SELECT * INTO lb FROM opt.decision WHERE campaign_id=p_campaign AND action='bid' AND status='applied' ORDER BY applied_at DESC, id DESC LIMIT 1;
  IF lb.id IS NULL OR abs(lb.new_weight/c.base_cpm-1) > 0.005
     OR EXISTS (SELECT 1 FROM opt.decision WHERE campaign_id=p_campaign AND rule='cap' AND new_weight=c.max_cpm AND created_at >= current_date) THEN RETURN; END IF;
  UPDATE opt.decision SET status='expired', api_response='{"why":"потолок MAX_CPM снижен"}' WHERE campaign_id=p_campaign AND action='bid' AND status='queued';
  INSERT INTO opt.decision(campaign_id,level,unit_id,action,rule,old_weight,new_weight) VALUES (p_campaign,'campaign','bid','bid','cap',c.base_cpm,c.max_cpm) ON CONFLICT DO NOTHING;
  IF FOUND THEN PERFORM opt.notify('info','cap:'||p_campaign||':'||c.max_cpm||':'||current_date, format('Кампания %s: потолок MAX_CPM теперь $%s, опускаю ставку с $%s.',p_campaign,c.max_cpm,c.base_cpm)); END IF;
END $$;

CREATE OR REPLACE FUNCTION watchdog() RETURNS void LANGUAGE plpgsql AS $$
DECLARE c record;
BEGIN
  FOR c IN SELECT x.*, (SELECT count(*) FROM opt.zone_net n WHERE n.campaign_id=x.campaign_id) AS net_zones FROM opt.campaign_cfg x
           WHERE network='youtarget' AND opt.eff_mode(x)<>'off' LOOP
    PERFORM opt.enforce_cap(c.campaign_id);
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

-- CREATE OR REPLACE сбрасывает настройки функций: возвращаем защиту от вложенных циклов из 010
DO $$ DECLARE f text; BEGIN
  FOR f IN SELECT p.oid::regprocedure FROM pg_proc p WHERE p.pronamespace='opt'::regnamespace AND (p.prosrc ~ 'v_zone' OR p.proname IN ('daily_run','run_all','ramp','pace_test','pace_guard','usual_leads','watchdog')) LOOP
    EXECUTE 'ALTER FUNCTION '||f||' SET enable_nestloop = off'; EXECUTE 'ALTER FUNCTION '||f||' SET jit = off';
  END LOOP;
END $$;

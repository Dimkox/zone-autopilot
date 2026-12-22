SET search_path = opt, public;

-- Цели пересчитываются сами: раз в неделю, шаг не больше 30%, границы 0.5-2 от заданных в .env
CREATE FUNCTION calibrate(p_campaign text) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE c opt.campaign_cfg; leads bigint; quals bigint; quals_m bigint; sales bigint; q float8; m float8;
BEGIN
  SELECT * INTO STRICT c FROM opt.campaign_cfg WHERE campaign_id=p_campaign FOR UPDATE;
  IF c.quality_through IS NULL OR c.last_calibration > current_date-7 THEN RETURN false; END IF;
  SELECT count(DISTINCT e.subid) FILTER (WHERE e.type='message'), count(DISTINCT e.subid) FILTER (WHERE e.type='qualified'),
         count(DISTINCT e.subid) FILTER (WHERE e.type='qualified' AND k.clicked_at < current_date - c.sale_lag_days),
         count(DISTINCT e.subid) FILTER (WHERE e.type='sale' AND k.clicked_at < current_date - c.sale_lag_days)
    INTO leads, quals, quals_m, sales
  FROM opt.click k JOIN opt.event e USING (subid)
  WHERE k.campaign_id=p_campaign AND k.clicked_at >= current_date-c.lookback_days AND k.clicked_at < c.quality_through+1;
  IF quals < 20 THEN RETURN false; END IF;
  -- цена квалификации меняется только при 5+ продажах; прежнее знание (1 продажа на target_sale/initial_qual) сглаживает оценку
  q := CASE WHEN sales >= 5 THEN c.target_sale*(sales+1)/(quals_m + c.target_sale/c.initial_qual) ELSE c.target_qual END;
  q := least(c.initial_qual*2, greatest(c.initial_qual*0.5, least(c.target_qual*1.3, greatest(c.target_qual*0.7, q))));
  m := q * quals/greatest(leads,1);
  m := least(c.initial_msg*2, greatest(c.initial_msg*0.5, least(c.target_msg*1.3, greatest(c.target_msg*0.7, m))));
  UPDATE opt.campaign_cfg SET last_calibration=current_date, target_qual=q, target_msg=m WHERE campaign_id=p_campaign;
  IF abs(q/c.target_qual-1) < 0.02 AND abs(m/c.target_msg-1) < 0.02 THEN RETURN false; END IF;
  INSERT INTO opt.target_log(campaign_id,old_msg,new_msg,old_qual,new_qual,basis)
  VALUES (p_campaign,c.target_msg,m,c.target_qual,q,jsonb_build_object('leads',leads,'quals',quals,'sales',sales));
  PERFORM opt.notify('info','calib:'||p_campaign||':'||current_date, format('Кампания %s: цели пересчитаны. Лид $%s → $%s, квалификация $%s → $%s (лидов %s, квалификаций %s, продаж %s).',
    p_campaign, round(c.target_msg::numeric,2), round(m::numeric,2), round(c.target_qual::numeric,2), round(q::numeric,2), leads, quals, sales));
  RETURN true;
END $$;

-- Остановка и возобновление кампании целиком
CREATE FUNCTION guard_campaign(p_campaign text, p_health jsonb) RETURNS text LANGUAGE plpgsql AS $$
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
  st := CASE coalesce(c.override_mode,c.mode) WHEN 'auto' THEN 'queued' WHEN 'shadow' THEN 'shadow' END;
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

-- Один полный цикл в сутки. Вызывается каждый час: если данные ещё не готовы, попробует позже.
CREATE FUNCTION daily_run(p_campaign text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c opt.campaign_cfg; r bigint; h jsonb; locked int; g text; s opt.v_campaign_status; md text; txt text;
BEGIN
  SELECT * INTO STRICT c FROM opt.campaign_cfg WHERE campaign_id=p_campaign FOR UPDATE;
  md := coalesce(c.override_mode,c.mode);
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

CREATE FUNCTION run_all() RETURNS TABLE (campaign_id text, result jsonb) LANGUAGE plpgsql AS $$
DECLARE i text;
BEGIN
  FOR i IN SELECT x.campaign_id FROM opt.campaign_cfg x WHERE x.network='youtarget' AND coalesce(x.override_mode,x.mode)<>'off' ORDER BY 1 LOOP
    campaign_id := i;
    BEGIN result := opt.daily_run(i);
    EXCEPTION WHEN OTHERS THEN  -- сбой одной кампании не мешает остальным
      result := jsonb_build_object('status','error','error',SQLERRM);
      PERFORM opt.notify('alert','error:'||i||':'||current_date, format('Кампания %s: ошибка расчёта: %s',i,SQLERRM));
    END;
    RETURN NEXT;
  END LOOP;
END $$;

-- Самоконтроль: всё, что молча сломается, должно дойти до чата
CREATE FUNCTION watchdog() RETURNS void LANGUAGE plpgsql AS $$
DECLARE c record;
BEGIN
  FOR c IN SELECT x.*, (SELECT count(*) FROM opt.zone_net n WHERE n.campaign_id=x.campaign_id) AS net_zones FROM opt.campaign_cfg x
           WHERE network='youtarget' AND coalesce(override_mode,mode)<>'off' LOOP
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

-- Рубильник: важнее .env. NULL возвращает управление .env
CREATE FUNCTION set_override(p_mode text) RETURNS int LANGUAGE plpgsql AS $$
DECLARE n int;
BEGIN
  UPDATE opt.campaign_cfg SET override_mode=nullif(p_mode,'env'), updated_at=now() WHERE network='youtarget';
  GET DIAGNOSTICS n = ROW_COUNT; RETURN n;
END $$;

-- Откат всех применённых решений одного расчёта; затронутые зоны закрепляются
CREATE FUNCTION rollback_run(p_run bigint) RETURNS int LANGUAGE plpgsql AS $$
DECLARE n int;
BEGIN
  INSERT INTO opt.decision(run_id,campaign_id,unit_id,action,rule,old_weight,new_weight)
  SELECT NULL,d.campaign_id,d.unit_id, CASE d.action WHEN 'kill' THEN 'restore' WHEN 'weight' THEN 'weight' ELSE 'kill' END, 'rollback', d.new_weight,
         CASE d.action WHEN 'weight' THEN d.old_weight END
  FROM opt.decision d WHERE d.run_id=p_run AND d.status='applied' AND d.level='zone' ON CONFLICT DO NOTHING;
  GET DIAGNOSTICS n = ROW_COUNT;
  UPDATE opt.zone_state s SET locked=true, lock_reason='rollback' FROM opt.decision d WHERE d.run_id=p_run AND d.status='applied' AND d.level='zone' AND s.campaign_id=d.campaign_id AND s.zone_id=d.unit_id;
  UPDATE opt.decision SET status='expired' WHERE run_id=p_run AND status='queued';
  RETURN n;
END $$;

-- Возобновить кампанию вручную после остановки автопилотом
CREATE FUNCTION request_resume(p_campaign text) RETURNS void LANGUAGE sql AS $$
  INSERT INTO opt.decision(campaign_id,level,unit_id,action,rule) VALUES (p_campaign,'campaign',p_campaign,'resume','manual') ON CONFLICT DO NOTHING
$$;

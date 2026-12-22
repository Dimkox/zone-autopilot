SET search_path = opt, public;

CREATE FUNCTION notify(p_level text, p_key text, p_body text) RETURNS void LANGUAGE sql AS $$
  INSERT INTO opt.outbox(level,dedupe_key,body) VALUES (p_level,p_key,p_body) ON CONFLICT (dedupe_key) DO NOTHING
$$;

-- Настройки из .env. Состояние автопилота не трогает; смена целей сбрасывает точку отсчёта калибровки.
CREATE FUNCTION sync_config(p jsonb) RETURNS int LANGUAGE plpgsql AS $$
DECLARE id text; n int := 0;
  m text := coalesce(nullif(p->>'mode',''),'auto');
  tm float8 := coalesce(nullif(p->>'target_lead','')::float8, 0.69);
  tq float8 := coalesce(nullif(p->>'target_qual','')::float8, 2.78);
  ts float8 := coalesce(nullif(p->>'target_cac','')::float8, 100);
  mx float8 := coalesce(nullif(p->>'max_cac','')::float8, 200);
  cpm float8 := coalesce(nullif(p->>'base_cpm','')::float8, 1.5);
  ho int := coalesce(nullif(p->>'holdout_percent','')::int, 0);
BEGIN
  FOR id IN SELECT DISTINCT trim(x) FROM unnest(string_to_array(coalesce(p->>'campaign_ids',''), ',')) x WHERE trim(x) <> '' LOOP
    IF id !~ '^[0-9]+$' THEN RAISE EXCEPTION 'YOUTARGET_CAMPAIGN_IDS: "%" не похоже на ID кампании', id; END IF;
    INSERT INTO opt.campaign_cfg AS c (campaign_id,mode,target_msg,target_qual,target_sale,max_cac,base_cpm,holdout_percent,initial_msg,initial_qual)
    VALUES (id,m,tm,tq,ts,mx,cpm,ho,tm,tq)
    ON CONFLICT (campaign_id) DO UPDATE SET mode=m, target_sale=ts, max_cac=mx, holdout_percent=ho,
      target_msg  = CASE WHEN c.initial_msg  IS DISTINCT FROM tm THEN tm ELSE c.target_msg END,
      target_qual = CASE WHEN c.initial_qual IS DISTINCT FROM tq THEN tq ELSE c.target_qual END,
      initial_msg=tm, initial_qual=tq, updated_at=now();
    n := n+1;
  END LOOP;
  IF n = 0 THEN RAISE EXCEPTION 'YOUTARGET_CAMPAIGN_IDS пуст: автопилоту нечем управлять'; END IF;
  -- кампании, убранные из .env, выключаются
  UPDATE opt.campaign_cfg SET mode='off', updated_at=now() WHERE network='youtarget' AND mode<>'off'
    AND NOT campaign_id = ANY (SELECT trim(x) FROM unnest(string_to_array(p->>'campaign_ids', ',')) x);
  RETURN n;
END $$;

-- Одна строка журнала конверсий Keitaro. Повторный вызов безопасен.
CREATE FUNCTION ingest(p_subid text, p_campaign text, p_zone text, p_clicked_at timestamptz,
                       p_status text, p_conv_id text, p_at timestamptz, p_amount numeric DEFAULT NULL)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE t text; camp text; z text; only_one text;
BEGIN
  SELECT type INTO t FROM opt.status_map WHERE status = lower(trim(p_status));
  IF NOT FOUND THEN
    INSERT INTO opt.unknown_status(status) VALUES (coalesce(lower(trim(p_status)),'<пусто>'))
      ON CONFLICT (status) DO UPDATE SET seen=unknown_status.seen+1, last_seen=now();
    RETURN 'unknown_status';
  END IF;
  IF t IS NULL THEN RETURN 'ignored'; END IF;
  IF coalesce(trim(p_subid),'')='' THEN RETURN 'no_subid'; END IF;
  z := replace(replace(coalesce(trim(p_zone),''),'%3A',':'),'%3a',':');
  SELECT campaign_id INTO camp FROM opt.campaign_cfg WHERE campaign_id=trim(p_campaign);
  -- ID кампании не передан, но зона в формате YouTarget и кампания одна: привязка однозначна
  IF camp IS NULL AND coalesce(trim(p_campaign),'')='' AND z ~ '^[0-9]+:' THEN
    SELECT CASE WHEN count(*)=1 THEN min(campaign_id) END INTO only_one FROM opt.campaign_cfg WHERE network='youtarget' AND mode<>'off';
    camp := only_one;
  END IF;
  INSERT INTO opt.click(subid,campaign_id,zone_id,clicked_at)
  VALUES (trim(p_subid), coalesce(camp,'other'), z, coalesce(p_clicked_at,p_at,now())) ON CONFLICT DO NOTHING;

  IF t IN ('qualified','unqualified') THEN
    INSERT INTO opt.qual_log VALUES (coalesce(nullif(p_conv_id,''), trim(p_subid)||':qual'), trim(p_subid), t='qualified', coalesce(p_at,now()))
    ON CONFLICT (conv_id) DO UPDATE SET ok=excluded.ok, at=excluded.at;
    IF (SELECT ok FROM opt.qual_log WHERE subid=trim(p_subid) ORDER BY at DESC, ok LIMIT 1) THEN t := 'qualified';
    ELSE  -- откат; купивший лид остаётся квалифицированным
      DELETE FROM opt.event e WHERE e.subid=trim(p_subid) AND e.type='qualified'
        AND NOT EXISTS (SELECT 1 FROM opt.event s WHERE s.subid=e.subid AND s.type='sale');
      t := 'message';
    END IF;
  END IF;
  INSERT INTO opt.event(subid,type,ext_id,happened_at,amount)
  SELECT trim(p_subid), x, CASE WHEN x='sale' THEN coalesce(p_conv_id,'') ELSE '' END, coalesce(p_at,now()), CASE WHEN x='sale' THEN p_amount END
  FROM unnest(CASE t WHEN 'sale' THEN ARRAY['message','qualified','sale'] WHEN 'qualified' THEN ARRAY['message','qualified'] ELSE ARRAY[t] END) x
  ON CONFLICT DO NOTHING;
  RETURN 'ok';
END $$;

-- Ответ Keitaro целиком: {"rows":[...]} или просто массив. Имена параметров зоны и кампании приходят из .env.
CREATE FUNCTION ingest_batch(p jsonb, p_zone_col text, p_campaign_col text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE rows jsonb; res jsonb;
BEGIN
  rows := CASE jsonb_typeof(p) WHEN 'array' THEN p ELSE p->'rows' END;
  IF jsonb_typeof(rows) IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'Keitaro: неожиданный ответ %', left(p::text,300); END IF;
  SELECT coalesce(jsonb_object_agg(r,n),'{}') INTO res FROM (
    SELECT r, count(*) n FROM (
      SELECT opt.ingest(x->>'sub_id', x->>p_campaign_col, x->>p_zone_col, nullif(x->>'click_datetime','')::timestamptz,
        x->>'status', x->>'conversion_id', nullif(x->>'postback_datetime','')::timestamptz, nullif(x->>'revenue','')::numeric) r
      FROM jsonb_array_elements(rows) x) q GROUP BY r) g;
  RETURN res;
END $$;

-- Страница GET /selective_coeffs за один день
CREATE FUNCTION load_spend(p_campaign text, p_day date, p jsonb) RETURNS int LANGUAGE plpgsql AS $$
DECLARE n int; m float8;
BEGIN
  IF jsonb_typeof(p->'items') IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'YouTarget: неожиданный ответ %', left(p::text,300); END IF;
  INSERT INTO opt.zone_spend(campaign_id,zone_id,stat_date,impressions,spend)
  SELECT p_campaign, x->>'zone_id', p_day, greatest((x->>'imps')::bigint,0), greatest((x->>'advspent')::numeric,0)
  FROM jsonb_array_elements(p->'items') x WHERE coalesce(x->>'zone_id','')<>''
  ON CONFLICT (campaign_id,zone_id,stat_date) DO UPDATE SET impressions=excluded.impressions, spend=excluded.spend, loaded_at=now();
  GET DIAGNOSTICS n = ROW_COUNT;
  INSERT INTO opt.zone_net(campaign_id,zone_id,enabled,coeff_raw,bid_mode)
  SELECT p_campaign, x->>'zone_id', (x->>'enabled')::boolean, (x->>'coeff')::float8, coalesce(x->>'mode','percent')
  FROM jsonb_array_elements(p->'items') x WHERE coalesce(x->>'zone_id','')<>''
  ON CONFLICT (campaign_id,zone_id) DO UPDATE SET enabled=excluded.enabled, coeff_raw=excluded.coeff_raw, bid_mode=excluded.bid_mode, seen_at=now();
  UPDATE opt.campaign_cfg SET net_editable=(p->>'is_editable')::boolean, net_lock_reason=p->>'lock_reason' WHERE campaign_id=p_campaign;
  -- у нетронутых зон стоит 100% ставки: самое частое значение и есть единица измерения
  SELECT coeff_raw INTO m FROM opt.zone_net WHERE campaign_id=p_campaign AND bid_mode='percent' AND coeff_raw IS NOT NULL
    GROUP BY 1 ORDER BY count(*) DESC, abs(coeff_raw-1) LIMIT 1;
  UPDATE opt.campaign_cfg SET coeff_scale=m WHERE campaign_id=p_campaign AND coeff_scale IS NULL AND m IN (1,100);
  RETURN n;
END $$;

-- Карточка кампании: ставка, модель оплаты, оптимизация
CREATE FUNCTION load_campaign(p_campaign text, p jsonb) RETURNS void LANGUAGE plpgsql AS $$
DECLARE c opt.campaign_cfg; cost float8 := nullif(p->>'cost','')::float8;
BEGIN
  SELECT * INTO STRICT c FROM opt.campaign_cfg WHERE campaign_id=p_campaign;
  IF cost > 0 AND cost/c.base_cpm BETWEEN 0.2 AND 5 THEN UPDATE opt.campaign_cfg SET base_cpm=cost WHERE campaign_id=p_campaign;
  ELSIF cost > 0 THEN PERFORM opt.notify('warn','cost:'||p_campaign||':'||cost,
    format('Кампания %s: ставка в кабинете %s сильно отличается от BASE_CPM %s. Проверьте валюту; пока считаю по BASE_CPM.',p_campaign,cost,c.base_cpm)); END IF;
  -- автопилот остановил, а кампания работает: её запустил человек, неделю не спорим
  IF (p->>'is_running')::boolean AND c.paused_at < now()-interval '1 hour'
     AND NOT EXISTS (SELECT 1 FROM opt.decision WHERE campaign_id=p_campaign AND level='campaign' AND status IN ('queued','sending')) THEN
    UPDATE opt.campaign_cfg SET paused_at=NULL, paused_rule=NULL WHERE campaign_id=p_campaign;
    INSERT INTO opt.decision(campaign_id,level,unit_id,action,rule,status,applied_at) VALUES (p_campaign,'campaign',p_campaign,'resume','manual','applied',now());
    PERFORM opt.notify('info','manualstart:'||p_campaign||':'||current_date, format('Кампания %s запущена вручную. Неделю не останавливаю её из-за цены, зоны чищу как обычно.',p_campaign));
  END IF;
  IF p->>'optimization_type' IS NOT NULL THEN PERFORM opt.notify('alert','optim:'||p_campaign||':'||current_date,
    format('Кампания %s: включена оптимизация YouTarget (%s). Она блокирует коэффициенты, выключите её.',p_campaign,p->>'optimization_type')); END IF;
END $$;

CREATE FUNCTION set_quality_through(p_campaign text, p_date date) RETURNS date LANGUAGE sql AS $$
  UPDATE opt.campaign_cfg SET quality_through = CASE WHEN p_date IS NULL THEN quality_through ELSE greatest(quality_through, least(p_date, current_date-1)) END
  WHERE campaign_id=p_campaign RETURNING quality_through
$$;
-- Оператор размечает лидов 09:00-20:00 МСК, выгрузка на следующий день: данные дня X закрывают дни до X-2.
CREATE FUNCTION auto_quality_through(p_campaign text) RETURNS date LANGUAGE sql AS $$
  SELECT opt.set_quality_through(p_campaign, (
    SELECT max(t)::date - 2 FROM (
      SELECT e.received_at t FROM opt.event e JOIN opt.click k USING (subid) WHERE k.campaign_id=p_campaign AND e.type IN ('qualified','sale')) q))
$$;

-- Вызывается только после полной загрузки без ошибок
CREATE FUNCTION mark_events_loaded() RETURNS void LANGUAGE sql AS $$
  UPDATE opt.campaign_cfg SET events_loaded_at=now() WHERE network='youtarget';
  SELECT opt.auto_quality_through(campaign_id) FROM opt.campaign_cfg WHERE network='youtarget';
$$;
CREATE FUNCTION mark_spend_loaded(p_campaign text) RETURNS void LANGUAGE sql AS $$
  UPDATE opt.campaign_cfg SET spend_loaded_at=now() WHERE campaign_id=p_campaign
$$;

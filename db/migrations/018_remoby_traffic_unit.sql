-- 018: Remoby. Решение пользователя: зона = TrafficUnitID (token_1 = {{.TrafficUnitID}} в источнике Binom Remoby_9).
-- Исключение и своя цена в Remoby задаются на traffic_unit_id (PATCH /v1/campaigns/{id}/traffic_units), поэтому зона совпадает с единицей управления.
-- Исключение через API отменить нельзя: каждое выполненное исключение пишется в opt.rm_exclusion, повторно traffic unit не исключается.
-- Запись в Remoby только в режиме auto. В shadow решения пишутся со статусом shadow и никуда не отправляются.
SET search_path = opt, public;

-- Старые строки Remoby были по placement_id. Их больше не с чем связать: удаляем, сбор загрузит заново по traffic_unit_id.
DELETE FROM opt.zone_spend s USING opt.campaign_cfg c WHERE c.campaign_id=s.campaign_id AND c.network='remoby';
DELETE FROM opt.zone_net s USING opt.campaign_cfg c WHERE c.campaign_id=s.campaign_id AND c.network='remoby';
DELETE FROM opt.zone_visit s USING opt.campaign_cfg c WHERE c.campaign_id=s.campaign_id AND c.network='remoby';
DELETE FROM opt.campaign_spend s USING opt.campaign_cfg c WHERE c.campaign_id=s.campaign_id AND c.network='remoby';
UPDATE opt.campaign_cfg SET spend_loaded_at=NULL WHERE network='remoby';

CREATE OR REPLACE FUNCTION load_rm_spend(p_campaign text, p_day date, p jsonb) RETURNS int LANGUAGE plpgsql AS $$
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

  IF jsonb_typeof(p) = 'object' AND coalesce((p->>'truncated')::boolean, false) THEN
    PERFORM opt.notify('warn','rmtrunc:'||p_campaign||':'||p_day,
      format('Кампания %s: статистика Remoby за %s обрезана (truncated). День не перезаписан.', p_campaign, p_day));
    RETURN 0;
  END IF;

  DELETE FROM opt.zone_spend WHERE campaign_id=p_campaign AND stat_date=p_day;
  INSERT INTO opt.zone_spend(campaign_id, zone_id, stat_date, impressions, spend)
  SELECT p_campaign, z, p_day, sum(imp)::bigint, sum(sp)
  FROM (
    SELECT CASE WHEN trim(coalesce(x->>'traffic_unit_id','')) IN ('', '0') THEN '' ELSE trim(x->>'traffic_unit_id') END AS z,
           greatest(coalesce(opt.rm_num(x->>'impressions'), 0), 0) AS imp,
           greatest(coalesce(opt.rm_num(x->>'cost'), 0), 0) AS sp
    FROM jsonb_array_elements(rows) x
  ) q
  GROUP BY z;
  GET DIAGNOSTICS n = ROW_COUNT;

  INSERT INTO opt.campaign_spend(campaign_id, stat_date, spend)
  SELECT p_campaign, p_day, coalesce(sum(spend),0) FROM opt.zone_spend WHERE campaign_id=p_campaign AND stat_date=p_day
  ON CONFLICT (campaign_id, stat_date) DO UPDATE SET spend = excluded.spend, loaded_at = now();

  -- traffic unit исключён в Remoby или уже записан в журнал исключений
  INSERT INTO opt.zone_net(campaign_id, zone_id, enabled, coeff_raw, bid_mode)
  SELECT p_campaign, z, NOT (z = ANY (excl) OR EXISTS (SELECT 1 FROM opt.rm_exclusion e WHERE e.campaign_id=p_campaign AND e.traffic_unit_id=z)), 1, 'percent'
  FROM (
    SELECT DISTINCT CASE WHEN trim(coalesce(x->>'traffic_unit_id','')) IN ('', '0') THEN '' ELSE trim(x->>'traffic_unit_id') END AS z
    FROM jsonb_array_elements(rows) x
  ) q WHERE z <> ''
  ON CONFLICT (campaign_id, zone_id) DO UPDATE SET enabled=excluded.enabled, coeff_raw=1, bid_mode='percent', seen_at=now();

  SELECT sum(spend) FILTER (WHERE zone_id=''), sum(spend) INTO blank, whole
  FROM opt.zone_spend WHERE campaign_id=p_campaign AND stat_date >= current_date-7;
  IF blank > 0 THEN
    INSERT INTO opt.zone_state(campaign_id,zone_id,locked,lock_reason) VALUES (p_campaign,'',true,'no_source') ON CONFLICT DO NOTHING;
    IF whole >= 5 AND blank >= 0.3*whole THEN
      PERFORM opt.notify('warn','nosource:'||p_campaign||':'||to_char(current_date,'IYYY-IW'),
        format('Кампания %s: %s%% расхода за неделю идёт без traffic_unit_id. Такие показы отключить нельзя, на них автопилот не влияет.',p_campaign,round((100*blank/whole)::numeric)));
    END IF;
  END IF;
  RETURN n;
END $$;

-- Журнал выполненных исключений. Строка появляется до отправки (status=sending) и закрывается после ответа.
CREATE TABLE opt.rm_exclusion (
  campaign_id text NOT NULL,
  traffic_unit_id text NOT NULL,
  decision_id bigint,
  status text NOT NULL CHECK (status IN ('sending','excluded','failed')),
  response jsonb,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (campaign_id, traffic_unit_id)
);

-- Уже исключён ли traffic unit: по журналу или по последнему чтению Remoby
CREATE FUNCTION rm_already_excluded(p_campaign text, p_unit text) RETURNS boolean LANGUAGE sql STABLE AS $$
  SELECT EXISTS (SELECT 1 FROM opt.rm_exclusion e WHERE e.campaign_id=p_campaign AND e.traffic_unit_id=p_unit AND e.status IN ('sending','excluded'))
      OR EXISTS (SELECT 1 FROM opt.zone_net z WHERE z.campaign_id=p_campaign AND z.zone_id=p_unit AND NOT z.enabled)
$$;

-- Очередь записи в Remoby. Только режим auto. Возвращает по одному вызову на решение.
CREATE FUNCTION rm_claim(p_limit int DEFAULT 40)
RETURNS TABLE (decision_id bigint, campaign_id text, net_id text, action text, unit_id text, method text, path text, body jsonb, verify_path text)
LANGUAGE plpgsql AS $$
DECLARE d record;
BEGIN
  -- прошлая отправка не завершилась: повторить исключение безопасно, Remoby принимает повтор
  UPDATE opt.decision AS x SET status='queued' FROM opt.campaign_cfg c
   WHERE c.campaign_id=x.campaign_id AND c.network='remoby' AND x.status='sending' AND x.claimed_at < now() - interval '15 minutes';
  UPDATE opt.rm_exclusion AS e SET status='failed', updated_at=now()
   WHERE e.status='sending' AND e.updated_at < now() - interval '15 minutes'
     AND NOT EXISTS (SELECT 1 FROM opt.decision x WHERE x.id=e.decision_id AND x.status IN ('sending','applied'));

  UPDATE opt.decision AS x SET status='expired', api_response=jsonb_build_object('why','кампания убрана из .env')
    FROM opt.campaign_cfg c WHERE c.campaign_id=x.campaign_id AND c.network='remoby' AND NOT c.managed AND x.status IN ('queued','waiting');
  UPDATE opt.decision AS x SET status='expired', api_response=jsonb_build_object('why','режим уже не auto')
    FROM opt.campaign_cfg c WHERE c.campaign_id=x.campaign_id AND c.network='remoby' AND opt.eff_mode(c)<>'auto' AND x.status='queued';
  UPDATE opt.decision AS x SET status='expired', api_response=jsonb_build_object('why','кампанию ведёт менеджер Remoby, API её не меняет')
    FROM opt.campaign_cfg c WHERE c.campaign_id=x.campaign_id AND c.network='remoby' AND c.net_editable IS FALSE AND x.status='queued';

  -- возврат и перепроверка невозможны: исключение через API Remoby не отменяется
  FOR d IN UPDATE opt.decision AS x SET status='expired', api_response=jsonb_build_object('why','исключение в Remoby нельзя отменить через API')
      FROM opt.campaign_cfg c WHERE c.campaign_id=x.campaign_id AND c.network='remoby' AND x.status IN ('queued','waiting')
        AND x.level='zone' AND x.action IN ('restore','retest')
      RETURNING x.campaign_id, x.unit_id, x.action LOOP
    PERFORM opt.notify('warn','rmundo:'||d.campaign_id||':'||d.unit_id,
      format('Remoby, кампания %s: traffic unit %s не возвращён (%s). Исключение в Remoby нельзя отменить через API. Вернуть можно только в кабинете Remoby, если кабинет это позволяет.', d.campaign_id, d.unit_id, d.action));
  END LOOP;

  -- зона уже исключена: второй раз не исключаем
  FOR d IN UPDATE opt.decision AS x SET status='applied', applied_at=now(), api_response=jsonb_build_object('why','traffic unit уже исключён, повторно не отправляли')
      FROM opt.campaign_cfg c WHERE c.campaign_id=x.campaign_id AND c.network='remoby' AND x.status='queued'
        AND x.level='zone' AND x.action='kill' AND opt.rm_already_excluded(x.campaign_id, x.unit_id)
        AND NOT EXISTS (SELECT 1 FROM opt.rm_exclusion e WHERE e.campaign_id=x.campaign_id AND e.traffic_unit_id=x.unit_id AND e.decision_id=x.id AND e.status='failed')
      RETURNING x.campaign_id, x.unit_id LOOP
    INSERT INTO opt.zone_state AS s (campaign_id, zone_id, state) VALUES (d.campaign_id, d.unit_id, 'killed')
    ON CONFLICT ON CONSTRAINT zone_state_pkey DO UPDATE SET state='killed';
  END LOOP;

  -- номер traffic unit должен быть числом
  UPDATE opt.decision AS x SET status='failed', api_response=jsonb_build_object('why','номер traffic unit не число')
    FROM opt.campaign_cfg c WHERE c.campaign_id=x.campaign_id AND c.network='remoby' AND x.status='queued'
      AND x.level='zone' AND x.unit_id !~ '^[0-9]+$';

  -- действия, которых для Remoby нет: ставка по зоне
  UPDATE opt.decision AS x SET status='expired', api_response=jsonb_build_object('why','ставка по traffic unit для Remoby не меняется')
    FROM opt.campaign_cfg c WHERE c.campaign_id=x.campaign_id AND c.network='remoby' AND x.status='queued' AND x.action='weight';

  RETURN QUERY
  WITH q AS (
    SELECT x.*, c.net_id AS nid
    FROM opt.decision x JOIN opt.campaign_cfg c USING (campaign_id)
    WHERE c.network='remoby' AND x.status='queued' AND opt.eff_mode(c)='auto' AND c.managed
      AND (x.attempts < 3 OR x.action IN ('pause','resume'))
      AND (x.claimed_at IS NULL OR x.claimed_at < now() - interval '5 minutes')
      AND x.action IN ('kill','bid','pause','resume')
    ORDER BY x.level, x.id LIMIT p_limit
  ), upd AS (
    UPDATE opt.decision AS x SET status='sending', claimed_at=now(), attempts=x.attempts+1
    WHERE x.id IN (SELECT q.id FROM q) AND x.status='queued' RETURNING x.*
  ), logged AS (
    INSERT INTO opt.rm_exclusion AS e (campaign_id, traffic_unit_id, decision_id, status)
    SELECT u.campaign_id, u.unit_id, u.id, 'sending' FROM upd u WHERE u.level='zone' AND u.action='kill'
    ON CONFLICT ON CONSTRAINT rm_exclusion_pkey DO UPDATE SET decision_id=excluded.decision_id, status='sending', updated_at=now()
    RETURNING e.traffic_unit_id
  )
  SELECT u.id, u.campaign_id, q.nid, u.action, u.unit_id,
    CASE WHEN u.action IN ('pause','resume') THEN 'POST' ELSE 'PATCH' END,
    CASE
      WHEN u.action='kill' THEN '/campaigns/'||q.nid||'/traffic_units'
      WHEN u.action='bid' THEN '/campaigns/'||q.nid
      WHEN u.action='pause' THEN '/campaigns/stop'
      ELSE '/campaigns/start' END,
    CASE
      WHEN u.action='kill' THEN jsonb_build_object('items', jsonb_build_array(jsonb_build_object('traffic_unit_id', u.unit_id::bigint, 'excluded', true)))
      WHEN u.action='bid' THEN jsonb_build_object('price', u.new_weight)
      ELSE jsonb_build_object('ids', jsonb_build_array(q.nid::bigint)) END,
    CASE
      WHEN u.action='kill' THEN '/campaigns/'||q.nid||'/traffic_units'
      ELSE '/campaigns?id='||q.nid END
  FROM upd u JOIN q ON q.id=u.id
  ORDER BY u.level, u.id;
END $$;

-- Итог записи. p_code: HTTP-код записи. p_reply: тело ответа записи. p_verify: тело контрольного чтения.
CREATE FUNCTION rm_finish(p_id bigint, p_code int, p_reply jsonb, p_verify jsonb) RETURNS text LANGUAGE plpgsql AS $$
DECLARE d opt.decision; c opt.campaign_cfg; ok boolean := false; why text; item jsonb; card jsonb;
BEGIN
  SELECT * INTO d FROM opt.decision WHERE id=p_id AND status='sending' FOR UPDATE;
  IF d.id IS NULL THEN RETURN 'not_sending'; END IF;
  SELECT * INTO STRICT c FROM opt.campaign_cfg WHERE campaign_id=d.campaign_id FOR UPDATE;

  IF p_code IS NULL OR p_code NOT BETWEEN 200 AND 299 THEN
    why := 'HTTP '||coalesce(p_code::text,'нет ответа')||coalesce(': '||left(coalesce(p_reply->>'detail', p_reply->>'title'),200),'');
  ELSIF d.action='kill' THEN
    SELECT x INTO item FROM jsonb_array_elements(CASE WHEN jsonb_typeof(p_reply->'items')='array' THEN p_reply->'items' ELSE '[]' END) x
     WHERE x->>'traffic_unit_id'=d.unit_id LIMIT 1;
    IF item IS NULL OR coalesce((item->>'ok')::boolean,false) IS NOT TRUE THEN
      why := 'Remoby не исключил traffic unit: '||coalesce(item->'error'->>'detail', item->'error'->>'code', 'нет результата');
    ELSE
      SELECT x INTO item FROM jsonb_array_elements(CASE WHEN jsonb_typeof(p_verify->'items')='array' THEN p_verify->'items' ELSE '[]' END) x
       WHERE x->>'traffic_unit_id'=d.unit_id LIMIT 1;
      IF item IS NOT NULL AND item->>'status'='excluded' THEN ok := true;
      ELSE why := 'контрольное чтение не показало excluded'; END IF;
    END IF;
  ELSIF d.action='bid' THEN
    card := CASE WHEN jsonb_typeof(p_verify->'items')='array' THEN p_verify->'items'->0 ELSE p_verify END;
    IF card->>'price' ~ '^[0-9]+([.][0-9]+)?$' AND abs((card->>'price')::float8/d.new_weight - 1) <= 0.005 THEN ok := true;
    ELSE why := format('ставка в Remoby %s, ожидалась %s', coalesce(card->>'price','неизвестна'), d.new_weight); END IF;
  ELSE
    SELECT x INTO item FROM jsonb_array_elements(CASE WHEN jsonb_typeof(p_reply->'items')='array' THEN p_reply->'items' ELSE '[]' END) x
     WHERE x->>'id'=c.net_id LIMIT 1;
    card := CASE WHEN jsonb_typeof(p_verify->'items')='array' THEN p_verify->'items'->0 END;
    IF item IS NOT NULL AND coalesce((item->>'ok')::boolean,false) AND card->>'status' IN ('active','ready','paused','moderation','stopped','completed')
       AND (d.action='pause') = (card->>'status' IN ('stopped','paused','completed')) THEN ok := true;
    ELSE why := 'кампания не '||CASE d.action WHEN 'pause' THEN 'остановилась' ELSE 'запустилась' END||': '||coalesce(card->>'status', item->'error'->>'code', 'нет ответа'); END IF;
  END IF;

  IF NOT ok THEN
    UPDATE opt.decision SET status=CASE WHEN attempts>=3 THEN 'failed' ELSE 'queued' END,
      api_response=jsonb_build_object('code',p_code,'why',why) WHERE id=p_id;
    IF d.action='kill' THEN
      UPDATE opt.rm_exclusion SET status='failed', response=jsonb_build_object('code',p_code,'why',why), updated_at=now()
       WHERE campaign_id=d.campaign_id AND traffic_unit_id=d.unit_id AND status='sending';
    END IF;
    RETURN 'retry: '||why;
  END IF;

  UPDATE opt.decision SET status='applied', applied_at=now(), api_response=jsonb_build_object('code',p_code,'verified',true) WHERE id=p_id;
  IF d.action='kill' THEN
    INSERT INTO opt.rm_exclusion AS e (campaign_id, traffic_unit_id, decision_id, status, response)
    VALUES (d.campaign_id, d.unit_id, d.id, 'excluded', p_reply)
    ON CONFLICT ON CONSTRAINT rm_exclusion_pkey DO UPDATE SET decision_id=excluded.decision_id, status='excluded', response=excluded.response, updated_at=now();
    INSERT INTO opt.zone_state AS s (campaign_id, zone_id, state, kill_rule, kill_p)
    VALUES (d.campaign_id, d.unit_id, 'killed', d.rule, d.p_value)
    ON CONFLICT ON CONSTRAINT zone_state_pkey DO UPDATE SET state='killed', kill_rule=excluded.kill_rule, kill_p=excluded.kill_p, since=now();
    INSERT INTO opt.zone_net (campaign_id, zone_id, enabled, coeff_raw, bid_mode) VALUES (d.campaign_id, d.unit_id, false, 1, 'percent')
    ON CONFLICT (campaign_id, zone_id) DO UPDATE SET enabled=false, seen_at=now();
    PERFORM opt.notify('info','rmexcl:'||d.campaign_id||':'||d.unit_id,
      format('Remoby, кампания %s: traffic unit %s исключён (правило %s). Исключение нельзя отменить через API.', d.campaign_id, d.unit_id, d.rule));
  ELSIF d.action='bid' THEN
    UPDATE opt.campaign_cfg SET base_cpm=d.new_weight, net_cpm=d.new_weight, bid_since=current_date WHERE campaign_id=d.campaign_id;
  ELSIF d.action IN ('pause','resume') THEN
    UPDATE opt.campaign_cfg SET paused_at=CASE d.action WHEN 'pause' THEN now() END, paused_rule=CASE d.action WHEN 'pause' THEN d.rule END WHERE campaign_id=d.campaign_id;
  END IF;
  RETURN 'applied';
END $$;

-- Суточный отчёт: для Remoby дописать, что исключение необратимо через API.
ALTER FUNCTION opt.daily_run(text) RENAME TO daily_run_017;
CREATE FUNCTION opt.daily_run(p_campaign text) RETURNS jsonb LANGUAGE plpgsql SET enable_nestloop=off SET jit=off AS $$
DECLARE res jsonb; k int; net text;
BEGIN
  res := opt.daily_run_017(p_campaign);
  SELECT network INTO net FROM opt.campaign_cfg WHERE campaign_id=p_campaign;
  IF net='remoby' AND res->>'status'='done' THEN
    SELECT count(*) INTO k FROM opt.decision WHERE run_id=(res->>'run')::bigint AND action='kill';
    IF k > 0 THEN
      UPDATE opt.outbox SET body = body || format(E'\nRemoby: отключить = исключить traffic unit (%s). Исключение нельзя отменить через API.', k)
       WHERE dedupe_key = 'run:'||p_campaign||':'||current_date;
    END IF;
  END IF;
  RETURN res;
END $$;

DO $$ DECLARE f text; BEGIN
  FOR f IN SELECT p.oid::regprocedure FROM pg_proc p WHERE p.pronamespace='opt'::regnamespace AND p.proname IN ('load_rm_spend','rm_claim','rm_finish','rm_already_excluded') LOOP
    EXECUTE 'ALTER FUNCTION '||f||' SET enable_nestloop = off';
    EXECUTE 'ALTER FUNCTION '||f||' SET jit = off';
  END LOOP;
END $$;

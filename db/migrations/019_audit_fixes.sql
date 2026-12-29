-- 019: правки по итогам проверки кода от 29.12.2026. Таблицы не меняются: тела функций, один вид и одна функция-помощник.
-- Главные изменения: режим по умолчанию shadow; сети без записи дают только shadow-решения; watchdog и run_all не мешают друг другу;
-- общий порядок блокировок «кампания, потом решение»; у Remoby те же проверки перед записью, что у claim_calls.
SET search_path = opt, public;

-- Правка тела функции на месте. pg_temp живёт до конца сеанса, поэтому определяется в каждой миграции заново
CREATE FUNCTION pg_temp.patch(f text, a text, b text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE src text := pg_get_functiondef(f::regprocedure);
BEGIN
  IF position(a IN src)=0 THEN RAISE EXCEPTION '%: не найдено «%»', f, a; END IF;
  EXECUTE replace(src,a,b);
END $$;

-- ===== 1. Режим по умолчанию ==============================================================================
-- Пустой OPTIMIZER_MODE раньше означал auto, то есть запись в кабинеты. Теперь пустое значение значит «только записывать решения»
SELECT pg_temp.patch('opt.sync_config_015(jsonb)', $a$m text := coalesce(nullif(p->>'mode',''),'auto');$a$, $b$m text := coalesce(nullif(p->>'mode',''),'shadow');$b$);

-- ===== 2. Сети без записи =================================================================================
-- TrafficStars и Kadam автопилот только читает: очереди записи для них нет. Решение queued там никогда не выполнилось бы,
-- но в отчётах стояло «в очереди». В такой сети решение всегда shadow, что бы ни было в OPTIMIZER_MODE
CREATE FUNCTION net_writable(p_network text) RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT p_network IN ('youtarget','reacheffect','remoby') $$;

SELECT pg_temp.patch('opt.decide(text)', $a$st := CASE md WHEN 'shadow' THEN 'shadow' ELSE 'queued' END;$a$,
  $b$st := CASE WHEN md = 'shadow' OR NOT opt.net_writable(c.network) THEN 'shadow' ELSE 'queued' END;$b$);
SELECT pg_temp.patch('opt.guard_campaign(text,jsonb)', $a$  IF st IS NULL THEN RETURN NULL; END IF;$a$,
  $b$  IF st IS NULL THEN RETURN NULL; END IF;
  IF st = 'queued' AND NOT opt.net_writable(c.network) THEN st := 'shadow'; END IF;$b$);
SELECT pg_temp.patch('opt.pace_guard(text)', $a$  st := CASE opt.eff_mode(c) WHEN 'auto' THEN 'queued' ELSE 'shadow' END;$a$,
  $b$  st := CASE WHEN opt.eff_mode(c) = 'auto' AND opt.net_writable(c.network) THEN 'queued' ELSE 'shadow' END;$b$);
SELECT pg_temp.patch('opt.ramp(text)', $a$  st := CASE opt.eff_mode(c) WHEN 'auto' THEN 'queued' ELSE 'shadow' END;$a$,
  $b$  st := CASE WHEN opt.eff_mode(c) = 'auto' AND opt.net_writable(c.network) THEN 'queued' ELSE 'shadow' END;$b$);
-- суточный отчёт сети без записи говорит об этом прямо, иначе строка «Решения: отключить N» выглядит как обещание
SELECT pg_temp.patch('opt.daily_run(text)', $a$  IF net='remoby' AND res->>'status'='done' THEN$a$,
  $b$  IF NOT opt.net_writable(net) AND res->>'status'='done' THEN
    UPDATE opt.outbox SET body = body || E'\n[только запись: автопилот не меняет настройки этой сети, решения не выполняются]'
     WHERE dedupe_key = 'run:'||p_campaign||':'||current_date;
  END IF;
  IF net='remoby' AND res->>'status'='done' THEN$b$);

-- ===== 3. watchdog и run_all ==============================================================================
-- 29.12.2026 в 19:20 МСК обе процедуры стартовали в одну секунду и шли по кампаниям в разном порядке: deadlock, watchdog отменён.
-- Теперь они не выполняются одновременно и обе идут по campaign_id
SELECT pg_temp.patch('opt.watchdog()', $a$  FOR c IN SELECT x.*, (SELECT count(*) FROM opt.zone_net n WHERE n.campaign_id=x.campaign_id) AS net_zones FROM opt.campaign_cfg x$a$,
  $b$  PERFORM pg_advisory_xact_lock(7301, 1);  -- общий замок с run_all
  FOR c IN SELECT x.*, (SELECT count(*) FROM opt.zone_net n WHERE n.campaign_id=x.campaign_id) AS net_zones FROM opt.campaign_cfg x$b$);
SELECT pg_temp.patch('opt.watchdog()', $a$AND opt.eff_mode(x)<>'off' LOOP$a$, $b$AND opt.eff_mode(x)<>'off' ORDER BY x.campaign_id LOOP$b$);
-- ошибка enforce_cap в одной кампании не должна обрывать проверки остальных
SELECT pg_temp.patch('opt.watchdog()', $a$    PERFORM opt.enforce_cap(c.campaign_id);
    BEGIN PERFORM opt.pace_guard(c.campaign_id);$a$, $b$    BEGIN
      PERFORM opt.enforce_cap(c.campaign_id);
      PERFORM opt.pace_guard(c.campaign_id);$b$);
SELECT pg_temp.patch('opt.run_all()', $a$DECLARE i text;
BEGIN
  FOR i IN SELECT x.campaign_id FROM opt.campaign_cfg x WHERE x.network$a$, $b$DECLARE i text;
BEGIN
  PERFORM pg_advisory_xact_lock(7301, 1);  -- общий замок с watchdog
  FOR i IN SELECT x.campaign_id FROM opt.campaign_cfg x WHERE x.network$b$);

-- ===== 4. Порядок блокировок ==============================================================================
-- finish_decision и rm_finish блокировали решение, потом кампанию. decide, pace_guard и ramp делают наоборот.
-- Общий порядок: кампания, потом решение. После ожидания кампании решение перечитывается: его могли вернуть в очередь или закрыть
SELECT pg_temp.patch('opt.finish_decision(bigint,int[],jsonb)', $a$  SELECT * INTO d FROM opt.decision WHERE id=p_id AND status='sending' FOR UPDATE;
  IF d.id IS NULL THEN RETURN 'not_sending'; END IF;
  SELECT * INTO STRICT c FROM opt.campaign_cfg WHERE campaign_id=d.campaign_id FOR UPDATE;$a$,
  $b$  SELECT * INTO d FROM opt.decision WHERE id=p_id AND status='sending';
  IF d.id IS NULL THEN RETURN 'not_sending'; END IF;
  SELECT * INTO STRICT c FROM opt.campaign_cfg WHERE campaign_id=d.campaign_id FOR UPDATE;
  SELECT * INTO d FROM opt.decision WHERE id=p_id AND status='sending' FOR UPDATE;
  IF d.id IS NULL THEN RETURN 'not_sending'; END IF;$b$);
SELECT pg_temp.patch('opt.rm_finish(bigint,int,jsonb,jsonb)', $a$  SELECT * INTO d FROM opt.decision WHERE id=p_id AND status='sending' FOR UPDATE;
  IF d.id IS NULL THEN RETURN 'not_sending'; END IF;
  SELECT * INTO STRICT c FROM opt.campaign_cfg WHERE campaign_id=d.campaign_id FOR UPDATE;$a$,
  $b$  SELECT * INTO d FROM opt.decision WHERE id=p_id AND status='sending';
  IF d.id IS NULL THEN RETURN 'not_sending'; END IF;
  SELECT * INTO STRICT c FROM opt.campaign_cfg WHERE campaign_id=d.campaign_id FOR UPDATE;
  SELECT * INTO d FROM opt.decision WHERE id=p_id AND status='sending' FOR UPDATE;
  IF d.id IS NULL THEN RETURN 'not_sending'; END IF;$b$);

-- ===== 5. Remoby: проверки перед записью, как в claim_calls ==============================================
SELECT pg_temp.patch('opt.rm_claim(int)', $a$x.status='queued' AND x.action='weight';

  RETURN QUERY$a$,
  $b$x.status='queued' AND x.action='weight';

  -- закреплённый traffic unit не исключаем. Откат, заказанный человеком вручную, идёт
  UPDATE opt.decision AS x SET status='expired', api_response=jsonb_build_object('why','traffic unit закреплён: '||coalesce(z.lock_reason,'вручную'))
    FROM opt.campaign_cfg c, opt.zone_state z
    WHERE c.campaign_id=x.campaign_id AND c.network='remoby' AND z.campaign_id=x.campaign_id AND z.zone_id=x.unit_id AND z.locked
      AND x.level='zone' AND x.action='kill' AND x.status='queued' AND (x.rule<>'rollback' OR z.lock_reason='manual');

  -- неподтверждённый запуск повторяется сутки. Дольше нельзя: старая команда «старт» могла бы включить расход через неделю
  FOR d IN UPDATE opt.decision AS x SET status='expired', api_response=coalesce(x.api_response,'{}')||'{"why":"запуск не подтверждён за сутки"}'
      FROM opt.campaign_cfg c WHERE c.campaign_id=x.campaign_id AND c.network='remoby' AND x.level='campaign' AND x.action='resume'
        AND x.status='queued' AND x.attempts>0 AND x.created_at < now()-interval '1 day' RETURNING x.campaign_id LOOP
    PERFORM opt.notify('alert','resume:'||d.campaign_id||':'||current_date,
      format('Кампания %s: сутки не удаётся запустить, больше не пробую. Проверьте баланс, модерацию и лимиты, затем: sh scripts/ctl.sh resume %s.',d.campaign_id,d.campaign_id));
  END LOOP;

  -- ставка ждала отправки, а условия могли измениться: проверяем при каждой выдаче, в том числе при повторе после сбоя.
  -- Прошлая попытка дошла, а ответа мы не дождались: в Remoby уже новая ставка
  UPDATE opt.decision AS x SET status='applied', applied_at=x.claimed_at, api_response=coalesce(x.api_response,'{}')||'{"why":"ставка уже в кабинете"}'
    FROM opt.campaign_cfg c WHERE c.campaign_id=x.campaign_id AND c.network='remoby' AND x.action='bid' AND x.status='queued' AND x.attempts>0
      AND abs(coalesce(c.net_cpm,c.base_cpm)/x.new_weight-1) <= 0.005;
  UPDATE opt.decision AS x SET status='expired', api_response=coalesce(x.api_response,'{}')||jsonb_build_object('why',w.why) FROM (
    SELECT b.id, CASE
      WHEN abs(coalesce(c.net_cpm,c.base_cpm)/b.old_weight-1) > 0.005 THEN format('ставка в Remoby уже %s, а не %s',coalesce(c.net_cpm,c.base_cpm),b.old_weight)
      WHEN b.new_weight <= b.old_weight THEN NULL  -- снижение безопасно при любых условиях
      WHEN c.max_cpm IS NULL THEN 'потолок MAX_CPM убран'
      WHEN b.new_weight > c.max_cpm THEN format('выше потолка MAX_CPM %s',c.max_cpm)
      WHEN coalesce(c.day_limit,0) <= 0 THEN 'дневного лимита в кабинете нет'
      WHEN opt.eff_mode(c) <> 'auto' THEN 'режим уже не auto'
      WHEN c.paused_at IS NOT NULL THEN 'кампания остановлена'
      WHEN b.created_at < current_date THEN 'решение вчерашнее' END AS why
    FROM opt.decision b JOIN opt.campaign_cfg c USING (campaign_id)
    WHERE b.action='bid' AND b.status='queued' AND c.network='remoby') w WHERE w.id=x.id AND w.why IS NOT NULL;

  RETURN QUERY$b$);
-- как #10 в finish_decision: в кабинете не наша и не прежняя ставка. Её сменил человек, а повтор затёр бы его решение.
-- Остановка и запуск повторяются до успеха: не выполненная пауза стоит денег
SELECT pg_temp.patch('opt.rm_finish(bigint,int,jsonb,jsonb)',
  $a$  IF NOT ok THEN
    UPDATE opt.decision SET status=CASE WHEN attempts>=3 THEN 'failed' ELSE 'queued' END,$a$,
  $b$  IF NOT ok AND d.action='bid' THEN
    card := CASE WHEN jsonb_typeof(p_verify->'items')='array' THEN p_verify->'items'->0 ELSE p_verify END;
    IF card->>'price' ~ '^[0-9]+([.][0-9]+)?$' AND (card->>'price')::float8 > 0
       AND abs((card->>'price')::float8/d.new_weight - 1) > 0.005 AND abs((card->>'price')::float8/d.old_weight - 1) > 0.005 THEN
      why := format('ставку сменил человек: в Remoby %s',card->>'price');
      UPDATE opt.decision SET status='expired', api_response=jsonb_build_object('code',p_code,'why',why) WHERE id=p_id;
      PERFORM opt.load_campaign(d.campaign_id, jsonb_build_object('cost',card->>'price'));
      RETURN 'expired: '||why;
    END IF;
  END IF;

  IF NOT ok THEN
    UPDATE opt.decision SET status=CASE WHEN attempts>=3 AND (level='zone' OR action='bid') THEN 'failed' ELSE 'queued' END,$b$);

-- ===== 6. Расход за день ==================================================================================
-- День, за который был только итог кампании (отчёт по зонам не приехал или пуст), считался нулевым: контроль трат его не видел.
-- Правило про другую валюту остаётся: если зоны есть и итог больше их вдвое, верим зонам
CREATE OR REPLACE VIEW v_day_spend AS
SELECT campaign_id, stat_date, coalesce(z.spend,0)::float8 AS zones, t.spend::float8 AS total,
       (CASE WHEN t.spend IS NULL THEN coalesce(z.spend,0)                               -- итог кампании не загружен: по зонам
             WHEN t.spend <= coalesce(z.spend,0) THEN coalesce(z.spend,0)                  -- зоны полнее итога: по зонам
             WHEN t.spend <= 2*z.spend THEN t.spend                                        -- зоны недогружены, итог в той же валюте: по итогу
             WHEN coalesce(z.spend,0) = 0 THEN t.spend                                     -- зон за день нет, расход был: по итогу
             ELSE coalesce(z.spend,0) END)::float8 AS spend                                -- итог вдвое больше суммы зон: по зонам
FROM (SELECT campaign_id, stat_date, sum(spend) AS spend FROM opt.zone_spend GROUP BY 1,2) z FULL JOIN opt.campaign_spend t USING (campaign_id, stat_date);

-- ===== 7. Цели для Kadam и Remoby ==========================================================================
-- CAMPAIGN_TARGETS не принимал ID с префиксами kd и rm: одна такая запись ломала sync_config для всех кампаний
CREATE OR REPLACE FUNCTION campaign_targets(p text) RETURNS TABLE (campaign_id text, lead float8, cac float8, mx float8) LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE item text; parts text[]; id text;
BEGIN
  FOREACH item IN ARRAY string_to_array(coalesce(p,''), ',') LOOP
    item := trim(item);
    CONTINUE WHEN item = '';
    parts := string_to_array(item, ':');
    IF array_length(parts,1) <> 4 THEN RAISE EXCEPTION 'CAMPAIGN_TARGETS: "%" не похоже на ID:регистрация:CAC:потолок', item; END IF;
    id := trim(parts[1]);
    IF id ~ '^[0-9]+$' THEN id := 'ts' || id; END IF;
    IF id !~ '^(ts|re|kd|rm)?[0-9]+$' THEN RAISE EXCEPTION 'CAMPAIGN_TARGETS: "%" не похоже на ID кампании', item; END IF;
    IF trim(parts[2]) !~ '^[0-9]+([.][0-9]+)?$' OR trim(parts[3]) !~ '^[0-9]+([.][0-9]+)?$' OR trim(parts[4]) !~ '^[0-9]+([.][0-9]+)?$'
       OR trim(parts[2])::float8 <= 0 OR trim(parts[3])::float8 <= 0 OR trim(parts[4])::float8 < trim(parts[3])::float8 THEN
      RAISE EXCEPTION 'CAMPAIGN_TARGETS: "%" цели должны быть числами больше 0, потолок не ниже CAC', item;
    END IF;
    campaign_id := id; lead := trim(parts[2])::float8; cac := trim(parts[3])::float8; mx := trim(parts[4])::float8;
    RETURN NEXT;
  END LOOP;
END $$;

-- ===== 8. Карточка Kadam ==================================================================================
-- Ответом может быть тело ошибки ({"success": false, ...}), а не карточка. По нему нельзя делать вывод, что кабинет разрешает менять кампанию
SELECT pg_temp.patch('opt.load_kd_campaign_015(text,jsonb,text)', $a$  IF p IS NULL OR jsonb_typeof(p) <> 'object' THEN RETURN; END IF;$a$,
  $b$  IF p IS NULL OR jsonb_typeof(p) <> 'object' THEN RETURN; END IF;
  IF coalesce(p->>'success','true') = 'false' THEN RETURN; END IF;  -- тело ошибки Kadam, карточки нет$b$);
SELECT pg_temp.patch('opt.load_kd_campaign_015(text,jsonb,text)', $a$  UPDATE opt.campaign_cfg SET net_editable=true, net_lock_reason=NULL WHERE campaign_id=p_campaign;$a$,
  $b$  IF d ? 'status' OR jsonb_typeof(d->'bids') = 'array' THEN  -- это карточка кампании, а не чужой объект
    UPDATE opt.campaign_cfg SET net_editable=true, net_lock_reason=NULL WHERE campaign_id=p_campaign;
  END IF;$b$);

-- 029: решения по ставкам при оплате за клик и их запись в Kadam. Продолжение миграции 028 (модель оплаты, клики, ставки площадок).
-- Ставка за клик = целевой CPL гео × CR (клик → регистрация) со сглаживанием к CR кампании, шаг не больше ±20% за сутки,
-- не выше MAX_CPC и не ниже минимума сети. Без минимума данных ставку не трогаем. Сутки — московские (GMT+3), как в 027_msk_day.
-- ReachEffect: цены отдельного источника (subid) у сети нет, меняется ставка кампании — той же очередью, что и CPM (bid).
-- Kadam: сеть умеет ставку площадки (PUT /stats/sites/bids) — своя очередь site_bid (kd_claim / kd_finish) и воркфлоу 47.
-- В режиме shadow решения только записываются: kd_claim в shadow ничего не выдаёт.
SET search_path = opt, public;

CREATE FUNCTION pg_temp.patch(f text, a text, b text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE src text := pg_get_functiondef(f::regprocedure);
BEGIN
  IF position(a IN src)=0 THEN RAISE EXCEPTION '%: не найдено «%»', f, a; END IF;
  EXECUTE replace(src,a,b);
END $$;

-- ===== 1. Решение по ставкам CPC ==============================================================================
-- Вызывается из суточного расчёта после ramp(). Возвращает строку отчёта или NULL.
CREATE OR REPLACE FUNCTION cpc_bids(p_campaign text) RETURNS text
LANGUAGE plpgsql SET enable_nestloop = off SET jit = off AS $$
DECLARE
  c opt.campaign_cfg; md text; st text; pre text; b record; tg float8; pl record; z record; cr float8; cur float8;
  ds timestamptz; n_up int := 0; n_dn int := 0; n_same int := 0; no_limit text := '';
BEGIN
  SELECT * INTO STRICT c FROM opt.campaign_cfg WHERE campaign_id=p_campaign FOR UPDATE;
  md := opt.eff_mode(c);
  IF md='off' OR c.network NOT IN ('reacheffect','kadam') OR NOT opt.is_cpc(c.net_pay_model) THEN RETURN NULL; END IF;
  st := CASE WHEN md='auto' THEN 'queued' ELSE 'shadow' END;
  pre := CASE WHEN st='shadow' THEN '[shadow] ' ELSE '' END;
  -- без потолка ставку не ведём: неизвестно, выше какой цены за клик платить нельзя
  IF c.max_cpm IS NULL THEN RETURN format('%sCPC: ставки не меняю: потолок %s не задан.', pre, opt.cap_var(c.network, c.net_pay_model)); END IF;
  tg := opt.lead_target(p_campaign);
  -- «за сутки» считается в московских сутках, как и все отчёты (027_msk_day)
  ds := opt.msk_start(opt.msk_today());
  SELECT * INTO b FROM opt.cpc_basis(p_campaign);
  -- без минимума кликов кампании CR — одна априорная догадка: ставку не трогаем
  IF b.clicks < c.cpc_min_campaign_clicks THEN
    RETURN format('%sCPC: ставки не меняю: кликов кампании за %s суток %s, нужно %s.', pre, c.cpc_window_days, b.clicks, c.cpc_min_campaign_clicks);
  END IF;

  IF c.network='reacheffect' THEN
    -- ставка кампании. Ставку меняет сама сеть (автоподъём, умная ставка): не спорим
    IF c.bid_note IS NOT NULL OR c.paused_at IS NOT NULL THEN RETURN NULL; END IF;
    -- шаг от ставки, которой нет в кабинете, был бы скачком: ждём, пока сборщик перенесёт её в базу
    IF abs(coalesce(c.net_cpm,c.base_cpm)/c.base_cpm-1) > 0.005 THEN
      RETURN format('%sCPC: ставку кампании не меняю: в кабинете $%s, база $%s. Ставку сменили вручную, считаю от неё со следующих суток.',
        pre, round(c.net_cpm::numeric,2), round(c.base_cpm::numeric,2));
    END IF;
    -- потолок сегодня снижали: ставка и так у потолка
    IF EXISTS (SELECT 1 FROM opt.decision WHERE campaign_id=p_campaign AND action='bid' AND rule='cap' AND created_at >= ds) THEN
      RETURN pre||'CPC: ставку кампании не меняю: сегодня её уже опустили до потолка MAX_CPC.';
    END IF;
    SELECT * INTO pl FROM opt.cpc_plan(c.base_cpm, tg*b.cr, c.min_bid, c.max_cpm,
      c.bid_since >= opt.msk_today() OR EXISTS (SELECT 1 FROM opt.decision WHERE campaign_id=p_campaign AND action='bid' AND status='applied' AND applied_at >= ds),
      c.cpc_min_change, c.cpc_step, 2);
    IF pl.bid IS NULL THEN
      RETURN format('%sCPC: ставку кампании не меняю: %s. Ставка $%s, CR %s%% (кликов %s, рег. %s%s), цель лида $%s, потолок $%s.',
        pre, pl.why, round(c.base_cpm::numeric,2), round(100*b.cr::numeric,2), b.clicks, b.leads,
        CASE WHEN b.suspicious > 0 THEN format(', подозрительных лидов не считано %s', b.suspicious) ELSE '' END, round(tg::numeric,2), round(c.max_cpm::numeric,2));
    END IF;
    INSERT INTO opt.decision(campaign_id,level,unit_id,action,rule,spend,events,old_weight,new_weight,status)
      VALUES (p_campaign,'campaign','bid','bid','cpc',b.spend,round(b.leads),c.base_cpm,pl.bid,st) ON CONFLICT DO NOTHING;
    IF NOT FOUND THEN RETURN NULL; END IF;
    RETURN format('%sCPC: ставку кампании $%s → $%s. CR %s%% (кликов %s, рег. %s%s), цель лида $%s, потолок $%s.',
      pre, round(c.base_cpm::numeric,2), round(pl.bid::numeric,2), round(100*b.cr::numeric,2), b.clicks, b.leads,
      CASE WHEN b.suspicious > 0 THEN format(', подозрительных лидов не считано %s', b.suspicious) ELSE '' END, round(tg::numeric,2), round(c.max_cpm::numeric,2));
  END IF;

  -- Kadam: ставка каждой площадки. Площадка без своей ставки идёт по ставке кампании: для неё cur = ставка кампании.
  -- Множитель ("x1.5") ставит человек, такие площадки не трогаем. Закреплённые, отключённые, на перепроверке и в holdout — тоже.
  -- Ставку площадки поднимаем только при дневном лимите в кабинете: без лимита рост ставки не чем остановить
  IF coalesce(c.day_limit,0) <= 0 THEN no_limit := ' Без дневного лимита в кабинете ставки не поднимаю.'; END IF;
  FOR z IN
    SELECT v.zone_id, k.clicks, k.leads, k.spend, n.bid_mode,
           CASE WHEN n.bid_mode='cpc' THEN n.coeff_raw END AS cur,
           EXISTS (SELECT 1 FROM opt.decision d WHERE d.campaign_id=p_campaign AND d.level='zone' AND d.unit_id=v.zone_id
                   AND d.action='site_bid' AND d.status='applied' AND d.applied_at >= ds) AS moved
    FROM opt.v_zone v
    JOIN opt.cpc_zone_basis(p_campaign) k ON k.zone_id=v.zone_id
    LEFT JOIN opt.zone_net n ON n.campaign_id=v.campaign_id AND n.zone_id=v.zone_id
    WHERE v.campaign_id=p_campaign AND v.zone_id ~ '^[0-9]+$' AND v.state='active' AND NOT v.locked AND coalesce(n.enabled,true)
      AND coalesce(n.bid_mode,'') <> 'cpcx' AND k.clicks >= c.cpc_min_clicks
      -- сегодня площадку отключают или возвращают, или её ставка уже в очереди: ставку ей не меняем
      AND NOT EXISTS (SELECT 1 FROM opt.decision d WHERE d.campaign_id=p_campaign AND d.level='zone' AND d.unit_id=v.zone_id
                      AND d.status IN ('queued','sending','shadow') AND d.created_at >= ds)
    ORDER BY k.spend DESC LIMIT 50
  LOOP
    cur := coalesce(z.cur, c.net_cpm, c.base_cpm);
    cr := opt.cpc_smooth(z.clicks, z.leads, b.cr, c.cpc_prior_clicks);
    SELECT * INTO pl FROM opt.cpc_plan(cur, tg*cr, c.min_bid, c.max_cpm, z.moved, c.cpc_min_change, c.cpc_step, 4);
    IF pl.bid IS NULL OR (pl.bid > cur AND coalesce(c.day_limit,0) <= 0) THEN n_same := n_same + 1; CONTINUE; END IF;
    INSERT INTO opt.decision(campaign_id,level,unit_id,action,rule,spend,events,old_weight,new_weight,status)
      VALUES (p_campaign,'zone',z.zone_id,'site_bid','cpc',z.spend,round(z.leads),cur,pl.bid,st) ON CONFLICT DO NOTHING;
    IF NOT FOUND THEN n_same := n_same + 1;
    ELSIF pl.bid > cur THEN n_up := n_up + 1;
    ELSE n_dn := n_dn + 1; END IF;
  END LOOP;
  RETURN format('%sCPC: ставки площадок — поднять %s, снизить %s, без изменения %s. Ставка кампании $%s, CR кампании %s%% (кликов %s, рег. %s%s), цель лида $%s, потолок $%s.%s',
    pre, n_up, n_dn, n_same, round(coalesce(c.net_cpm,c.base_cpm,0)::numeric,4), round(100*b.cr::numeric,2), b.clicks, b.leads,
    CASE WHEN b.suspicious > 0 THEN format(', подозрительных лидов не считано %s', b.suspicious) ELSE '' END, round(tg::numeric,2), round(c.max_cpm::numeric,4), no_limit);
END $$;

-- ===== 2. Запись ставок площадок в Kadam ======================================================================
-- Выдача из очереди для воркфлоу 47. В режиме shadow (и любом не auto) не выдаёт ничего: в сеть не пишем.
CREATE OR REPLACE FUNCTION kd_claim(p_limit int DEFAULT 40)
RETURNS TABLE (decision_id bigint, campaign_id text, net_id text, zone_id text, bid text, day_from text, day_to text)
LANGUAGE plpgsql SET enable_nestloop = off SET jit = off AS $$
BEGIN
  -- отправка не завершилась: повтор ставки безопасен, сеть просто перезапишет её тем же значением
  UPDATE opt.decision AS x SET status='queued' FROM opt.campaign_cfg c
   WHERE c.campaign_id=x.campaign_id AND c.network='kadam' AND x.status='sending' AND x.claimed_at < now() - interval '15 minutes';
  -- ставка ждала отправки, а условия могли измениться: проверяем при каждой выдаче, в том числе при повторе после сбоя.
  -- Прошлая попытка дошла, а ответа мы не дождались: в кабинете уже новая ставка (снимок сборщика это видит)
  UPDATE opt.decision AS x SET status='applied', applied_at=x.claimed_at, api_response=coalesce(x.api_response,'{}')||'{"why":"ставка уже в кабинете"}'
    FROM opt.campaign_cfg c, opt.zone_net n
    WHERE c.campaign_id=x.campaign_id AND c.network='kadam' AND n.campaign_id=x.campaign_id AND n.zone_id=x.unit_id AND n.bid_mode='cpc'
      AND x.action='site_bid' AND x.status='queued' AND x.attempts>0 AND n.seen_at > x.claimed_at AND abs(n.coeff_raw/x.new_weight-1) <= 0.005;
  UPDATE opt.decision AS x SET status='expired', api_response=coalesce(x.api_response,'{}')||jsonb_build_object('why', w.why) FROM (
    SELECT b.id, CASE
      WHEN NOT c.managed THEN 'кампания убрана из .env'
      WHEN opt.eff_mode(c) <> 'auto' THEN 'режим уже не auto'
      WHEN NOT opt.is_cpc(c.net_pay_model) THEN 'кампания больше не CPC'
      WHEN c.paused_at IS NOT NULL THEN 'кампания остановлена'
      WHEN b.unit_id !~ '^[0-9]+$' THEN 'номер площадки не число'
      WHEN coalesce(z.locked,false) THEN 'площадка закреплена: '||coalesce(z.lock_reason,'вручную')
      WHEN coalesce(z.state,'active') <> 'active' THEN 'площадка отключена'
      WHEN n.enabled IS FALSE THEN 'площадка в чёрном списке сети'
      WHEN b.created_at < opt.msk_today() THEN 'решение вчерашнее'
      WHEN c.max_cpm IS NULL THEN format('потолок %s убран', opt.cap_var(c.network, c.net_pay_model))
      WHEN b.new_weight > c.max_cpm THEN format('выше потолка %s %s', opt.cap_var(c.network, c.net_pay_model), c.max_cpm)
      WHEN c.min_bid IS NOT NULL AND b.new_weight < c.min_bid THEN format('ниже минимума сети %s', c.min_bid)
      WHEN b.new_weight > b.old_weight AND coalesce(c.day_limit,0) <= 0 THEN 'дневного лимита в кабинете нет'  -- снижение безопасно при любых условиях
      -- свежий снимок показывает ставку, которая не совпадает ни с исходной, ни с целевой: запись затёрла бы правку человека.
      -- Снимок старше решения правку не видел
      WHEN n.seen_at > b.created_at AND n.bid_mode='cpc' AND n.coeff_raw IS NOT NULL
           AND abs(n.coeff_raw/b.old_weight-1) > 0.005 AND abs(n.coeff_raw/b.new_weight-1) > 0.005
        THEN format('ставку площадки сменил человек: в кабинете %s, решение исходило из %s', n.coeff_raw, b.old_weight)
    END AS why
    FROM opt.decision b JOIN opt.campaign_cfg c USING (campaign_id)
    LEFT JOIN opt.zone_state z ON z.campaign_id=b.campaign_id AND z.zone_id=b.unit_id
    LEFT JOIN opt.zone_net n ON n.campaign_id=b.campaign_id AND n.zone_id=b.unit_id
    WHERE b.action='site_bid' AND b.status='queued') w WHERE w.id=x.id AND w.why IS NOT NULL;

  RETURN QUERY
  WITH q AS (
    SELECT x.id, x.new_weight, c.net_id, opt.msk_today() AS nd
    FROM opt.decision x JOIN opt.campaign_cfg c USING (campaign_id)
    WHERE c.network='kadam' AND c.managed AND opt.eff_mode(c)='auto' AND opt.is_cpc(c.net_pay_model)
      AND x.action='site_bid' AND x.level='zone' AND x.status='queued'
      AND x.attempts < 3 AND (c.breaker_until IS NULL OR c.breaker_until < now())
      AND (x.claimed_at IS NULL OR x.claimed_at < now() - interval '5 minutes')
    ORDER BY x.campaign_id, x.id LIMIT p_limit
  ), upd AS (
    UPDATE opt.decision AS x SET status='sending', claimed_at=now(), attempts=x.attempts+1
    WHERE x.id IN (SELECT id FROM q) AND x.status='queued' RETURNING x.*
  )
  -- окно контрольного чтения: последние 30 московских суток (отчёт запрашивается по поясу +3), только площадки со ставкой (view = bids).
  -- Сутки выходят текстом YYYY-MM-DD: дата из Postgres приходит в узел n8n объектом Date по времени контейнера и в ISO-строке теряет сутки
  SELECT u.id, u.campaign_id, q.net_id, u.unit_id, trim_scale(round(u.new_weight::numeric,4))::text, to_char(q.nd-30,'YYYY-MM-DD'), to_char(q.nd,'YYYY-MM-DD')
  FROM upd u JOIN q ON q.id=u.id ORDER BY u.id;
END $$;

-- Итог записи ставки площадки. p_verify — ответ POST /stats/sites (view = bids) после записи.
-- Ставка считается применённой только когда контрольное чтение показало её.
CREATE OR REPLACE FUNCTION kd_finish(p_id bigint, p_code int, p_reply jsonb, p_verify jsonb) RETURNS text
LANGUAGE plpgsql SET enable_nestloop = off SET jit = off AS $$
DECLARE d opt.decision; c opt.campaign_cfg; ok boolean := false; why text; item jsonb; cur float8;
BEGIN
  SELECT * INTO d FROM opt.decision WHERE id=p_id AND status='sending';
  IF d.id IS NULL THEN RETURN 'not_sending'; END IF;
  SELECT * INTO STRICT c FROM opt.campaign_cfg WHERE campaign_id=d.campaign_id FOR UPDATE;
  SELECT * INTO d FROM opt.decision WHERE id=p_id AND status='sending' FOR UPDATE;
  IF d.id IS NULL THEN RETURN 'not_sending'; END IF;

  IF p_code IS NULL OR p_code NOT BETWEEN 200 AND 299 THEN
    why := 'HTTP '||coalesce(p_code::text,'нет ответа')||coalesce(': '||left(nullif(p_reply->>'msg','')||coalesce(p_reply->>'message',''),200),'');
  ELSIF p_reply IS NOT NULL AND p_reply ? 'success' AND coalesce((p_reply->>'success')::boolean, false) IS NOT TRUE THEN
    why := 'Kadam не принял ставку: '||coalesce(left(p_reply::text,200),'');
  ELSE
    SELECT x INTO item FROM jsonb_array_elements(CASE WHEN jsonb_typeof(p_verify->'data'->'rows')='array' THEN p_verify->'data'->'rows'
                                                     WHEN jsonb_typeof(p_verify->'rows')='array' THEN p_verify->'rows' ELSE '[]' END) x
     WHERE x->>'macrosId'=d.unit_id LIMIT 1;
    -- ставка площадки в отчёте: число или строка; null, 0 или множитель — ставки нет
    cur := CASE WHEN item IS NULL OR coalesce(item->>'bid','') ~* '^(x.*|0)?$' THEN NULL
                WHEN item->>'bid' ~ '^[0-9]+([.][0-9]+)?$' THEN (item->>'bid')::float8 END;
    IF cur IS NOT NULL AND abs(cur/d.new_weight - 1) <= 0.005 THEN ok := true;
    ELSE why := format('ставка площадки в Kadam %s, ожидалась %s', coalesce(nullif(item->>'bid',''),'не прочитана'), trim_scale(round(d.new_weight::numeric,4))); END IF;
  END IF;

  -- в кабинете не наша и не прежняя ставка. Её сменил человек, пока мы писали: повтор затёр бы его решение
  IF NOT ok AND cur IS NOT NULL AND abs(cur/d.new_weight - 1) > 0.005 AND (d.old_weight IS NULL OR abs(cur/d.old_weight - 1) > 0.005) THEN
    why := format('ставку площадки сменил человек: в Kadam %s', cur);
    UPDATE opt.decision SET status='expired', api_response=jsonb_build_object('code',p_code,'why',why) WHERE id=p_id;
    RETURN 'expired: '||why;
  END IF;

  IF NOT ok THEN
    UPDATE opt.decision SET status=CASE WHEN attempts>=3 THEN 'failed' ELSE 'queued' END, api_response=jsonb_build_object('code',p_code,'why',why) WHERE id=p_id;
    UPDATE opt.campaign_cfg SET fail_streak=fail_streak+1 WHERE campaign_id=d.campaign_id RETURNING * INTO c;
    IF c.fail_streak >= 3 THEN
      UPDATE opt.campaign_cfg SET breaker_until=now()+interval '6 hours', fail_streak=0 WHERE campaign_id=d.campaign_id;
      PERFORM opt.notify('alert','breaker:'||d.campaign_id||':'||to_char(now(),'YYYY-MM-DD HH24'),
        format('Кампания %s: 3 ошибки записи ставок подряд, изменения остановлены на 6 часов. Последняя: %s',d.campaign_id,why));
    END IF;
    RETURN 'retry: '||why;
  END IF;

  UPDATE opt.decision SET status='applied', applied_at=now(), api_response=jsonb_build_object('code',p_code,'verified',true) WHERE id=p_id;
  UPDATE opt.campaign_cfg SET fail_streak=0, breaker_until=NULL WHERE campaign_id=d.campaign_id;
  -- снимок ставки площадки: сборщик подтвердит его следующим чтением
  INSERT INTO opt.zone_net AS n (campaign_id, zone_id, enabled, coeff_raw, bid_mode)
    VALUES (d.campaign_id, d.unit_id, true, d.new_weight, 'cpc')
    ON CONFLICT (campaign_id, zone_id) DO UPDATE SET coeff_raw=excluded.coeff_raw, bid_mode='cpc', seen_at=now();
  RETURN 'applied';
END $$;

-- ===== 3. Суточный расчёт и общие проверки ====================================================================
-- CPC-кампания не ходит по CPM-нарастанию: её ставку ведёт cpc_bids
SELECT pg_temp.patch('opt.ramp(text)', $a$  IF c.max_cpm IS NULL OR c.bid_note IS NOT NULL OR c.paused_at IS NOT NULL OR opt.eff_mode(c)='off'$a$,
  $b$  IF opt.is_cpc(c.net_pay_model) OR c.max_cpm IS NULL OR c.bid_note IS NOT NULL OR c.paused_at IS NOT NULL OR opt.eff_mode(c)='off'$b$);
SELECT pg_temp.patch('opt.daily_run_017(text)', $a$  rp := opt.ramp(p_campaign);$a$, $b$  rp := coalesce(opt.ramp(p_campaign), opt.cpc_bids(p_campaign));$b$);

-- Kadam остаётся сетью без записи для отключения зон, но ставки площадок при CPC применяются
SELECT pg_temp.patch('opt.daily_run(text)', $a$  IF NOT opt.net_writable(net) AND res->>'status'='done' THEN
    UPDATE opt.outbox SET body = body || E'\n[только запись: автопилот не меняет настройки этой сети, решения не выполняются]'
     WHERE dedupe_key = 'run:'||p_campaign||':'||current_date;
  END IF;$a$,
  $b$  IF NOT opt.net_writable(net) AND net<>'kadam' AND res->>'status'='done' THEN
    UPDATE opt.outbox SET body = body || E'\n[только запись: автопилот не меняет настройки этой сети, решения не выполняются]'
     WHERE dedupe_key = 'run:'||p_campaign||':'||current_date;
  END IF;
  IF net='kadam' AND res->>'status'='done' THEN
    UPDATE opt.outbox SET body = body || E'\n[Kadam: отключение и возврат зон автопилот не выполняет (только запись)'||
      CASE WHEN (SELECT opt.eff_mode(x) FROM opt.campaign_cfg x WHERE x.campaign_id=p_campaign)='auto'
           THEN '; ставки площадок при оплате за клик применяются' ELSE ', ставки площадок при оплате за клик тоже только записываются' END||']'
     WHERE dedupe_key = 'run:'||p_campaign||':'||current_date;
  END IF;$b$);

-- Имена потолка и минимума в сообщениях очереди ставки кампании зависят от модели оплаты; для CPC добавлен минимум сети
SELECT pg_temp.patch('opt.claim_calls(int,text)', $a$      WHEN b.new_weight <= b.old_weight THEN NULL  -- снижение безопасно при любых условиях
      WHEN c.max_cpm IS NULL THEN 'потолок MAX_CPM убран'
      WHEN b.new_weight > c.max_cpm THEN format('выше потолка MAX_CPM %s',c.max_cpm)$a$,
  $b$      WHEN c.min_bid IS NOT NULL AND b.new_weight < c.min_bid THEN format('ниже минимума сети %s',c.min_bid)  -- сеть такую ставку не примет, снижать ниже тоже нельзя
      WHEN b.new_weight <= b.old_weight THEN NULL  -- снижение безопасно при любых условиях
      WHEN c.max_cpm IS NULL THEN format('потолок %s убран', opt.cap_var(c.network, c.net_pay_model))
      WHEN b.new_weight > c.max_cpm THEN format('выше потолка %s %s', opt.cap_var(c.network, c.net_pay_model), c.max_cpm)$b$);
SELECT pg_temp.patch('opt.enforce_cap(text)', $a$  UPDATE opt.decision SET status='expired', api_response='{"why":"потолок MAX_CPM снижен"}'$a$,
  $b$  UPDATE opt.decision SET status='expired', api_response=jsonb_build_object('why','потолок '||opt.cap_var(c.network,c.net_pay_model)||' снижен')$b$);
SELECT pg_temp.patch('opt.enforce_cap(text)', $a$format('Кампания %s: потолок MAX_CPM теперь $%s, опускаю ставку с $%s.',p_campaign,c.max_cpm,c.base_cpm)$a$,
  $b$format('Кампания %s: потолок %s теперь $%s, опускаю ставку с $%s.',p_campaign,opt.cap_var(c.network,c.net_pay_model),c.max_cpm,c.base_cpm)$b$);
-- ставку кампании Kadam автопилот не ведёт (у сети цена площадки, а не кампании): потолок кампании не её дело
SELECT pg_temp.patch('opt.enforce_cap(text)', $a$  IF opt.eff_mode(c)<>'auto' OR c.bid_note IS NOT NULL OR c.max_cpm IS NULL OR c.base_cpm <= c.max_cpm*1.005$a$,
  $b$  IF c.network='kadam' OR opt.eff_mode(c)<>'auto' OR c.bid_note IS NOT NULL OR c.max_cpm IS NULL OR c.base_cpm <= c.max_cpm*1.005$b$);

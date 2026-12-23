-- Вторая сеть: ReachEffect рядом с YouTarget. Логика решений общая, у сети свои только чтение, запись и единица управления.
-- Единица в ReachEffect: источник {subid}. Отключение: чёрный список, который автопилот ведёт отдельно для каждой кампании.
-- Коэффициентов ставки по источникам у сети нет, поэтому там только отключить, вернуть, перепроверить и ставка кампании.
SET search_path = opt, public;

ALTER TABLE campaign_cfg ADD CONSTRAINT campaign_cfg_network CHECK (network IN ('youtarget','reacheffect','other'));
-- номера кампаний в двух кабинетах могут совпасть, поэтому кампания 123 из ReachEffect хранится как re123
ALTER TABLE campaign_cfg ADD COLUMN net_id text GENERATED ALWAYS AS (regexp_replace(campaign_id,'^re','')) STORED;
ALTER TABLE campaign_cfg ADD COLUMN filter_id bigint;    -- чёрный список автопилота в кабинете; NULL = ещё не создан
ALTER TABLE campaign_cfg ADD COLUMN net_tz text;         -- по каким суткам сеть режет отчёт
ALTER TABLE campaign_cfg ADD COLUMN net_ad_type int;     -- тип рекламы: 11 = popunder
ALTER TABLE campaign_cfg ADD COLUMN net_ads bigint[];    -- объявления, на которых держится ставка кампании
ALTER TABLE campaign_cfg ADD COLUMN bid_note text;       -- почему ставкой кампании управлять нельзя; NULL = можно

CREATE FUNCTION net_name(p text) RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT CASE p WHEN 'reacheffect' THEN 'ReachEffect' ELSE 'YouTarget' END $$;
CREATE FUNCTION url_enc(p text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT coalesce(string_agg(CASE WHEN ch COLLATE "C" ~ '^[A-Za-z0-9._~-]$' THEN ch ELSE regexp_replace(upper(encode(convert_to(ch,'UTF8'),'hex')),'(..)','%\1','g') END,'' ORDER BY i),'')
  FROM regexp_split_to_table(p,'') WITH ORDINALITY u(ch,i)
$$;

-- Правка тела функции на месте. Не нашли, что менять, значит, база не та, на которую рассчитана миграция
CREATE FUNCTION pg_temp.patch(f text, a text, b text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE src text := pg_get_functiondef(f::regprocedure);
BEGIN
  IF position(a IN src)=0 THEN RAISE EXCEPTION '%: не найдено «%»', f, a; END IF;
  EXECUTE replace(src,a,b);
END $$;

-- ===== Настройки: обе сети одним вызовом ===================================================================
CREATE OR REPLACE FUNCTION sync_config(p jsonb) RETURNS int LANGUAGE plpgsql AS $$
DECLARE x record; id text; n int := 0; ov text; cpm float8; top float8; keep text[] := '{}';
  m text := coalesce(nullif(p->>'mode',''),'auto');
  tm float8 := coalesce(nullif(p->>'target_lead','')::float8, 0.69);
  tq float8 := coalesce(nullif(p->>'target_qual','')::float8, 2.78);
  ts float8 := coalesce(nullif(p->>'target_cac','')::float8, 100);
  mx float8 := coalesce(nullif(p->>'max_cac','')::float8, 200);
  ho int := coalesce(nullif(p->>'holdout_percent','')::int, 0);
BEGIN
  -- новая кампания подчиняется уже включённому рубильнику: make off и make shadow действуют и на неё
  SELECT min(override_mode) INTO ov FROM opt.campaign_cfg WHERE network<>'other' AND managed HAVING count(*)=count(override_mode) AND count(DISTINCT override_mode)=1;
  FOR x IN SELECT DISTINCT v.net, v.var, trim(i) AS i FROM (VALUES ('youtarget','YOUTARGET_CAMPAIGN_IDS',p->>'campaign_ids'),('reacheffect','REACHEFFECT_CAMPAIGN_IDS',p->>'re_campaign_ids')) v(net,var,ids),
           unnest(string_to_array(coalesce(v.ids,''),',')) i WHERE trim(i)<>'' ORDER BY 1 DESC,3 LOOP
    IF x.net='reacheffect' THEN x.i := regexp_replace(x.i,'^re',''); END IF;
    IF x.i !~ '^[0-9]+$' THEN RAISE EXCEPTION '%: "%" не похоже на ID кампании', x.var, x.i; END IF;
    id := CASE x.net WHEN 'reacheffect' THEN 're' ELSE '' END||x.i;
    cpm := coalesce(CASE WHEN x.net='reacheffect' THEN nullif(p->>'re_base_cpm','')::float8 END, nullif(p->>'base_cpm','')::float8, 1.5);
    -- потолок у каждой сети свой. ReachEffect хранит ставку в целых центах: лишние знаки вернулись бы другой ставкой
    top := CASE x.net WHEN 'reacheffect' THEN nullif(trunc(nullif(p->>'re_max_cpm','')::numeric,2),0)::float8 ELSE nullif(p->>'max_cpm','')::float8 END;
    INSERT INTO opt.campaign_cfg AS c (campaign_id,network,mode,target_msg,target_qual,target_sale,max_cac,base_cpm,holdout_percent,initial_msg,initial_qual,initial_cpm,override_mode,max_cpm,coeff_scale)
    VALUES (id,x.net,m,tm,tq,ts,mx,cpm,ho,tm,tq,cpm,ov,top,CASE x.net WHEN 'reacheffect' THEN 1 END)
    ON CONFLICT (campaign_id) DO UPDATE SET managed=true, max_cpm=top, mode=m, target_sale=ts, max_cac=mx, holdout_percent=ho,
      target_msg  = CASE WHEN c.initial_msg  IS DISTINCT FROM tm THEN tm ELSE c.target_msg END,
      target_qual = CASE WHEN c.initial_qual IS DISTINCT FROM tq THEN tq ELSE c.target_qual END,
      base_cpm    = CASE WHEN c.initial_cpm  IS DISTINCT FROM cpm THEN cpm ELSE c.base_cpm END,
      initial_msg=tm, initial_qual=tq, initial_cpm=cpm, updated_at=now();
    n := n+1; keep := keep||id;
  END LOOP;
  IF n = 0 THEN RAISE EXCEPTION 'YOUTARGET_CAMPAIGN_IDS и REACHEFFECT_CAMPAIGN_IDS пусты: автопилоту нечем управлять'; END IF;
  -- кампании, убранные из .env, выходят из управления; неотправленное по ним отменяется
  UPDATE opt.campaign_cfg SET mode='off', managed=false, updated_at=now() WHERE network<>'other' AND managed AND NOT campaign_id = ANY (keep);
  UPDATE opt.decision d SET status='expired', api_response=jsonb_build_object('why','кампания убрана из .env')
    FROM opt.campaign_cfg c WHERE c.campaign_id=d.campaign_id AND NOT c.managed AND d.status IN ('queued','waiting');
  RETURN n;
END $$;

-- ===== Чей это лид или визит ================================================================================
CREATE FUNCTION campaign_of(p_campaign text, p_zone text) RETURNS text LANGUAGE sql STABLE AS $$
  SELECT CASE
    WHEN k <> '' THEN coalesce(
      -- один номер в обоих кабинетах: зона YouTarget всегда вида «площадка:место», источник ReachEffect нет
      CASE WHEN p_zone <> '' AND p_zone !~ '^[0-9]+:' THEN (SELECT campaign_id FROM opt.campaign_cfg WHERE network='reacheffect' AND net_id=k) END,
      (SELECT campaign_id FROM opt.campaign_cfg WHERE network<>'other' AND campaign_id=k),
      (SELECT campaign_id FROM opt.campaign_cfg WHERE network='reacheffect' AND net_id=k))
    -- ID кампании не передан, но зона в формате YouTarget и кампания там одна: привязка однозначна. Источник ReachEffect так не узнать
    WHEN p_zone ~ '^[0-9]+:' THEN (SELECT CASE WHEN count(*)=1 THEN min(campaign_id) END FROM opt.campaign_cfg WHERE network='youtarget' AND mode<>'off') END
  FROM opt.clean_zone(p_campaign) k
$$;
SELECT pg_temp.patch('opt.ingest(text,text,text,timestamptz,text,text,timestamptz,numeric)', $a$  SELECT campaign_id INTO camp FROM opt.campaign_cfg WHERE campaign_id=trim(p_campaign);
  -- ID кампании не передан, но зона в формате YouTarget и кампания одна: привязка однозначна
  IF camp IS NULL AND coalesce(trim(p_campaign),'')='' AND z ~ '^[0-9]+:' THEN
    SELECT CASE WHEN count(*)=1 THEN min(campaign_id) END INTO only_one FROM opt.campaign_cfg WHERE network='youtarget' AND mode<>'off';
    camp := only_one;
  END IF;$a$, '  camp := opt.campaign_of(p_campaign, z);');
SELECT pg_temp.patch('opt.ingest(text,text,text,timestamptz,text,text,timestamptz,numeric)', ' z text; only_one text;', ' z text;');
SELECT pg_temp.patch('opt.load_visits(text,date,jsonb,text,text)', $a$  FROM jsonb_array_elements(p->'rows') x, opt.clean_zone(x->>p_zone_col) z, opt.clean_zone(x->>p_camp_col) k
  -- та же привязка, что у лидов: по ID кампании, а без него по виду зоны, если кампания одна
  WHERE p_camp_col IS NULL OR k=p_campaign OR (k='' AND solo AND z ~ '^[0-9]+:') GROUP BY z;$a$, $b$  FROM jsonb_array_elements(p->'rows') x, opt.clean_zone(x->>p_zone_col) z
  WHERE p_camp_col IS NULL OR opt.campaign_of(x->>p_camp_col, z)=p_campaign GROUP BY z;  -- та же привязка, что у лидов$b$);
SELECT pg_temp.patch('opt.load_visits(text,date,jsonb,text,text)', $a$  SELECT count(*)=1 INTO solo FROM opt.campaign_cfg WHERE network='youtarget' AND mode<>'off';
$a$, '');
SELECT pg_temp.patch('opt.load_visits(text,date,jsonb,text,text)', ' why text; solo boolean;', ' why text;');

-- ===== Сбор из ReachEffect ==================================================================================
-- Отчёт за один день по источникам. Показы без номера источника хранятся зоной '': деньги учтены, решений по ней нет
CREATE FUNCTION load_re_spend(p_campaign text, p_day date, p jsonb) RETURNS int LANGUAGE plpgsql AS $$
DECLARE n int; num text := '^[0-9]+([.][0-9]+)?$'; blank float8; whole float8;
BEGIN
  IF NOT p ? 'rows' OR jsonb_typeof(p->'rows') NOT IN ('array','null') THEN RAISE EXCEPTION 'ReachEffect: неожиданный ответ %', left(p::text,300); END IF;
  INSERT INTO opt.zone_spend(campaign_id,zone_id,stat_date,impressions,spend)
  SELECT p_campaign, trim(coalesce(x->>'subid','')), p_day, sum(greatest((x->>'views')::numeric,0))::bigint, sum(greatest((x->>'paid')::numeric,0))
  FROM jsonb_array_elements(CASE jsonb_typeof(p->'rows') WHEN 'array' THEN p->'rows' ELSE '[]' END) x GROUP BY 2
  ON CONFLICT (campaign_id,zone_id,stat_date) DO UPDATE SET impressions=excluded.impressions, spend=excluded.spend, loaded_at=now();
  GET DIAGNOSTICS n = ROW_COUNT;
  UPDATE opt.campaign_cfg SET net_tz=p->>'timezone' WHERE campaign_id=p_campaign AND net_tz IS DISTINCT FROM p->>'timezone' AND EXISTS (SELECT 1 FROM pg_timezone_names WHERE name=p->>'timezone');
  IF p->'totals'->>'paid' ~ num THEN
    INSERT INTO opt.campaign_spend(campaign_id,stat_date,spend) VALUES (p_campaign,p_day,(p->'totals'->>'paid')::numeric)
    ON CONFLICT (campaign_id,stat_date) DO UPDATE SET spend=excluded.spend, loaded_at=now();
  END IF;
  SELECT sum(spend) FILTER (WHERE zone_id=''), sum(spend) INTO blank, whole FROM opt.zone_spend WHERE campaign_id=p_campaign AND stat_date >= current_date-7;
  IF blank > 0 THEN
    INSERT INTO opt.zone_state(campaign_id,zone_id,locked,lock_reason) VALUES (p_campaign,'',true,'no_source') ON CONFLICT DO NOTHING;
    IF whole >= 5 AND blank >= 0.3*whole THEN PERFORM opt.notify('warn','nosource:'||p_campaign||':'||to_char(current_date,'IYYY-IW'),
      format('Кампания %s: %s%% расхода за неделю идёт без номера источника. Такие показы отключить нельзя, на них автопилот не влияет.',p_campaign,round((100*blank/whole)::numeric))); END IF;
  END IF;
  RETURN n;
END $$;

-- За какие дни спрашивать отчёт. Сутки у сети свои: после полуночи в Москве там ещё вчера, а завтрашнего дня в отчёте нет
CREATE FUNCTION re_days() RETURNS TABLE (campaign_id text, net_id text, day text) LANGUAGE sql STABLE AS $$
  SELECT c.campaign_id, c.net_id, to_char((now() AT TIME ZONE coalesce(c.net_tz,'Europe/Amsterdam'))::date - g, 'YYYY-MM-DD')
  FROM opt.campaign_cfg c, generate_series(0, CASE WHEN c.spend_loaded_at IS NULL THEN 29 ELSE 3 END) g WHERE c.network='reacheffect' AND c.mode<>'off' ORDER BY 1,3
$$;

-- Состояние источников в кабинете: в чёрном списке = отключён. Те же строки, что у YouTarget, поэтому ручные правки ловит тот же код
CREATE FUNCTION re_net(p_campaign text, p_items text[]) RETURNS void LANGUAGE sql AS $$
  INSERT INTO opt.zone_net(campaign_id,zone_id,enabled,coeff_raw,bid_mode)
  SELECT p_campaign, z, NOT z = ANY (p_items), 1, 'percent' FROM (SELECT DISTINCT zone_id AS z FROM opt.zone_spend WHERE campaign_id=p_campaign AND zone_id<>'') q
  ON CONFLICT (campaign_id,zone_id) DO UPDATE SET enabled=excluded.enabled, coeff_raw=1, bid_mode='percent', seen_at=now();
  UPDATE opt.campaign_cfg SET net_editable=true, net_lock_reason=NULL WHERE campaign_id=p_campaign;
$$;
-- Наш ли это список и действует ли он только там, где надо. NULL = всё в порядке
CREATE FUNCTION re_list_bad(c opt.campaign_cfg, p jsonb) RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE
    WHEN NOT coalesce(p ? 'id',false) OR coalesce(jsonb_typeof(p->'items'),'null') NOT IN ('array','null') THEN 'чёрный список не читается'
    WHEN (p->>'is_active') = 'false' THEN format('чёрный список «%s» выключен в кабинете',p->>'name')
    -- без привязки к кампании список блокирует источники во всём кабинете: в такой не пишем
    WHEN coalesce(p->>'ad_type','0')='0' OR p->>'applies_to' IN ('all_campaigns','all_campaigns_of_ad_type') OR NOT EXISTS (
      SELECT 1 FROM jsonb_array_elements_text(CASE jsonb_typeof(p->'campaign_ids') WHEN 'array' THEN p->'campaign_ids' ELSE '[]' END) i WHERE i=c.net_id) THEN format('чёрный список «%s» привязан не к этой кампании',p->>'name') END
$$;
CREATE FUNCTION re_items(p jsonb) RETURNS text[] LANGUAGE sql IMMUTABLE AS $$
  SELECT coalesce(array_agg(i),'{}') FROM (SELECT jsonb_array_elements_text(CASE jsonb_typeof(p->'items') WHEN 'array' THEN p->'items' ELSE '[]' END) AS i
    UNION SELECT jsonb_array_elements_text(CASE jsonb_typeof(p->'items_decoded') WHEN 'array' THEN p->'items_decoded' ELSE '[]' END)) q
$$;
CREATE FUNCTION re_list_name(c opt.campaign_cfg) RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT 'zone-autopilot '||c.net_id $$;

-- Номер нашего списка среди всех списков кабинета; '' = его нет
CREATE FUNCTION find_list(p_campaign text, p jsonb) RETURNS text LANGUAGE plpgsql AS $$
DECLARE c opt.campaign_cfg; f bigint; was int;
BEGIN
  SELECT * INTO STRICT c FROM opt.campaign_cfg WHERE campaign_id=p_campaign FOR UPDATE;
  IF NOT coalesce(p ? 'data',false) OR jsonb_typeof(p->'data') NOT IN ('array','null') THEN RETURN coalesce(c.filter_id::text,''); END IF;  -- не прочитали: ничего не выдумываем
  SELECT (x->>'id')::bigint INTO f FROM jsonb_array_elements(CASE jsonb_typeof(p->'data') WHEN 'array' THEN p->'data' ELSE '[]' END) x
    WHERE x->>'type'='subid_excl' AND (x->>'id'=c.filter_id::text OR x->>'name'=opt.re_list_name(c)) ORDER BY (x->>'id'=c.filter_id::text) DESC NULLS LAST LIMIT 1;
  UPDATE opt.campaign_cfg SET filter_id=f WHERE campaign_id=p_campaign;
  IF f IS NULL THEN
    IF c.filter_id IS NOT NULL THEN  -- список удалил человек: источники снова работают, и это его решение
      SELECT count(*) INTO was FROM opt.zone_state WHERE campaign_id=p_campaign AND state='killed';
      PERFORM opt.notify('alert','list_gone:'||p_campaign||':'||c.filter_id, format('Кампания %s: чёрный список автопилота удалён в кабинете, отключённых источников в нём было %s. Считаю это ручным включением и их больше не трогаю. Для новых отключений создам новый список.',p_campaign,was));
    END IF;
    PERFORM opt.re_net(p_campaign,'{}');
  END IF;
  RETURN coalesce(f::text,'');
END $$;
CREATE FUNCTION load_list(p_campaign text, p jsonb) RETURNS text LANGUAGE plpgsql AS $$
DECLARE c opt.campaign_cfg; bad text;
BEGIN
  SELECT * INTO STRICT c FROM opt.campaign_cfg WHERE campaign_id=p_campaign FOR UPDATE;
  bad := opt.re_list_bad(c,p);
  -- список выключен: отметки источников не меняем. Включат обратно, и всё продолжится с того же места
  IF bad IS NOT NULL THEN UPDATE opt.campaign_cfg SET net_editable=false, net_lock_reason=bad WHERE campaign_id=p_campaign; RETURN bad; END IF;
  PERFORM opt.re_net(p_campaign, opt.re_items(p));
  RETURN 'ok';
END $$;

-- Ставка кампании в ReachEffect живёт в объявлениях. Управляем ею, только если у всех работающих она одна
CREATE FUNCTION re_bid(p jsonb, OUT cost float8, OUT ads bigint[], OUT note text) LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE lo float8;
BEGIN
  SELECT min(b), max(b), array_agg(i ORDER BY i) INTO lo, cost, ads FROM (
    SELECT (x->>'id')::bigint AS i, (x->>'bid_amount')::float8 AS b FROM jsonb_array_elements(CASE jsonb_typeof(p->'data') WHEN 'array' THEN p->'data' ELSE '[]' END) x
    WHERE x->>'isactive' IN ('true','1') AND coalesce(x->>'is_deleted','false') NOT IN ('true','1') AND x->>'bid_amount' ~ '^[0-9]+([.][0-9]+)?$') q WHERE b > 0;
  note := CASE WHEN coalesce(p->'meta'->>'last_page','1') NOT IN ('0','1') THEN 'объявлений больше 100' WHEN cost IS NULL THEN 'нет работающих объявлений со ставкой'
               WHEN cost > lo*1.005 THEN format('у объявлений разные ставки, от %s до %s',lo,cost) END;
  IF note IS NOT NULL THEN cost := NULL; ads := NULL; END IF;
END $$;
CREATE FUNCTION re_running(p jsonb) RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN jsonb_typeof(p->'is_paused')='boolean' THEN NOT (p->>'is_paused')::boolean AND coalesce((p->>'is_active')::boolean,true) AND NOT coalesce((p->>'is_deleted')::boolean,false) END
$$;
CREATE FUNCTION load_re_campaign(p_campaign text, p_card jsonb, p_ads jsonb) RETURNS void LANGUAGE plpgsql AS $$
DECLARE c opt.campaign_cfg; b_cost float8; b_ads bigint[]; b_note text;
BEGIN
  SELECT * INTO STRICT c FROM opt.campaign_cfg WHERE campaign_id=p_campaign;
  IF opt.re_running(p_card) IS NOT NULL THEN
    UPDATE opt.campaign_cfg SET net_ad_type=coalesce((p_card->>'ad_type')::int,net_ad_type) WHERE campaign_id=p_campaign;
    PERFORM opt.load_limits(p_campaign, jsonb_build_object('limit_money_day', CASE WHEN p_card->>'use_daily_budget'='true' THEN p_card->>'daily_budget' ELSE '0' END));
    IF p_card->>'selling_type' <> '1' THEN PERFORM opt.notify('alert','optim:'||p_campaign||':'||current_date,
      format('Кампания %s: оплата не по CPM (тип %s). Автопилот рассчитан на CPM, поменяйте оплату в кабинете.',p_campaign,p_card->>'selling_type')); END IF;
  END IF;
  IF jsonb_typeof(p_ads->'data') IN ('array','null') THEN
    SELECT cost, ads, note INTO b_cost, b_ads, b_note FROM opt.re_bid(p_ads);
    UPDATE opt.campaign_cfg SET bid_note=b_note, net_ads=b_ads WHERE campaign_id=p_campaign;
    IF b_note IS NOT NULL AND c.max_cpm IS NOT NULL THEN PERFORM opt.notify('warn','bid_note:'||p_campaign||':'||to_char(current_date,'IYYY-IW'),
      format('Кампания %s: ставку не меняю, %s. Источники чищу как обычно.',p_campaign,b_note)); END IF;
  END IF;
  PERFORM opt.load_campaign(p_campaign, jsonb_strip_nulls(jsonb_build_object('cost',b_cost,'is_running',opt.re_running(p_card))));
END $$;
SELECT pg_temp.patch('opt.load_campaign(text,jsonb)', $a$format('Кампания %s: ставка в кабинете %s сильно отличается от BASE_CPM %s. Проверьте валюту; пока считаю по BASE_CPM.',p_campaign,cost,c.base_cpm)$a$,
  $b$format('Кампания %s: ставка в кабинете %s сильно отличается от %s %s. Проверьте валюту; пока считаю по значению из .env.',p_campaign,cost,CASE c.network WHEN 'reacheffect' THEN 'REACHEFFECT_BASE_CPM' ELSE 'BASE_CPM' END,c.base_cpm)$b$);

-- ===== Решения ==============================================================================================
-- Часть источников ReachEffect приходит без номера и в расходе, и в лидах: это не поломка ссылки. Порог опускается вместе с их долей
SELECT pg_temp.patch('opt.health(text)', $a$        AND e.type='message' AND k.clicked_at >= current_date-3)::float8 AS match_rate),$a$, $b$        AND e.type='message' AND k.clicked_at >= current_date-3)::float8 AS match_rate,
    coalesce((SELECT sum(spend) FILTER (WHERE zone_id<>'')/nullif(sum(spend),0) FROM opt.zone_spend WHERE campaign_id=p_campaign AND stat_date >= current_date-3),1)::float8 AS named),$b$);
SELECT pg_temp.patch('opt.health(text)', 'coalesce(match_rate >= 0.9, true) AS matched', 'coalesce(match_rate >= CASE WHEN named >= 0.99 THEN 0.9 ELSE 0.5*named END, true) AS matched');
-- у ReachEffect нет ставки по источнику: решений о коэффициентах не выписываем
SELECT pg_temp.patch('opt.decide(text)', 'IF c.coeff_scale IS NOT NULL THEN', $b$IF c.coeff_scale IS NOT NULL AND c.network='youtarget' THEN$b$);
SELECT pg_temp.patch('opt.daily_run(text)', 'проверьте {zone_id} в ссылке и сам трекер', 'проверьте макрос зоны в ссылке и сам трекер');
SELECT pg_temp.patch('opt.ramp(text)', 'IF c.max_cpm IS NULL OR c.paused_at IS NOT NULL', 'IF c.max_cpm IS NULL OR c.bid_note IS NOT NULL OR c.paused_at IS NOT NULL');
SELECT pg_temp.patch('opt.ramp(text)', 'c.base_cpm*c.target_msg/s.cost_per_lead_7d)::numeric,3);', $b$c.base_cpm*c.target_msg/s.cost_per_lead_7d)::numeric,CASE c.network WHEN 'reacheffect' THEN 2 ELSE 3 END);$b$);
SELECT pg_temp.patch('opt.enforce_cap(text)', $a$IF opt.eff_mode(c)<>'auto' OR c.max_cpm IS NULL$a$, $b$IF opt.eff_mode(c)<>'auto' OR c.bid_note IS NOT NULL OR c.max_cpm IS NULL$b$);

-- ===== Применение ===========================================================================================
-- Очередь у каждой сети своя: ключи и адреса разные. Ответ в том же виде, что раньше
DROP FUNCTION claim_calls(int);
CREATE FUNCTION claim_calls(p_limit int DEFAULT 100, p_network text DEFAULT 'youtarget')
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
      WHEN c.bid_note IS NOT NULL THEN c.bid_note
      WHEN c.network='reacheffect' AND c.net_ads IS NULL THEN 'объявления ещё не прочитаны'  -- без их номеров ставка легла бы на все подряд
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
  -- списка ещё нет, значит, источник никто не блокировал и возвращать нечего
  UPDATE opt.decision d SET status='expired', api_response=jsonb_build_object('why','чёрного списка нет, источник и так включён')
    FROM opt.campaign_cfg c WHERE c.campaign_id=d.campaign_id AND c.network='reacheffect' AND c.filter_id IS NULL AND d.status='queued' AND d.level='zone' AND d.action IN ('restore','retest');
  -- #7: чужая отправка завершилась, откат можно ставить в очередь
  UPDATE opt.decision d SET status='queued' WHERE d.status='waiting'
    AND NOT EXISTS (SELECT 1 FROM opt.decision x WHERE x.campaign_id=d.campaign_id AND x.level=d.level AND x.unit_id=d.unit_id AND x.status IN ('queued','sending'));
  RETURN QUERY
  WITH q AS (
    SELECT d.*, c.coeff_scale, c.canary_coeff,
           -- первая запись создаёт чёрный список, поэтому без него она всегда одна
           c.canary_filter AND (c.network='youtarget' OR c.filter_id IS NOT NULL) AS canary_filter,
           d.action IN ('kill','restore','retest') AS f, d.action IN ('weight','retest') AND c.network='youtarget' AS w,
           -- #2: у пробной записи своя очередь. Перепроверка (retest) пробной не бывает и место не занимает
           row_number() OVER (PARTITION BY d.campaign_id, d.level, CASE WHEN d.action='retest' AND c.network='youtarget' THEN 'r' WHEN d.action IN ('kill','restore','retest') THEN 'f' ELSE 'w' END ORDER BY d.id) AS n,
           -- пробная запись этого вида уже в пути: ждём её подтверждения
           EXISTS (SELECT 1 FROM opt.decision x WHERE x.campaign_id=d.campaign_id AND x.level='zone' AND x.status='sending' AND x.action IN ('kill','restore','retest')) AS f_busy,
           EXISTS (SELECT 1 FROM opt.decision x WHERE x.campaign_id=d.campaign_id AND x.level='zone' AND x.status='sending' AND x.action IN ('weight','retest')) AS w_busy
    FROM opt.decision d JOIN opt.campaign_cfg c USING (campaign_id)
    WHERE d.status='queued' AND opt.eff_mode(c)='auto' AND c.network=p_network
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
         CASE WHEN c.network='reacheffect' THEN CASE
             WHEN u.action='bid' THEN '/campaigns/ron/'||c.net_id||'/ads?per_page=100'
             WHEN u.level='campaign' THEN '/campaigns/ron/'||c.net_id
             WHEN c.filter_id IS NOT NULL THEN '/filters/subid_excl/'||c.filter_id END  -- NULL: номер нового списка будет в ответе на запись
           WHEN u.level='campaign' THEN '/campaigns/'||u.campaign_id
           ELSE format('/selective_coeffs?campaign_id=%s&date_from=%s&date_to=%s&currency_num=840&per_page=100&search_term=%s',
                       u.campaign_id, current_date-29, current_date, replace(u.unit_id,':','%3A')) END
  FROM upd u JOIN opt.campaign_cfg c USING (campaign_id)
  CROSS JOIN LATERAL (
    SELECT 1, 'PUT', '/selective_coeffs', jsonb_build_object('campaign_id',u.campaign_id::bigint,'zone_id',u.unit_id,'mode','percent','coeff',u.new_weight*c.coeff_scale)
      WHERE c.network='youtarget' AND u.action IN ('weight','retest')
    UNION ALL SELECT 2, 'PUT', '/selective_coeffs/filter', jsonb_build_object('campaign_id',u.campaign_id::bigint,'zone_id',u.unit_id,'enabled',u.action<>'kill')
      WHERE c.network='youtarget' AND u.action IN ('kill','restore','retest')
    UNION ALL SELECT 1, 'PUT', '/campaigns/'||u.campaign_id||'/cost_update', jsonb_build_object('cost',u.new_weight) WHERE c.network='youtarget' AND u.action='bid'
    UNION ALL SELECT 1, 'POST', '/campaigns/batch/status', jsonb_build_object('ids',jsonb_build_array(u.campaign_id::bigint),'status',CASE u.action WHEN 'pause' THEN 'stop' ELSE 'start' END)
      WHERE c.network='youtarget' AND u.action IN ('pause','resume')
    -- ReachEffect: ad_type и campaign_ids обязательны, без них список заблокировал бы источник во всех кампаниях кабинета
    UNION ALL SELECT 1, 'POST', '/filters', jsonb_build_object('type','subid_excl','name',opt.re_list_name(c),'ad_type',coalesce(c.net_ad_type,11),'campaign_type','ron','campaign_ids',jsonb_build_array(c.net_id::bigint),'items',jsonb_build_array(u.unit_id))
      WHERE c.network='reacheffect' AND u.action='kill' AND c.filter_id IS NULL
    UNION ALL SELECT 1, 'POST', '/filters/subid_excl/'||c.filter_id||'/items', jsonb_build_object('items',jsonb_build_array(u.unit_id))
      WHERE c.network='reacheffect' AND u.action='kill' AND c.filter_id IS NOT NULL
    UNION ALL SELECT 1, 'DELETE', '/filters/subid_excl/'||c.filter_id||'/items/'||opt.url_enc(u.unit_id), '{}'::jsonb
      WHERE c.network='reacheffect' AND u.action IN ('restore','retest') AND c.filter_id IS NOT NULL
    -- только объявления, на которых ставка уже стоит: «всем» включило бы и те, что остановлены нулевой ставкой
    UNION ALL SELECT 1, 'PATCH', '/campaigns/ron/'||c.net_id||'/bids', jsonb_build_object('mode','set','value',u.new_weight,'ad_ids',to_jsonb(c.net_ads))
      WHERE c.network='reacheffect' AND u.action='bid'
    UNION ALL SELECT 1, 'PATCH', '/campaigns/ron/'||c.net_id||'/active', jsonb_build_object('active',u.action='resume')
      WHERE c.network='reacheffect' AND u.action IN ('pause','resume')
  ) k(seq,method,path,body)
  ORDER BY u.level, u.id, k.seq;
END $$;

-- Ответ ReachEffect в том виде, в каком finish_decision проверяет YouTarget
CREATE FUNCTION re_shape(c opt.campaign_cfg, d opt.decision, p jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE r jsonb := '{}'; b float8; bad text;
BEGIN
  IF d.action='bid' THEN SELECT cost INTO b FROM opt.re_bid(p); r := jsonb_strip_nulls(jsonb_build_object('cost',b));
  ELSIF d.level='campaign' THEN
    IF d.action='resume' AND p->>'pending_state'='3' THEN  -- сеть сама проверяет запуск: команда принята, повторять её незачем
      PERFORM opt.notify('info','review:'||c.campaign_id||':'||current_date, format('Кампания %s: запуск отправлен, ReachEffect проверяет его вручную. Показы пойдут после проверки.',c.campaign_id));
      r := '{"is_running":true}';
    ELSE r := jsonb_strip_nulls(jsonb_build_object('is_running',opt.re_running(p))); END IF;
  ELSE
    bad := opt.re_list_bad(c,p);
    IF bad IS NOT NULL THEN r := jsonb_build_object('why',bad);
    ELSE r := jsonb_build_object('list',p->'id','items',jsonb_build_array(jsonb_build_object('zone_id',d.unit_id,'enabled',NOT d.unit_id = ANY (opt.re_items(p)),'coeff',1))); END IF;
  END IF;
  RETURN r || CASE WHEN p ? 'reply' THEN jsonb_build_object('reply',p->'reply') ELSE '{}' END;
END $$;
SELECT pg_temp.patch('opt.finish_decision(bigint,int[],jsonb)', '  ok := coalesce(array_length(p_codes,1),0) > 0', $b$  IF c.network='reacheffect' THEN
    p_verify := opt.re_shape(c,d,coalesce(p_verify,'{}'));
    IF d.action IN ('restore','retest') THEN p_codes := array_replace(p_codes,404,200); END IF;  -- источника в списке уже нет: этого и добивались
  END IF;
  ok := coalesce(array_length(p_codes,1),0) > 0$b$);
SELECT pg_temp.patch('opt.finish_decision(bigint,int[],jsonb)', $a$coalesce(array_to_string(p_codes,',','нет ответа'),'нет ответа');$a$, $b$coalesce(array_to_string(p_codes,',','нет ответа'),'нет ответа')||coalesce(': '||left(nullif(p_verify->>'reply',''),200),'');
  ELSIF c.network='reacheffect' AND p_verify ? 'why' THEN ok := false; why := p_verify->>'why';$b$);
SELECT pg_temp.patch('opt.finish_decision(bigint,int[],jsonb)', $a$  UPDATE opt.campaign_cfg SET fail_streak=0, breaker_until=NULL,$a$, $b$  UPDATE opt.campaign_cfg SET fail_streak=0, breaker_until=NULL,
    filter_id   = CASE WHEN network='reacheffect' AND p_verify ? 'list' THEN (p_verify->>'list')::bigint ELSE filter_id END,$b$);

-- ===== Обе сети в общих местах ==============================================================================
CREATE OR REPLACE FUNCTION mark_events_loaded() RETURNS void LANGUAGE sql AS $$
  UPDATE opt.campaign_cfg SET events_loaded_at=now() WHERE network<>'other';
  SELECT opt.auto_quality_through(campaign_id) FROM opt.campaign_cfg WHERE network<>'other';
$$;
SELECT pg_temp.patch('opt.run_all()', $a$x.network='youtarget'$a$, $b$x.network<>'other'$b$);
SELECT pg_temp.patch('opt.set_override(text)', $a$network='youtarget'$a$, $b$network<>'other'$b$);
SELECT pg_temp.patch('opt.watchdog()', $a$network='youtarget'$a$, $b$network<>'other'$b$);
SELECT pg_temp.patch('opt.watchdog()', '(YouTarget: %s, Keitaro: %s).'',c.campaign_id,', '(%s: %s, Keitaro: %s).'',c.campaign_id,opt.net_name(c.network),');
SELECT pg_temp.patch('opt.watchdog()', $a$format('Кампания %s: YouTarget запрещает менять зоны (%s). Выключите автоправила и оптимизацию.',c.campaign_id,coalesce(c.net_lock_reason,'причина не указана'))$a$,
  $b$format(CASE c.network WHEN 'reacheffect' THEN 'Кампания %s: источники не отключаю, %s. Верните список в прежний вид.' ELSE 'Кампания %s: YouTarget запрещает менять зоны (%s). Выключите автоправила и оптимизацию.' END,c.campaign_id,coalesce(c.net_lock_reason,'причина не указана'))$b$);
CREATE OR REPLACE VIEW v_campaign_status AS
WITH a AS (
  SELECT c.*,
    (SELECT coalesce(sum(spend),0)::float8 FROM opt.v_day_spend s WHERE s.campaign_id=c.campaign_id
       AND s.stat_date >= current_date-c.lookback_days AND s.stat_date < current_date-c.sale_lag_days AND s.stat_date <= c.quality_through) AS spend_matured,
    (SELECT count(DISTINCT e.subid) FROM opt.event e JOIN opt.click k USING (subid) WHERE k.campaign_id=c.campaign_id AND e.type='sale'
       AND k.clicked_at >= current_date-c.lookback_days) AS sales,
    (SELECT coalesce(sum(spend),0)::float8 FROM opt.v_day_spend s WHERE s.campaign_id=c.campaign_id
       AND s.stat_date >= current_date-c.lookback_days AND s.stat_date < current_date) AS spend,
    (SELECT coalesce(sum(spend),0)::float8 FROM opt.v_day_spend s WHERE s.campaign_id=c.campaign_id
       AND s.stat_date >= current_date-7 AND s.stat_date < current_date) AS spend_7d,
    (SELECT min(stat_date) FROM opt.v_day_spend s WHERE s.campaign_id=c.campaign_id AND s.spend>0) AS first_day,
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
FROM a WHERE network<>'other';

-- CREATE OR REPLACE сбрасывает настройки функций: возвращаем защиту от вложенных циклов из 010
DO $$ DECLARE f text; BEGIN
  FOR f IN SELECT p.oid::regprocedure FROM pg_proc p WHERE p.pronamespace='opt'::regnamespace AND (p.prosrc ~ 'v_zone' OR p.proname IN ('daily_run','run_all','ramp','pace_test','pace_guard','usual_leads','watchdog')) LOOP
    EXECUTE 'ALTER FUNCTION '||f||' SET enable_nestloop = off'; EXECUTE 'ALTER FUNCTION '||f||' SET jit = off';
  END LOOP;
END $$;

-- 020: три пункта проверки от 29.12.2026, оставленные после 019. Таблицы не меняются.
-- 1. Токен TrafficStars: поздняя запись не затирает свежую пару. 2. Коэффициент зоны перечитывается перед записью.
-- 3. Ошибка чисел в отчёте YouTarget называет кампанию и зону.
SET search_path = opt, public;

-- Правка тела функции на месте. pg_temp живёт до конца сеанса, поэтому определяется в каждой миграции заново
CREATE FUNCTION pg_temp.patch(f text, a text, b text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE src text := pg_get_functiondef(f::regprocedure);
BEGIN
  IF position(a IN src)=0 THEN RAISE EXCEPTION '%: не найдено «%»', f, a; END IF;
  EXECUTE replace(src,a,b);
END $$;

-- ===== 1. Токен TrafficStars: поздняя запись не затирает свежую ==========================================
-- Refresh token ротирует при каждом обновлении. Расписание и «Запустить сейчас» прочитали один токен и оба обновили его.
-- Второй записывает результат позже первого и затирал бы уже сохранённую пару, после чего сбор падает до новой правки .env.
-- Теперь запись проходит, если с момента чтения токен в базе не менялся или его сменили в .env. Иначе в базе остаётся
-- свежая пара, и её access_token возвращается вызывающему. Шестой аргумент = refresh token, которым пользовались
DROP FUNCTION opt.save_net_token(text, text, text, int, text);
CREATE FUNCTION save_net_token(p_network text, p_access text, p_refresh text, p_expires_in int, p_env_refresh text, p_used_refresh text DEFAULT NULL)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE
  ttl int := greatest(coalesce(p_expires_in, 3600), 60);
  -- сеть не прислала новый refresh token: годится тот, которым только что обновляли, и только потом токен из .env
  rt  text := coalesce(nullif(p_refresh,''), nullif(p_used_refresh,''), nullif(p_env_refresh,''));
  h   text := md5(coalesce(p_env_refresh,''));
BEGIN
  IF coalesce(p_access,'') = '' THEN RAISE EXCEPTION '%: пустой access_token', p_network; END IF;
  IF rt IS NULL THEN RAISE EXCEPTION '%: пустой refresh_token', p_network; END IF;
  INSERT INTO opt.net_token(network, access_token, refresh_token, expires_at, seed_hash, updated_at)
  VALUES (p_network, p_access, rt, now() + make_interval(secs => ttl), h, now())
  ON CONFLICT (network) DO UPDATE SET
    access_token  = excluded.access_token,
    refresh_token = excluded.refresh_token,
    expires_at    = excluded.expires_at,
    seed_hash     = excluded.seed_hash,
    updated_at    = now()
  WHERE p_used_refresh IS NULL                          -- вызывающий не сказал, каким токеном обновлял: пишем как раньше
     OR opt.net_token.seed_hash IS DISTINCT FROM h      -- токен сменили в .env: кэш устарел целиком
     OR opt.net_token.refresh_token = p_used_refresh;   -- с момента чтения токен в базе никто не менял
  IF NOT FOUND THEN
    -- кто-то обновил токен после нас: его пара свежее, возвращаем её
    SELECT access_token INTO p_access FROM opt.net_token WHERE network=p_network;
  END IF;
  RETURN p_access;
END $$;

-- ===== 2. Коэффициент зоны: правку человека не затираем ================================================
-- Ставку кампании «40 Автопилот» перечитывает перед записью (узлы «Ставка в кабинете», «Обновить ставку»). Для коэффициента
-- зоны такого чтения не было: решение, рассчитанное по часовому снимку, могло затереть коэффициент, который человек
-- поменял после снимка. Теперь воркфлоу перед записью перечитывает зоны с решениями, а claim_calls закрывает решение,
-- если свежий снимок показывает ставку, которая не совпадает ни с исходной, ни с целевой.
CREATE FUNCTION load_zone_coeff(p_campaign text, p jsonb) RETURNS int LANGUAGE plpgsql AS $$
DECLARE n int; bad record;
BEGIN
  -- в ответе чужой текст (ошибка кабинета, сбой сети): в сообщение идут только ключи, не значения
  IF jsonb_typeof(p->'items') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'YouTarget: кампания %: неожиданный ответ чтения зон (ключи: %)', p_campaign,
      coalesce((SELECT string_agg(k, ',') FROM jsonb_object_keys(CASE WHEN jsonb_typeof(p)='object' THEN p ELSE '{}'::jsonb END) k), 'нет'); END IF;
  SELECT x->>'zone_id' AS z, x->>'enabled' AS e, x->>'coeff' AS k INTO bad
    FROM jsonb_array_elements(p->'items') x WHERE coalesce(x->>'zone_id','')<>''
      AND (NOT coalesce(pg_input_is_valid(x->>'enabled', 'boolean'), false)
        OR ((x->>'coeff') IS NOT NULL AND NOT pg_input_is_valid(x->>'coeff', 'double precision')))
    LIMIT 1;
  IF FOUND THEN RAISE EXCEPTION 'YouTarget: кампания %: у зоны % поле не того типа (enabled="%", coeff="%")', p_campaign, bad.z, bad.e, bad.k; END IF;
  -- расход не трогаем: выборочное чтение возвращает показы и расход за произвольный период
  INSERT INTO opt.zone_net AS z (campaign_id, zone_id, enabled, coeff_raw, bid_mode)
  SELECT p_campaign, x->>'zone_id', (x->>'enabled')::boolean, (x->>'coeff')::float8, coalesce(x->>'mode','percent')
  FROM jsonb_array_elements(p->'items') x WHERE coalesce(x->>'zone_id','')<>''
  ON CONFLICT (campaign_id,zone_id) DO UPDATE SET enabled=excluded.enabled, coeff_raw=excluded.coeff_raw, bid_mode=excluded.bid_mode, seen_at=now();
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END $$;

SELECT pg_temp.patch('opt.claim_calls(int,text)', $a$  RETURN QUERY
  WITH q AS (
    SELECT d.*, c.coeff_scale, c.canary_coeff,$a$,
  $b$  -- коэффициент зоны меняет и человек. Свежий снимок (часовой сбор или чтение перед записью) показывает ставку,
  -- которая не совпадает ни с исходной, ни с целевой: запись затёрла бы правку. Совпадение с целевой = наша же прошедшая запись.
  -- Снимок старше решения правку не видел. Правило действует для зон с коэффициентом в процентах: у остальных
  -- единицы другие, и сравнение с old_weight было бы ложным
  UPDATE opt.decision d SET status='expired',
         api_response=coalesce(d.api_response,'{}')||jsonb_build_object('why',
           format('коэффициент зоны сменил человек: в кабинете %s, решение исходило из %s', n.coeff_raw/c.coeff_scale, b.old_weight))
    FROM opt.decision b JOIN opt.campaign_cfg c USING (campaign_id) JOIN opt.zone_net n ON n.campaign_id=b.campaign_id AND n.zone_id=b.unit_id
    WHERE b.id=d.id AND b.action='weight' AND b.status='queued' AND c.network='youtarget' AND c.coeff_scale IS NOT NULL
      AND n.bid_mode='percent' AND n.coeff_raw IS NOT NULL AND n.seen_at > b.created_at
      -- допуск такой же, как в lock_manual при сравнении веса зоны
      AND abs(n.coeff_raw/c.coeff_scale - b.old_weight) > 0.0051 AND abs(n.coeff_raw/c.coeff_scale - b.new_weight) > 0.0051;

  RETURN QUERY
  WITH q AS (
    SELECT d.*, c.coeff_scale, c.canary_coeff,$b$);

-- ===== 3. Отчёт YouTarget: ошибка в числе называет кампанию, день и зону ================================
-- Поведение прежнее: плохое значение останавливает загрузку дня. Раньше это была ошибка приведения типа без контекста
SELECT pg_temp.patch('opt.load_spend(text,date,jsonb)', $a$DECLARE n int; m float8;
BEGIN$a$, $b$DECLARE n int; m float8; bad record;
BEGIN$b$);
SELECT pg_temp.patch('opt.load_spend(text,date,jsonb)', $a$  INSERT INTO opt.zone_spend(campaign_id,zone_id,stat_date,impressions,spend)
  SELECT p_campaign, x->>'zone_id', p_day, greatest((x->>'imps')::bigint,0), greatest((x->>'advspent')::numeric,0)$a$,
  $b$  -- пустые значения по-прежнему дают ноль, ошибка только там, где раньше падало приведение типа
  SELECT x->>'zone_id' AS z, x->>'imps' AS i, x->>'advspent' AS a, x->>'enabled' AS e, x->>'coeff' AS k INTO bad
    FROM jsonb_array_elements(p->'items') x WHERE coalesce(x->>'zone_id','')<>''
      AND (((x->>'imps') IS NOT NULL AND NOT pg_input_is_valid(x->>'imps', 'bigint'))
        OR ((x->>'advspent') IS NOT NULL AND NOT pg_input_is_valid(x->>'advspent', 'numeric'))
        OR NOT coalesce(pg_input_is_valid(x->>'enabled', 'boolean'), false)
        OR ((x->>'coeff') IS NOT NULL AND NOT pg_input_is_valid(x->>'coeff', 'double precision')))
    LIMIT 1;
  IF FOUND THEN RAISE EXCEPTION 'YouTarget: кампания %, %: у зоны % поле не того типа (imps="%", advspent="%", enabled="%", coeff="%")',
    p_campaign, p_day, bad.z, bad.i, bad.a, bad.e, bad.k; END IF;
  IF NOT pg_input_is_valid(p->>'is_editable', 'boolean') THEN RAISE EXCEPTION 'YouTarget: кампания %: is_editable="%" не логическое значение', p_campaign, p->>'is_editable'; END IF;
  INSERT INTO opt.zone_spend(campaign_id,zone_id,stat_date,impressions,spend)
  SELECT p_campaign, x->>'zone_id', p_day, greatest((x->>'imps')::bigint,0), greatest((x->>'advspent')::numeric,0)$b$);

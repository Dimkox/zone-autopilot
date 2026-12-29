-- 021: флаги ограничений креативов TrafficStars (limitations_flags). Только чтение: в TrafficStars ничего не пишется.
-- Воркфлоу 26 раз в час читает GET /v2/banners по каждой кампании и вызывает load_ts_banner_flags: снимок, история
-- изменений и сообщение в Telegram о каждом появлении и снятии флага. Первый снимок — база, сообщений по нему нет.
SET search_path = opt, public;

-- Правка тела функции на месте. pg_temp живёт до конца сеанса, поэтому определяется в каждой миграции заново
CREATE FUNCTION pg_temp.patch(f text, a text, b text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE src text := pg_get_functiondef(f::regprocedure);
BEGIN
  IF position(a IN src)=0 THEN RAISE EXCEPTION '%: не найдено «%»', f, a; END IF;
  EXECUTE replace(src,a,b);
END $$;

-- ===== справочник: ID флага → код и название =====
-- В документации TrafficStars справочника нет (docs.trafficstars.com/_banners.md: limitations_flags — это []number без
-- расшифровки). В API он тоже не найден: есть только справочник причин отказа (GET /v1.1/banners/reject_reasons),
-- а пути /limitations, /limitations_flags и подобные сеть не отдаёт. Поэтому соответствия вносятся руками, когда
-- поддержка их назовёт:
--   UPDATE opt.ts_flag_ref SET code = '…', name = '…', source = '…' WHERE flag_id = НОМЕР;
-- ID, замеченные у креативов, попадают сюда автоматически с пустым названием; в сообщениях они помечены «название неизвестно»
CREATE TABLE ts_flag_ref (
  flag_id  int PRIMARY KEY,
  code     text,                              -- код правила модерации, например «2.13»
  name     text,                              -- название, например «DeepFake»; пусто = неизвестно
  source   text,                              -- откуда известно соответствие
  noted_at timestamptz NOT NULL DEFAULT now()
);

CREATE FUNCTION ts_flag_name(p_flag int) RETURNS text LANGUAGE sql STABLE AS $$
  SELECT coalesce((SELECT nullif(concat_ws(' ', code, name), '') FROM opt.ts_flag_ref WHERE flag_id=p_flag),
                  p_flag || ' (название неизвестно)')
$$;

-- ===== последний снимок по каждому креативу =====
CREATE TABLE ts_banner_flags (
  banner_id     bigint PRIMARY KEY,
  campaign_id   text NOT NULL REFERENCES campaign_cfg(campaign_id),
  label         text,                          -- страна кампании из карточки: подпись в сообщениях
  status        text,
  approved      text,
  flags         int[] NOT NULL DEFAULT '{}',   -- по возрастанию, без повторов: порядок в ответе сети меняется
  first_seen_at timestamptz NOT NULL DEFAULT now(),
  seen_at       timestamptz NOT NULL DEFAULT now()
);

-- ===== история: строка на каждое появление и снятие флага =====
CREATE TABLE ts_banner_flag_log (
  id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  banner_id   bigint NOT NULL,
  campaign_id text NOT NULL,
  flag_id     int NOT NULL,
  action      text NOT NULL CHECK (action IN ('added','removed')),
  at          timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ts_banner_flag_log_banner_idx ON ts_banner_flag_log (banner_id, at DESC);

-- Имя и страны кампании из карточки GET /v1.1/campaigns/{id}: по странам подписываются сообщения о флагах креативов
ALTER TABLE campaign_cfg ADD COLUMN net_name text;
ALTER TABLE campaign_cfg ADD COLUMN net_countries text;
SELECT pg_temp.patch('opt.load_ts_campaign(text,jsonb)', $a$  PERFORM opt.load_campaign(p_campaign, jsonb_strip_nulls(jsonb_build_object('cost', cpm_val, 'is_running', is_run)));$a$,
  $b$  PERFORM opt.load_campaign(p_campaign, jsonb_strip_nulls(jsonb_build_object('cost', cpm_val, 'is_running', is_run)));
  UPDATE opt.campaign_cfg SET net_name=nullif(p->>'name',''),
    net_countries=(SELECT string_agg(upper(x), ',' ORDER BY upper(x))
                   FROM jsonb_array_elements_text(CASE WHEN jsonb_typeof(p->'countries')='array' THEN p->'countries' ELSE '[]'::jsonb END) x)
  WHERE campaign_id=p_campaign;$b$);

-- Записывает снимок одной кампании: p = {statusCode, body: ответ /v2/banners, error: текст сетевой ошибки или ''}.
-- Сравниваются множества флагов. Появление флага — warn, снятие — info. Ключ уведомления — номер строки истории:
-- одно изменение не даёт двух сообщений, а повторное изменение даёт новое.
CREATE FUNCTION load_ts_banner_flags(p_campaign text, p jsonb) RETURNS int LANGUAGE plpgsql AS $$
DECLARE
  v_item jsonb; v_id bigint; v_new int[]; v_label text; v_fid int; v_log bigint; v_added int[]; v_gone int[];
  v_old record; n int := 0;
BEGIN
  IF p->>'statusCode' IS DISTINCT FROM '200' OR jsonb_typeof(p->'body'->'response') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'TrafficStars: кампания %: /v2/banners не прочитан (%)', p_campaign,
      coalesce(nullif(p->>'error',''), 'HTTP ' || coalesce(p->>'statusCode','?') || ', ключи: ' ||
        coalesce((SELECT string_agg(k, ',') FROM jsonb_object_keys(CASE WHEN jsonb_typeof(p->'body')='object' THEN p->'body' ELSE '{}'::jsonb END) k), 'нет'));
  END IF;
  -- за раз читается одна страница: если креативов больше, у остальных флаги не видны
  IF coalesce((p->'body'->>'page_count')::int, 1) > 1 THEN
    PERFORM opt.notify('warn', 'tsflags-page:' || p_campaign || ':' || current_date,
      format('TrafficStars, кампания %s: креативов %s, за раз читается %s. Флаги ограничений прочитаны только у первой страницы.',
             p_campaign, p->'body'->>'count', p->'body'->>'page_size'));
  END IF;
  SELECT coalesce(net_countries, net_name, campaign_id) INTO v_label FROM opt.campaign_cfg WHERE campaign_id=p_campaign;
  FOR v_item IN SELECT x FROM jsonb_array_elements(p->'body'->'response') x LOOP
    IF coalesce(v_item->>'id','') !~ '^[0-9]+$' THEN
      RAISE EXCEPTION 'TrafficStars: кампания %: в ответе /v2/banners креатив без числового id (%)', p_campaign, left(v_item::text, 200);
    END IF;
    IF jsonb_typeof(v_item->'limitations_flags') IS DISTINCT FROM 'array'
       OR EXISTS (SELECT 1 FROM jsonb_array_elements(v_item->'limitations_flags') x WHERE jsonb_typeof(x) <> 'number') THEN
      RAISE EXCEPTION 'TrafficStars: кампания %, креатив %: limitations_flags не массив чисел (%)', p_campaign, v_item->>'id', left(v_item::text, 200);
    END IF;
    v_id := (v_item->>'id')::bigint;
    SELECT array_agg(DISTINCT (x::text)::int ORDER BY (x::text)::int) INTO v_new FROM jsonb_array_elements(v_item->'limitations_flags') x;
    v_new := coalesce(v_new, '{}');
    -- незнакомый ID флага попадает в справочник с пустым названием
    INSERT INTO opt.ts_flag_ref(flag_id) SELECT unnest(v_new) ON CONFLICT DO NOTHING;
    SELECT * INTO v_old FROM opt.ts_banner_flags WHERE banner_id=v_id;
    IF NOT FOUND THEN
      -- первое чтение креатива: база, сообщений нет
      INSERT INTO opt.ts_banner_flags(banner_id, campaign_id, label, status, approved, flags)
      VALUES (v_id, p_campaign, v_label, v_item->>'status', v_item->>'approved', v_new);
    ELSE
      UPDATE opt.ts_banner_flags SET campaign_id=p_campaign, label=v_label, status=v_item->>'status', approved=v_item->>'approved',
        flags=v_new, seen_at=now() WHERE banner_id=v_id;
      SELECT (SELECT coalesce(array_agg(x ORDER BY x), '{}') FROM (SELECT unnest(v_new) EXCEPT SELECT unnest(v_old.flags)) d(x)),
             (SELECT coalesce(array_agg(x ORDER BY x), '{}') FROM (SELECT unnest(v_old.flags) EXCEPT SELECT unnest(v_new)) d(x))
        INTO v_added, v_gone;
      FOREACH v_fid IN ARRAY v_added LOOP
        INSERT INTO opt.ts_banner_flag_log(banner_id, campaign_id, flag_id, action) VALUES (v_id, p_campaign, v_fid, 'added') RETURNING id INTO v_log;
        PERFORM opt.notify('warn', 'tsflag:' || v_log,
          format('TrafficStars: на креатив %s (%s) поставлен флаг %s', v_id, coalesce(v_label, p_campaign), opt.ts_flag_name(v_fid)));
      END LOOP;
      FOREACH v_fid IN ARRAY v_gone LOOP
        INSERT INTO opt.ts_banner_flag_log(banner_id, campaign_id, flag_id, action) VALUES (v_id, p_campaign, v_fid, 'removed') RETURNING id INTO v_log;
        PERFORM opt.notify('info', 'tsflag:' || v_log,
          format('TrafficStars: с креатива %s (%s) снят флаг %s', v_id, coalesce(v_label, p_campaign), opt.ts_flag_name(v_fid)));
      END LOOP;
    END IF;
    n := n + 1;
  END LOOP;
  RETURN n;
END $$;

-- Флаги по кампаниям из последнего снимка: для строки в preflight
CREATE VIEW v_ts_flags AS
SELECT c.campaign_id, c.net_id, coalesce(c.net_countries, c.net_name, c.campaign_id) AS label,
       (SELECT count(*) FROM opt.ts_banner_flags f WHERE f.campaign_id=c.campaign_id) AS banners,
       (SELECT count(*) FROM opt.ts_banner_flags f WHERE f.campaign_id=c.campaign_id AND cardinality(f.flags)>0) AS flagged,
       (SELECT string_agg(DISTINCT opt.ts_flag_name(x), ', ' ORDER BY opt.ts_flag_name(x))
          FROM opt.ts_banner_flags f, unnest(f.flags) x WHERE f.campaign_id=c.campaign_id) AS flags,
       (SELECT max(f.seen_at) FROM opt.ts_banner_flags f WHERE f.campaign_id=c.campaign_id) AS seen_at
FROM opt.campaign_cfg c WHERE c.network='trafficstars' AND c.mode <> 'off';

CREATE FUNCTION ts_flags_line() RETURNS text LANGUAGE sql STABLE AS $$
  SELECT CASE WHEN count(*) = 0 THEN NULL ELSE
    'TrafficStars: флаги ограничений креативов' || coalesce(' (сбор ' || to_char(max(seen_at) AT TIME ZONE 'Europe/Moscow', 'DD.MM HH24:MI') || ')', '') || ': '
    || string_agg(net_id || ' (' || label || '): ' || CASE WHEN banners = 0 THEN 'нет данных, первый сбор через час после запуска'
         ELSE 'креативов ' || banners || ', с флагами ' || flagged || coalesce(': ' || flags, '') END, '; ' ORDER BY campaign_id)
    || CASE WHEN EXISTS (SELECT 1 FROM opt.ts_flag_ref r WHERE r.name IS NULL
                          AND r.flag_id IN (SELECT unnest(f.flags) FROM opt.ts_banner_flags f)) THEN
         '. Названия не известны у флагов: ' || (SELECT string_agg(r.flag_id::text, ', ' ORDER BY r.flag_id) FROM opt.ts_flag_ref r
               WHERE r.name IS NULL AND r.flag_id IN (SELECT unnest(f.flags) FROM opt.ts_banner_flags f))
       ELSE '' END
  END
  FROM opt.v_ts_flags
$$;

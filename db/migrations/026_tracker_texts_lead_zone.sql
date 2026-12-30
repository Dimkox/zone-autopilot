-- 026: зона лида у уже записанного клика; сообщения называют трекер, а не Keitaro
SET search_path = opt, public;
CREATE FUNCTION pg_temp.patch(f text, a text, b text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE src text := pg_get_functiondef(f::regprocedure);
BEGIN
  IF position(a IN src)=0 THEN RAISE EXCEPTION '%: не найдено «%»', f, a; END IF;
  EXECUTE replace(src,a,b);
END $$;

-- Журнал конверсий Binom не отдаёт зону клика. Сборщик узнаёт её отдельным отчётом за секунды клика и присылает
-- то же событие ещё раз. Повторная запись заполняет пустую зону уже записанного клика.
-- Заполненную зону не меняет: пустая повторная запись её не стирает, другая зона её не переписывает.
SELECT pg_temp.patch('opt.ingest(text,text,text,timestamptz,text,text,timestamptz,numeric)',
  $a$coalesce(p_clicked_at,p_at,now())) ON CONFLICT DO NOTHING;$a$,
  $b$coalesce(p_clicked_at,p_at,now()))
    ON CONFLICT (subid) DO UPDATE SET zone_id = excluded.zone_id WHERE opt.click.zone_id = '' AND excluded.zone_id <> '';$b$);

-- Трекер задаётся настройкой TRACKER. С Binom слово «Keitaro» в сообщениях вводило в заблуждение
SELECT pg_temp.patch('opt.ingest_batch(jsonb,text,text)', 'Keitaro: неожиданный ответ', 'Трекер: неожиданный ответ');
SELECT pg_temp.patch('opt.load_visits(text,date,jsonb,text,text)', 'клики ленда из Keitaro не загружены', 'клики ленда из трекера не загружены');
SELECT pg_temp.patch('opt.watchdog()', '(%s: %s, Keitaro: %s)', '(%s: %s, трекер: %s)');
SELECT pg_temp.patch('opt.watchdog()', 'Keitaro прислал незнакомый статус', 'Трекер прислал незнакомый статус');
SELECT pg_temp.patch('opt.daily_run_017(text)', 'Keitaro не видит визитов большинства зон', 'Трекер не видит визитов большинства зон');
SELECT pg_temp.patch('opt.daily_run_017(text)', 'их мало или Keitaro их не считает', 'их мало или трекер их не считает');
SELECT pg_temp.patch('opt.daily_run_017(text)', 'Keitaro не видит визитов на $%s расхода', 'Трекер не видит визитов на $%s расхода');
-- комментарий внутри тела функции хранится вместе с ней: он тоже не должен называть один трекер
SELECT pg_temp.patch('opt.health(text)', '-- Keitaro не видит визитов большинства зон', '-- Трекер не видит визитов большинства зон');

-- Проверка на будущее: в строковых литералах функций схемы не осталось названия одного трекера.
-- Комментарии (-- до конца строки) перед проверкой убираются: между кавычками разных строк комментария они дают ложное совпадение.
DO $$
DECLARE f text;
BEGIN
  SELECT string_agg(p.oid::regprocedure::text, ', ') INTO f FROM pg_proc p
   WHERE p.pronamespace='opt'::regnamespace AND regexp_replace(pg_get_functiondef(p.oid), '--[^\n]*', '', 'g') ~ '''[^'']*Keitaro[^'']*''';
  IF f IS NOT NULL THEN RAISE EXCEPTION 'В строковых литералах функций остался Keitaro: %', f; END IF;
END $$;

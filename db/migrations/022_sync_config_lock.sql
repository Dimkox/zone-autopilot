-- 022: sync_config берёт общий замок с watchdog и run_all.
-- После 019 watchdog идёт по кампаниям в порядке campaign_id (kd раньше ts), а sync_config — в порядке сети
-- (trafficstars раньше kadam). Обе функции блокируют строки campaign_cfg. Когда сборщик и watchdog стартуют в одну
-- секунду (:05 и :10 каждого часа), они ждут друг друга: deadlock 29.12.2026 в 23:10, 30.12.2026 в 00:05 (сбор Binom
-- не прошёл, сообщение в Telegram) и в 00:10 МСК. Теперь sync_config ждёт конец watchdog или run_all и только потом
-- идёт по строкам. Вызовы sync_config — первые узлы сборщиков, до них сеанс ничего не блокирует, поэтому порядок
-- «замок, потом строки» одинаков у всех трёх функций.
SET search_path = opt, public;

-- Правка тела функции на месте. pg_temp живёт до конца сеанса, поэтому определяется в каждой миграции заново
CREATE FUNCTION pg_temp.patch(f text, a text, b text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE src text := pg_get_functiondef(f::regprocedure);
BEGIN
  IF position(a IN src)=0 THEN RAISE EXCEPTION '%: не найдено «%»', f, a; END IF;
  EXECUTE replace(src,a,b);
END $$;

SELECT pg_temp.patch('opt.sync_config(jsonb)', $a$BEGIN
  IF p ? 'campaign_traffic_type' THEN$a$, $b$BEGIN
  PERFORM pg_advisory_xact_lock(7301, 1);  -- общий замок с watchdog и run_all
  IF p ? 'campaign_traffic_type' THEN$b$);

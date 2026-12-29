-- 014: преролл (TrafficStars, формат video preroll, CPM). Воронка: клик → регистрация → продажа.
-- Попандер считал 1 показ = 1 визит и промежуточный этап «квалификация». Для преролла визиты = клики (CTR единицы процентов),
-- регистрации приходят постбэком сразу, промежуточного этапа нет.
SET search_path = opt, public;

-- Тип трафика кампании: popunder (как раньше) или preroll
ALTER TABLE campaign_cfg ADD COLUMN traffic_type text NOT NULL DEFAULT 'popunder' CHECK (traffic_type IN ('popunder','preroll'));
UPDATE campaign_cfg SET traffic_type='preroll' WHERE network='trafficstars';

-- Статусы постбэка для преролла. Регистрация = лид (message), продажа = sale. Промежуточного этапа нет.
CREATE TABLE preroll_status_map (
  status text PRIMARY KEY,
  type   text CHECK (type IN ('message','sale'))  -- NULL = игнорировать
);
INSERT INTO preroll_status_map VALUES
  ('lead','message'), ('reg','message'), ('registration','message'), ('signup','message'), ('sign_up','message'), ('register','message'),
  ('sale','sale'), ('deposit','sale'), ('purchase','sale'), ('ftd','sale'), ('rebill',NULL),
  ('reject',NULL), ('rejected',NULL), ('trash',NULL);

-- Конверсии: для кампаний преролла свой словарь статусов. Остальное как раньше.
CREATE OR REPLACE FUNCTION ingest(p_subid text, p_campaign text, p_zone text, p_clicked_at timestamptz,
                       p_status text, p_conv_id text, p_at timestamptz, p_amount numeric DEFAULT NULL)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE t text; camp text; z text; st text := lower(trim(p_status)); preroll boolean;
BEGIN
  IF coalesce(trim(p_subid),'')='' THEN
    -- пустой subid: прежний порядок ответов сохраняем через проверку статуса ниже
    NULL;
  END IF;
  z := opt.clean_zone(p_zone);
  camp := opt.campaign_of(p_campaign, z);
  SELECT c.traffic_type='preroll' INTO preroll FROM opt.campaign_cfg c WHERE c.campaign_id=camp;
  IF coalesce(preroll,false) THEN
    SELECT type INTO t FROM opt.preroll_status_map WHERE status = st;
    IF NOT FOUND THEN
      INSERT INTO opt.unknown_status(status) VALUES (coalesce(st,'<пусто>'))
        ON CONFLICT (status) DO UPDATE SET seen=unknown_status.seen+1, last_seen=now();
      RETURN 'unknown_status';
    END IF;
    IF t IS NULL THEN RETURN 'ignored'; END IF;
    IF coalesce(trim(p_subid),'')='' THEN RETURN 'no_subid'; END IF;
    INSERT INTO opt.click(subid,campaign_id,zone_id,clicked_at)
    VALUES (trim(p_subid), coalesce(camp,'other'), z, coalesce(p_clicked_at,p_at,now())) ON CONFLICT DO NOTHING;
    -- продажа подразумевает регистрацию
    INSERT INTO opt.event(subid,type,ext_id,happened_at,amount)
    SELECT trim(p_subid), x, CASE WHEN x='sale' THEN coalesce(p_conv_id,'') ELSE '' END, coalesce(p_at,now()), CASE WHEN x='sale' THEN p_amount END
    FROM unnest(CASE t WHEN 'sale' THEN ARRAY['message','sale'] ELSE ARRAY[t] END) x
    ON CONFLICT DO NOTHING;
    RETURN 'ok';
  END IF;

  SELECT type INTO t FROM opt.status_map WHERE status = st;
  IF NOT FOUND THEN
    INSERT INTO opt.unknown_status(status) VALUES (coalesce(st,'<пусто>'))
      ON CONFLICT (status) DO UPDATE SET seen=unknown_status.seen+1, last_seen=now();
    RETURN 'unknown_status';
  END IF;
  IF t IS NULL THEN RETURN 'ignored'; END IF;
  IF coalesce(trim(p_subid),'')='' THEN RETURN 'no_subid'; END IF;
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

-- Преролл: постбэки приходят сразу, ручной разметки нет. Закрытый день = вчера. Иначе без квалификаций quality_through пуст,
-- и расход для проверки продаж всегда 0.
CREATE OR REPLACE FUNCTION mark_events_loaded() RETURNS void LANGUAGE sql AS $$
  UPDATE opt.campaign_cfg SET events_loaded_at=now() WHERE network<>'other';
  SELECT opt.auto_quality_through(campaign_id) FROM opt.campaign_cfg WHERE network<>'other' AND traffic_type<>'preroll';
  UPDATE opt.campaign_cfg SET quality_through = greatest(quality_through, current_date-1) WHERE traffic_type='preroll' AND network<>'other';
$$;

-- Цели по кампаниям: CAMPAIGN_TARGETS=ts1723313:1.5:10:20,... = ID:цена регистрации:CAC:потолок CAC
CREATE FUNCTION campaign_targets(p text) RETURNS TABLE (campaign_id text, lead float8, cac float8, mx float8) LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE item text; parts text[]; id text;
BEGIN
  FOREACH item IN ARRAY string_to_array(coalesce(p,''), ',') LOOP
    item := trim(item);
    CONTINUE WHEN item = '';
    parts := string_to_array(item, ':');
    IF array_length(parts,1) <> 4 THEN RAISE EXCEPTION 'CAMPAIGN_TARGETS: "%" не похоже на ID:регистрация:CAC:потолок', item; END IF;
    id := trim(parts[1]);
    IF id ~ '^[0-9]+$' THEN id := 'ts' || id; END IF;
    IF id !~ '^(ts|re)?[0-9]+$' THEN RAISE EXCEPTION 'CAMPAIGN_TARGETS: "%" не похоже на ID кампании', item; END IF;
    IF trim(parts[2]) !~ '^[0-9]+([.][0-9]+)?$' OR trim(parts[3]) !~ '^[0-9]+([.][0-9]+)?$' OR trim(parts[4]) !~ '^[0-9]+([.][0-9]+)?$'
       OR trim(parts[2])::float8 <= 0 OR trim(parts[3])::float8 <= 0 OR trim(parts[4])::float8 < trim(parts[3])::float8 THEN
      RAISE EXCEPTION 'CAMPAIGN_TARGETS: "%" цели должны быть числами больше 0, потолок не ниже CAC', item;
    END IF;
    campaign_id := id; lead := trim(parts[2])::float8; cac := trim(parts[3])::float8; mx := trim(parts[4])::float8;
    RETURN NEXT;
  END LOOP;
END $$;

CREATE OR REPLACE FUNCTION sync_config(p jsonb) RETURNS int LANGUAGE plpgsql AS $$
DECLARE x record; id text; n int := 0; ov text; cpm float8; top float8; keep text[] := '{}';
  m text := coalesce(nullif(p->>'mode',''),'auto');
  tm float8 := coalesce(nullif(p->>'target_lead','')::float8, 0.69);
  tq float8 := coalesce(nullif(p->>'target_qual','')::float8, 2.78);
  ts float8 := coalesce(nullif(p->>'target_cac','')::float8, 100);
  mx float8 := coalesce(nullif(p->>'max_cac','')::float8, 200);
  ho int := coalesce(nullif(p->>'holdout_percent','')::int, 0);
  g_tm float8; g_ts float8; g_mx float8; o record;
BEGIN
  PERFORM count(*) FROM opt.campaign_targets(p->>'campaign_targets');  -- проверить формат до записи
  SELECT min(override_mode) INTO ov FROM opt.campaign_cfg WHERE network<>'other' AND managed HAVING count(*)=count(override_mode) AND count(DISTINCT override_mode)=1;
  FOR x IN
    SELECT DISTINCT v.net, v.var, trim(i) AS i
    FROM (VALUES
      ('youtarget','YOUTARGET_CAMPAIGN_IDS',p->>'campaign_ids'),
      ('reacheffect','REACHEFFECT_CAMPAIGN_IDS',p->>'re_campaign_ids'),
      ('trafficstars','TRAFFICSTARS_CAMPAIGN_IDS',p->>'ts_campaign_ids')
    ) v(net,var,ids),
    unnest(string_to_array(coalesce(v.ids,''),',')) i
    WHERE trim(i)<>''
    ORDER BY 1 DESC, 3
  LOOP
    IF x.net='reacheffect' THEN x.i := regexp_replace(x.i,'^re',''); END IF;
    IF x.net='trafficstars' THEN x.i := regexp_replace(x.i,'^ts',''); END IF;
    IF x.i !~ '^[0-9]+$' THEN RAISE EXCEPTION '%: "%" не похоже на ID кампании', x.var, x.i; END IF;
    id := CASE x.net WHEN 'reacheffect' THEN 're' WHEN 'trafficstars' THEN 'ts' ELSE '' END || x.i;
    g_tm := tm; g_ts := ts; g_mx := mx;
    SELECT * INTO o FROM opt.campaign_targets(p->>'campaign_targets') t WHERE t.campaign_id=id LIMIT 1;
    IF FOUND THEN g_tm := o.lead; g_ts := o.cac; g_mx := o.mx; END IF;
    cpm := coalesce(
      CASE
        WHEN x.net='reacheffect' THEN nullif(p->>'re_base_cpm','')::float8
        WHEN x.net='trafficstars' THEN nullif(p->>'ts_base_cpm','')::float8
      END,
      nullif(p->>'base_cpm','')::float8, 1.5
    );
    top := CASE x.net
      WHEN 'reacheffect' THEN nullif(trunc(nullif(p->>'re_max_cpm','')::numeric,2),0)::float8
      WHEN 'trafficstars' THEN nullif(p->>'ts_max_cpm','')::float8
      ELSE nullif(p->>'max_cpm','')::float8
    END;
    INSERT INTO opt.campaign_cfg AS c (campaign_id,network,mode,target_msg,target_qual,target_sale,max_cac,base_cpm,holdout_percent,initial_msg,initial_qual,initial_cpm,override_mode,max_cpm,coeff_scale,traffic_type)
    VALUES (id,x.net,m,g_tm,tq,g_ts,g_mx,cpm,ho,g_tm,tq,cpm,ov,top,CASE WHEN x.net IN ('reacheffect','trafficstars') THEN 1 END,
            CASE WHEN x.net='trafficstars' THEN 'preroll' ELSE 'popunder' END)
    ON CONFLICT (campaign_id) DO UPDATE SET managed=true, max_cpm=top, mode=m, target_sale=g_ts, max_cac=g_mx, holdout_percent=ho,
      target_msg  = CASE WHEN c.initial_msg  IS DISTINCT FROM g_tm THEN g_tm ELSE c.target_msg END,
      target_qual = CASE WHEN c.initial_qual IS DISTINCT FROM tq THEN tq ELSE c.target_qual END,
      base_cpm    = CASE WHEN c.initial_cpm  IS DISTINCT FROM cpm THEN cpm ELSE c.base_cpm END,
      initial_msg=g_tm, initial_qual=tq, initial_cpm=cpm, updated_at=now();
    n := n+1; keep := keep||id;
  END LOOP;
  IF n = 0 THEN RAISE EXCEPTION 'YOUTARGET_CAMPAIGN_IDS, REACHEFFECT_CAMPAIGN_IDS и TRAFFICSTARS_CAMPAIGN_IDS пусты: автопилоту нечем управлять'; END IF;
  UPDATE opt.campaign_cfg SET mode='off', managed=false, updated_at=now() WHERE network<>'other' AND managed AND NOT campaign_id = ANY (keep);
  UPDATE opt.decision d SET status='expired', api_response=jsonb_build_object('why','кампания убрана из .env')
    FROM opt.campaign_cfg c WHERE c.campaign_id=d.campaign_id AND NOT c.managed AND d.status IN ('queued','waiting');
  RETURN n;
END $$;

-- Отсев: у преролла нет квалификации, правило qual_cost не применяем
CREATE OR REPLACE FUNCTION kill_test(c opt.campaign_cfg, p_alpha float8, spend float8, spend_quality float8, spend_matured float8,
                          msgs bigint, quals bigint, sales bigint)
RETURNS TABLE (rule text, t_spend float8, events bigint, expected float8, p float8) LANGUAGE sql STABLE AS $$
  SELECT * FROM (
    SELECT r, s, n, s/lim AS e, opt.poisson_cdf(n, s/lim) AS p
    FROM (VALUES ('msg_cost',  spend,         msgs,  c.target_msg*c.tol_msg),
                 ('qual_cost', spend_quality, quals, c.target_qual*c.tol_qual),
                 ('sale_cost', spend_matured, sales, c.target_sale*c.tol_sale)) v(r,s,n,lim)
    WHERE NOT (c.traffic_type='preroll' AND r='qual_cost')
  ) q WHERE p <= p_alpha ORDER BY p LIMIT 1
$$;

-- Калибровка опирается на квалификации. У преролла их нет.
CREATE OR REPLACE FUNCTION calibrate(p_campaign text) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE c opt.campaign_cfg; leads bigint; quals bigint; quals_m bigint; sales bigint; q float8; m float8;
BEGIN
  SELECT * INTO STRICT c FROM opt.campaign_cfg WHERE campaign_id=p_campaign FOR UPDATE;
  IF c.traffic_type='preroll' THEN RETURN false; END IF;
  IF c.quality_through IS NULL OR c.last_calibration > current_date-7 THEN RETURN false; END IF;
  SELECT count(DISTINCT e.subid) FILTER (WHERE e.type='message'), count(DISTINCT e.subid) FILTER (WHERE e.type='qualified'),
         count(DISTINCT e.subid) FILTER (WHERE e.type='qualified' AND k.clicked_at < current_date - c.sale_lag_days),
         count(DISTINCT e.subid) FILTER (WHERE e.type='sale' AND k.clicked_at < current_date - c.sale_lag_days)
    INTO leads, quals, quals_m, sales
  FROM opt.click k JOIN opt.event e USING (subid)
  WHERE k.campaign_id=p_campaign AND k.clicked_at >= current_date-c.lookback_days AND k.clicked_at < c.quality_through+1;
  IF quals < 20 THEN RETURN false; END IF;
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

-- Видимость визитов.
-- Попандер: визит = показ, зона «видна», если визитов >= 30% показов, «слепая», если < 5% показов.
-- Преролл: визит = клик по ролику. Зона «видна», если есть хотя бы один клик. Зона «слепая», если её CTR ниже 20% CTR кампании.
CREATE OR REPLACE FUNCTION click_basis(p_campaign text) RETURNS TABLE (loaded boolean, seen boolean, usable boolean, match float8, ctr float8, cr float8, target_click float8, blind_spend float8, spend float8)
LANGUAGE sql STABLE AS $$
  WITH c AS (SELECT * FROM opt.campaign_cfg WHERE campaign_id=p_campaign),
  z AS (SELECT k.*, coalesce(m.n,0) AS leads FROM opt.v_zone_click k LEFT JOIN (
      SELECT k.zone_id, count(DISTINCT e.subid) AS n FROM opt.click k JOIN opt.event e USING (subid) JOIN opt.campaign_cfg c USING (campaign_id)
      WHERE k.campaign_id=p_campaign AND e.type='message' AND k.clicked_at < current_date AND k.clicked_at >= current_date-c.lookback_days
        AND k.clicked_at::date IN (SELECT stat_date FROM opt.zone_visit WHERE campaign_id=p_campaign) GROUP BY 1) m USING (zone_id) WHERE k.campaign_id=p_campaign),
  t AS (SELECT z.*, sum(visits) OVER () / nullif(sum(imps) OVER (),0) AS camp_ctr FROM z),
  a AS (SELECT count(*) AS n, sum(imps) AS imps, sum(visits)::float8 AS visits, sum(lp_clicks)::float8 AS clicks, sum(leads)::float8 AS leads, sum(spend) AS spend,
      count(*) FILTER (WHERE imps >= 200) AS big,
      count(*) FILTER (WHERE imps >= 200 AND CASE WHEN (SELECT traffic_type FROM c)='preroll' THEN visits > 0 ELSE visits >= 0.3*imps END) AS big_seen,
      sum(spend) FILTER (WHERE imps >= 200 AND CASE WHEN (SELECT traffic_type FROM c)='preroll'
            THEN visits < 0.2 * coalesce(camp_ctr, 0) * imps
            ELSE visits < 0.05*imps END) AS blind,
      sum(leads) FILTER (WHERE leads > 0)::float8 AS l1, sum(lp_clicks) FILTER (WHERE leads > 0)::float8 AS c1 FROM t),
  b AS (SELECT a.*, CASE WHEN (SELECT traffic_type FROM c)='preroll'
          THEN CASE WHEN big >= 5 THEN big_seen >= 0.5*big WHEN imps >= 1000 THEN visits > 0 END
          ELSE CASE WHEN big >= 5 THEN big_seen >= 0.5*big WHEN imps >= 1000 THEN visits >= 0.3*imps END END AS s,
      least(0.5, greatest(0.04, (coalesce(l1,0)+8)/(coalesce(c1,0)+100))) AS r FROM a)
  SELECT coalesce(n,0) > 0, s, coalesce(s AND clicks >= 50 AND clicks >= leads, false), visits/nullif(imps,0), clicks/nullif(visits,0), r, r*c.target_msg, coalesce(blind,0), coalesce(spend,0)
  FROM b, c
$$;

CREATE OR REPLACE FUNCTION click_kills(p_campaign text) RETURNS TABLE (zone_id text, rule text, t_spend float8, events bigint, expected float8, p float8) LANGUAGE sql STABLE SET enable_nestloop = off SET jit = off AS $$
  WITH b AS MATERIALIZED (SELECT * FROM opt.click_basis(p_campaign)),
  k AS MATERIALIZED (SELECT * FROM opt.v_zone_click WHERE campaign_id=p_campaign),
  v AS MATERIALIZED (SELECT z.zone_id FROM opt.v_zone z WHERE z.campaign_id=p_campaign AND z.msgs=0 AND z.quals=0 AND z.sales=0),
  c AS (SELECT * FROM opt.campaign_cfg WHERE campaign_id=p_campaign)
  SELECT x.zone_id, x.rule, x.spend, x.n, x.e, x.p FROM (
    SELECT k.zone_id, r.rule, k.spend, r.n, r.e, opt.poisson_cdf(r.n, r.e) AS p, r.a, row_number() OVER (PARTITION BY k.zone_id ORDER BY r.ord) AS o
    FROM k JOIN v ON v.zone_id=k.zone_id CROSS JOIN b CROSS JOIN c
    CROSS JOIN LATERAL (VALUES
      -- показы списаны, а визитов почти нет, хотя остальные зоны трекер видит
      (1,'no_visits',  k.visits,    0.2*b.match*k.imps,               c.alpha_strict,
         b.seen AND CASE WHEN c.traffic_type='preroll'
                         THEN k.imps >= 300 AND k.visits < 0.2*coalesce(b.match,0)*k.imps AND coalesce(b.match,0) > 0
                         ELSE k.imps >= 300 AND k.visits < 0.05*k.imps END),
      (2,'click_cost', k.lp_clicks, k.spend/(b.target_click*c.tol_click), c.alpha,
         b.usable AND CASE WHEN c.traffic_type='preroll' THEN k.visits > 0 ELSE k.visits >= 0.3*k.imps END)) r(ord,rule,n,e,a,on_)
    WHERE r.on_) x WHERE x.p <= x.a AND x.o = 1
$$;

-- Правило владельца: расход больше потолка (x2 от цели CAC) и ни одной продажи: нужно что-то менять.
-- Считаем по полным суткам, без ожидания sale_lag_days. Только сообщение, решений не создаёт.
CREATE FUNCTION sale_cutoff_alert(p_campaign text) RETURNS int LANGUAGE plpgsql AS $$
DECLARE c opt.campaign_cfg; sp float8; sa bigint; z record; n int := 0; zones text := '';
BEGIN
  SELECT * INTO STRICT c FROM opt.campaign_cfg WHERE campaign_id=p_campaign;
  IF c.traffic_type <> 'preroll' THEN RETURN 0; END IF;
  SELECT coalesce(sum(spend),0) INTO sp FROM opt.v_day_spend WHERE campaign_id=p_campaign AND stat_date < current_date AND stat_date >= current_date-c.lookback_days;
  SELECT count(DISTINCT e.subid) INTO sa FROM opt.event e JOIN opt.click k USING (subid) WHERE k.campaign_id=p_campaign AND e.type='sale';
  IF sp > c.max_cac AND sa = 0 THEN
    PERFORM opt.notify('warn','nosale:'||p_campaign||':'||current_date, format('Кампания %s: потрачено $%s без продаж. Потолок x2 от цели CAC: $%s. Нужно что-то менять: зоны, креатив или ставку.',
      p_campaign, round(sp::numeric,2), round(c.max_cac::numeric,2)));
    n := n+1;
  END IF;
  FOR z IN SELECT v.zone_id, v.spend FROM opt.v_zone v WHERE v.campaign_id=p_campaign AND v.sales=0 AND v.spend > c.max_cac AND v.state<>'killed' ORDER BY v.spend DESC LIMIT 20 LOOP
    zones := zones || format('%s ($%s), ', z.zone_id, round(z.spend::numeric,2));
    n := n+1;
  END LOOP;
  IF zones <> '' THEN
    PERFORM opt.notify('warn','nosale_zone:'||p_campaign||':'||current_date, format('Кампания %s: зоны потратили больше $%s без продаж: %s', p_campaign, round(c.max_cac::numeric,2), rtrim(zones, ', ')));
  END IF;
  RETURN n;
END $$;

DO $$ DECLARE f text; BEGIN
  FOR f IN SELECT p.oid::regprocedure FROM pg_proc p WHERE p.pronamespace='opt'::regnamespace AND p.proname IN ('sync_config','ingest','click_basis','click_kills','kill_test','calibrate','mark_events_loaded','sale_cutoff_alert','campaign_targets') LOOP
    EXECUTE 'ALTER FUNCTION '||f||' SET enable_nestloop = off'; EXECUTE 'ALTER FUNCTION '||f||' SET jit = off';
  END LOOP;
END $$;

-- Сигнал x2 CAC без продаж раз в сутки, даже если данным нельзя верить
CREATE OR REPLACE FUNCTION opt.daily_run(p_campaign text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET enable_nestloop TO 'off'
 SET jit TO 'off'
AS $function$
DECLARE c opt.campaign_cfg; r bigint; h jsonb; locked int; g text; s opt.v_campaign_status; md text; txt text; rp text; b record; z float8; t float8;
BEGIN
  SELECT * INTO STRICT c FROM opt.campaign_cfg WHERE campaign_id=p_campaign FOR UPDATE;
  md := opt.eff_mode(c);
  IF md='off' THEN RETURN '{"status":"off"}'; END IF;
  IF c.last_day_done = current_date THEN RETURN '{"status":"already_done"}'; END IF;
  PERFORM opt.sale_cutoff_alert(p_campaign);  -- преролл: расход > x2 CAC без продаж
  h := opt.health(p_campaign);
  g := opt.guard_campaign(p_campaign, h);
  IF NOT (h->>'healthy')::boolean THEN
    INSERT INTO opt.run(campaign_id,healthy,health) VALUES (p_campaign,false,h) RETURNING id INTO r;
    PERFORM opt.notify('alert','health:'||p_campaign||':'||current_date, format('Кампания %s: решения не принимаю, данным нельзя верить (%s). Повторю через час.', p_campaign,
      concat_ws(', ', CASE WHEN NOT (h->>'fresh')::boolean THEN 'данные устарели' END, CASE WHEN NOT (h->>'matched')::boolean THEN 'у лидов нет зоны' END,
        CASE WHEN NOT (h->>'funnel_alive')::boolean THEN 'лиды резко упали' END, CASE WHEN NOT (h->>'ever_alive')::boolean THEN 'лидов нет совсем' END,
        CASE WHEN NOT (h->>'visible')::boolean THEN 'Keitaro не видит визитов большинства зон: проверьте макрос зоны в ссылке и сам трекер' END)));
    RETURN jsonb_build_object('status','unhealthy','health',h,'guard',g);
  END IF;
  SELECT count(*) INTO locked FROM opt.lock_manual(p_campaign);
  IF md='auto' THEN PERFORM opt.calibrate(p_campaign); END IF;
  r := opt.decide(p_campaign);
  rp := opt.ramp(p_campaign);
  SELECT * INTO b FROM opt.click_basis(p_campaign);
  SELECT sum(zones), sum(total) INTO z, t FROM opt.v_day_spend WHERE campaign_id=p_campaign AND stat_date BETWEEN current_date-7 AND current_date-1 AND total IS NOT NULL;
  UPDATE opt.campaign_cfg SET last_day_done=current_date WHERE campaign_id=p_campaign;
  SELECT * INTO STRICT s FROM opt.v_campaign_status WHERE campaign_id=p_campaign;
  SELECT format(E'Кампания %s, %s%s\nВчера: $%s, лидов %s\nЗа 7 дней: $%s, лид $%s (цель $%s)\nВсего: $%s, квалификаций %s, продаж %s, CAC %s\nРешения: отключить %s, вернуть %s, перепроверить %s, ставка %s%s%s%s',
      p_campaign, to_char(current_date,'DD.MM'), CASE WHEN md='shadow' THEN ' [shadow]' ELSE '' END,
      h->>'spend_yesterday', h->>'msg_yesterday', round(s.spend_7d::numeric,2), coalesce(round(s.cost_per_lead_7d::numeric,2)::text,'—'), round(s.target_msg::numeric,2),
      round(s.spend::numeric,2), s.quals, s.sales, coalesce('$'||round(s.cac::numeric,0),'—'),
      count(*) FILTER (WHERE action='kill'), count(*) FILTER (WHERE action='restore'), count(*) FILTER (WHERE action='retest'), count(*) FILTER (WHERE action='weight'),
      CASE WHEN count(*) FILTER (WHERE rule='win_rate') > 0 THEN format(', из них возвращено из-за обвала win-rate %s',count(*) FILTER (WHERE rule='win_rate')) ELSE '' END
        || coalesce((SELECT format(E'\nWin-rate за 7 дней: %s%%%s', round((w.win_rate*100)::numeric,1), CASE WHEN w.win_rate < 0.1 THEN '. Ставка ниже рынка: объём ограничивает она, а не бюджет. '||CASE WHEN c.max_cpm IS NULL THEN 'Поднимите её сами или задайте потолок MAX_CPM.' ELSE 'Поднимаю сам, пока лид дешевле цели.' END ELSE '' END)
             FROM opt.v_win_rate w WHERE w.campaign_id=p_campaign),''),
      CASE WHEN locked>0 THEN format(E'\nЗакреплено после ручных правок: %s',locked) ELSE '' END,
      CASE WHEN s.lead_status<>'ok' THEN E'\nЛид дороже цели: зоны чистятся, но проверьте прелендер и бота.' ELSE '' END)
    INTO txt FROM opt.decision WHERE run_id=r;
  txt := txt || CASE WHEN rp IS NOT NULL THEN E'\n'||upper(left(rp,1))||substr(rp,2) ELSE '' END
    || CASE WHEN b.usable THEN format(E'\nЛендинг: CTR %s%%, клик $%s (цель $%s)', round((b.ctr*100)::numeric,1), coalesce(round((b.spend/nullif(b.ctr*b.match*(SELECT sum(imps) FROM opt.v_zone_click WHERE campaign_id=p_campaign),0))::numeric,3)::text,'—'), round(b.target_click::numeric,3))
            WHEN b.loaded AND b.spend >= 5 THEN E'\nКлики ленда не использую: их мало или Keitaro их не считает.' ELSE '' END
    || CASE WHEN b.blind_spend > 0.05*b.spend AND b.blind_spend >= 1 THEN format(E'\nKeitaro не видит визитов на $%s расхода (%s%%).', round(b.blind_spend::numeric,2), round((100*b.blind_spend/b.spend)::numeric)) ELSE '' END
    || CASE WHEN t > 2*z AND t > 5 THEN format(E'\nИтог кампании $%s вдвое больше суммы зон $%s: похоже на другую валюту, считаю по зонам.', round(t::numeric,2), round(z::numeric,2))
            WHEN t > 1.05*z AND t-z >= 1 THEN format(E'\nОтчёт по зонам неполный: $%s из $%s. Потолки считаю по полной сумме.', round(z::numeric,2), round(t::numeric,2)) ELSE '' END;
  PERFORM opt.notify('info','run:'||p_campaign||':'||current_date, txt);
  RETURN jsonb_build_object('status','done','run',r,'guard',g,'locked',locked);
END $function$;

ALTER FUNCTION opt.daily_run(text) SET enable_nestloop = off;
ALTER FUNCTION opt.daily_run(text) SET jit = off;

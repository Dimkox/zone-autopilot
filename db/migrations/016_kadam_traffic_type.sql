-- 016: формат трафика Kadam определяется по карточке кампании (70 = Video -> preroll).
-- CAMPAIGN_TRAFFIC_TYPE явно задаёт формат: kd985197:preroll, kd123:popunder.
-- Явная настройка имеет приоритет и действует сразу, до первой загрузки карточки.
SET search_path = opt, public;

CREATE TABLE opt.kd_traffic_config (
  campaign_id text PRIMARY KEY,
  detected_type text CHECK (detected_type IN ('preroll','popunder')),
  override_type text CHECK (override_type IN ('preroll','popunder'))
);

ALTER FUNCTION opt.sync_config(jsonb) RENAME TO sync_config_015;
ALTER FUNCTION opt.load_kd_campaign(text,jsonb,text) RENAME TO load_kd_campaign_015;

CREATE FUNCTION opt.apply_kd_traffic_type() RETURNS void LANGUAGE sql AS $$
  UPDATE opt.campaign_cfg c
     SET traffic_type=coalesce(t.override_type,t.detected_type,'popunder'), updated_at=now()
    FROM opt.kd_traffic_config t
   WHERE c.campaign_id=t.campaign_id AND c.network='kadam'
     AND c.traffic_type IS DISTINCT FROM coalesce(t.override_type,t.detected_type,'popunder')
$$;

CREATE FUNCTION opt.sync_config(p jsonb) RETURNS int LANGUAGE plpgsql SET enable_nestloop=off SET jit=off AS $$
DECLARE item text; parts text[]; cid text; typ text; overrides jsonb := '{}'::jsonb; n int;
BEGIN
  IF p ? 'campaign_traffic_type' THEN
    FOR item IN SELECT trim(v) FROM unnest(string_to_array(coalesce(p->>'campaign_traffic_type',''),',')) v WHERE trim(v)<>'' LOOP
      parts := string_to_array(item,':');
      IF cardinality(parts)<>2 THEN RAISE EXCEPTION 'CAMPAIGN_TRAFFIC_TYPE: "%" должно быть вида kd985197:preroll',item; END IF;
      cid := trim(parts[1]); typ := lower(trim(parts[2]));
      IF cid !~ '^kd[0-9]+$' OR typ NOT IN ('preroll','popunder') THEN
        RAISE EXCEPTION 'CAMPAIGN_TRAFFIC_TYPE: "%" должно быть вида kd985197:preroll или kd985197:popunder',item;
      END IF;
      IF overrides ? cid THEN RAISE EXCEPTION 'CAMPAIGN_TRAFFIC_TYPE: кампания % указана дважды',cid; END IF;
      overrides := overrides || jsonb_build_object(cid,typ);
    END LOOP;
  END IF;
  n := opt.sync_config_015(p);
  IF p ? 'campaign_traffic_type' THEN
    UPDATE opt.kd_traffic_config SET override_type=NULL
      WHERE override_type IS NOT NULL AND NOT (overrides ? campaign_id);
    INSERT INTO opt.kd_traffic_config AS t (campaign_id, override_type)
      SELECT key,value FROM jsonb_each_text(overrides)
      ON CONFLICT (campaign_id) DO UPDATE SET override_type=excluded.override_type;
  END IF;
  PERFORM opt.apply_kd_traffic_type();
  RETURN n;
END $$;

CREATE FUNCTION opt.load_kd_campaign(p_campaign text, p jsonb, p_tz text DEFAULT NULL) RETURNS void
LANGUAGE plpgsql SET enable_nestloop=off SET jit=off AS $$
DECLARE d jsonb;
BEGIN
  PERFORM opt.load_kd_campaign_015(p_campaign,p,p_tz);
  IF p IS NULL OR jsonb_typeof(p)<>'object' THEN RETURN; END IF;
  d := CASE WHEN jsonb_typeof(p->'data')='object' THEN p->'data' ELSE p END;
  IF coalesce(p->>'success','true')<>'false'
     AND d->>'type' IN ('10','20','30','40','70','100')
     AND EXISTS (SELECT 1 FROM opt.campaign_cfg WHERE campaign_id=p_campaign AND network='kadam') THEN
    INSERT INTO opt.kd_traffic_config AS t (campaign_id,detected_type)
      VALUES (p_campaign,CASE WHEN d->>'type'='70' THEN 'preroll' ELSE 'popunder' END)
      ON CONFLICT (campaign_id) DO UPDATE SET detected_type=excluded.detected_type;
    PERFORM opt.apply_kd_traffic_type();
  END IF;
END $$;

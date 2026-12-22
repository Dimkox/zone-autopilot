-- Смена BASE_CPM в .env применяется к уже созданной кампании. Ставку из кабинета, загруженную позже, не затирает.
SET search_path=opt;
ALTER TABLE opt.campaign_cfg ADD COLUMN initial_cpm float8;

CREATE OR REPLACE FUNCTION sync_config(p jsonb) RETURNS int LANGUAGE plpgsql AS $$
DECLARE id text; n int := 0;
  m text := coalesce(nullif(p->>'mode',''),'auto');
  tm float8 := coalesce(nullif(p->>'target_lead','')::float8, 0.69);
  tq float8 := coalesce(nullif(p->>'target_qual','')::float8, 2.78);
  ts float8 := coalesce(nullif(p->>'target_cac','')::float8, 100);
  mx float8 := coalesce(nullif(p->>'max_cac','')::float8, 200);
  cpm float8 := coalesce(nullif(p->>'base_cpm','')::float8, 1.5);
  ho int := coalesce(nullif(p->>'holdout_percent','')::int, 0);
BEGIN
  FOR id IN SELECT DISTINCT trim(x) FROM unnest(string_to_array(coalesce(p->>'campaign_ids',''), ',')) x WHERE trim(x) <> '' LOOP
    IF id !~ '^[0-9]+$' THEN RAISE EXCEPTION 'YOUTARGET_CAMPAIGN_IDS: "%" не похоже на ID кампании', id; END IF;
    INSERT INTO opt.campaign_cfg AS c (campaign_id,mode,target_msg,target_qual,target_sale,max_cac,base_cpm,holdout_percent,initial_msg,initial_qual,initial_cpm)
    VALUES (id,m,tm,tq,ts,mx,cpm,ho,tm,tq,cpm)
    ON CONFLICT (campaign_id) DO UPDATE SET mode=m, target_sale=ts, max_cac=mx, holdout_percent=ho,
      target_msg  = CASE WHEN c.initial_msg  IS DISTINCT FROM tm THEN tm ELSE c.target_msg END,
      target_qual = CASE WHEN c.initial_qual IS DISTINCT FROM tq THEN tq ELSE c.target_qual END,
      base_cpm    = CASE WHEN c.initial_cpm  IS DISTINCT FROM cpm THEN cpm ELSE c.base_cpm END,
      initial_msg=tm, initial_qual=tq, initial_cpm=cpm, updated_at=now();
    n := n+1;
  END LOOP;
  IF n = 0 THEN RAISE EXCEPTION 'YOUTARGET_CAMPAIGN_IDS пуст: автопилоту нечем управлять'; END IF;
  -- кампании, убранные из .env, выключаются
  UPDATE opt.campaign_cfg SET mode='off', updated_at=now() WHERE network='youtarget' AND mode<>'off'
    AND NOT campaign_id = ANY (SELECT trim(x) FROM unnest(string_to_array(p->>'campaign_ids', ',')) x);
  RETURN n;
END $$;

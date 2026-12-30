-- 025: пометка «подозрительный лид».
-- Регистрация или продажа, чей клик пришёл через Private Relay/VPN (Cloudflare, Fastly, Akamai),
-- с хостинга или помечен Binom как датацентр, помечается, но не удаляется.
-- CPL в алерте считается по чистым лидам, подозрительные показываются отдельно.
-- Ставки и исключения эта миграция не трогает.
SET search_path = opt, public;

CREATE TABLE IF NOT EXISTS binom_lead (
  click_id text PRIMARY KEY,          -- в /conversions id строки и есть номер клика
  campaign_id text REFERENCES campaign_cfg ON DELETE SET NULL,
  binom_campaign_id text,
  spot_id text,                       -- token_11
  status text NOT NULL,
  kind text,                          -- message = лид, sale = продажа
  conversed_at timestamptz NOT NULL,
  isp text,
  organization text,
  connection text,
  binom_datacenter boolean,           -- флаг Binom, если журнал кликов его отдал; иначе NULL
  is_suspicious boolean NOT NULL DEFAULT false,
  suspicious_reason text,             -- private_relay_vpn | hosting | binom_datacenter
  checked_at timestamptz,             -- когда прочитана карточка клика
  attempts int NOT NULL DEFAULT 0,
  last_error text,
  loaded_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS binom_lead_camp_at ON binom_lead (campaign_id, conversed_at);

-- Лиды из binom_conv, по которым ещё нет карточки клика. Продажа тоже лид.
CREATE OR REPLACE FUNCTION opt.pending_lead_clicks(p_limit int DEFAULT 60) RETURNS jsonb
LANGUAGE sql STABLE AS $$
  SELECT coalesce(jsonb_agg(x.click_id ORDER BY x.conversed_at), '[]'::jsonb) FROM (
    SELECT b.conv_id AS click_id, b.conversed_at
    FROM opt.binom_conv b
    LEFT JOIN opt.binom_lead l ON l.click_id = b.conv_id
    WHERE b.kind IN ('message','sale')
      AND (l.click_id IS NULL OR l.checked_at IS NULL)
      AND coalesce(l.attempts, 0) < 5
    ORDER BY b.conversed_at
    LIMIT greatest(coalesce(p_limit, 60), 0)
  ) x
$$;

-- Карточки кликов: [{click_id, ok, spot_id, isp, organization, connection, binom_datacenter, is_suspicious, suspicious_reason, error}]
-- Кампания, статус и время берутся из binom_conv.
CREATE OR REPLACE FUNCTION opt.load_lead_marks(p jsonb) RETURNS int
LANGUAGE plpgsql AS $$
DECLARE n int := 0;
BEGIN
  IF p IS NULL OR jsonb_typeof(p) <> 'array' THEN RETURN 0; END IF;
  INSERT INTO opt.binom_lead(click_id, campaign_id, binom_campaign_id, spot_id, status, kind, conversed_at,
                             isp, organization, connection, binom_datacenter, is_suspicious, suspicious_reason,
                             checked_at, attempts, last_error, loaded_at)
  SELECT b.conv_id, b.campaign_id, b.binom_campaign_id,
         nullif(r->>'spot_id',''), b.status, b.kind, b.conversed_at,
         r->>'isp', r->>'organization', r->>'connection',
         CASE WHEN r->>'binom_datacenter' IN ('true','false') THEN (r->>'binom_datacenter')::boolean END,
         coalesce((r->>'is_suspicious')::boolean, false),
         nullif(r->>'suspicious_reason',''),
         CASE WHEN coalesce((r->>'ok')::boolean, false) THEN now() END,
         1,
         CASE WHEN coalesce((r->>'ok')::boolean, false) THEN NULL ELSE left(coalesce(r->>'error','нет карточки клика'), 200) END,
         now()
  FROM jsonb_array_elements(p) r
  JOIN opt.binom_conv b ON b.conv_id = r->>'click_id'
  ON CONFLICT (click_id) DO UPDATE SET
    campaign_id = excluded.campaign_id,
    binom_campaign_id = excluded.binom_campaign_id,
    status = excluded.status,
    kind = excluded.kind,
    conversed_at = excluded.conversed_at,
    spot_id = coalesce(excluded.spot_id, binom_lead.spot_id),
    isp = coalesce(excluded.isp, binom_lead.isp),
    organization = coalesce(excluded.organization, binom_lead.organization),
    connection = coalesce(excluded.connection, binom_lead.connection),
    binom_datacenter = coalesce(excluded.binom_datacenter, binom_lead.binom_datacenter),
    is_suspicious = CASE WHEN excluded.checked_at IS NOT NULL THEN excluded.is_suspicious ELSE binom_lead.is_suspicious END,
    suspicious_reason = CASE WHEN excluded.checked_at IS NOT NULL THEN excluded.suspicious_reason ELSE binom_lead.suspicious_reason END,
    checked_at = coalesce(excluded.checked_at, binom_lead.checked_at),
    attempts = binom_lead.attempts + 1,
    last_error = excluded.last_error,
    loaded_at = now();
  GET DIAGNOSTICS n = ROW_COUNT;
  -- статус мог смениться с reg на sale: обновляем из binom_conv
  UPDATE opt.binom_lead l SET status = b.status, kind = b.kind, conversed_at = b.conversed_at, campaign_id = b.campaign_id
    FROM opt.binom_conv b WHERE b.conv_id = l.click_id
      AND (l.status IS DISTINCT FROM b.status OR l.kind IS DISTINCT FROM b.kind OR l.campaign_id IS DISTINCT FROM b.campaign_id);
  RETURN n;
END $$;

-- Лиды Binom с пометкой. Для отчётов.
CREATE OR REPLACE VIEW opt.v_binom_leads AS
  SELECT b.conv_id AS click_id, b.campaign_id, b.binom_campaign_id, b.status, b.kind, b.conversed_at, b.geo,
         l.spot_id, l.isp, l.organization,
         coalesce(l.is_suspicious, false) AS is_suspicious, l.suspicious_reason,
         l.checked_at IS NOT NULL AS checked
  FROM opt.binom_conv b
  LEFT JOIN opt.binom_lead l ON l.click_id = b.conv_id
  WHERE b.kind IN ('message','sale');

-- Проверка цены лида за сегодня (МСК). Как в 024, но лиды делятся на чистые и подозрительные.
-- CPL = расход / чистые лиды. Условия алерта те же, только по чистым лидам.
CREATE OR REPLACE FUNCTION opt.cpl_alert_check(p_default float8 DEFAULT NULL, p_binom_ok boolean DEFAULT true) RETURNS int
LANGUAGE plpgsql AS $$
DECLARE
  c record; d date := (now() AT TIME ZONE 'Europe/Moscow')::date;
  sp float8; ld int; sus int; sa int; cpl float8; tg float8; prev record; n int := 0; seq int; why text; geo text; nm text;
  fresh boolean;
BEGIN
  IF NOT coalesce(p_binom_ok, false) THEN RETURN 0; END IF;
  FOR c IN SELECT * FROM opt.campaign_cfg WHERE network = 'trafficstars' AND mode <> 'off' ORDER BY campaign_id LOOP
    SELECT coalesce(sum(spend),0) INTO sp FROM opt.ts_hour_spend h
     WHERE h.campaign_id = c.campaign_id AND (h.hour_utc AT TIME ZONE 'Europe/Moscow')::date = d;
    SELECT exists (SELECT 1 FROM opt.ts_hour_spend h WHERE h.campaign_id = c.campaign_id AND h.loaded_at > now() - interval '3 hours') INTO fresh;
    IF NOT fresh THEN CONTINUE; END IF;

    SELECT count(*) FILTER (WHERE kind IN ('message','sale') AND NOT is_suspicious),
           count(*) FILTER (WHERE kind IN ('message','sale') AND is_suspicious),
           count(*) FILTER (WHERE kind = 'sale' AND NOT is_suspicious)
      INTO ld, sus, sa
      FROM opt.v_binom_leads b
     WHERE b.campaign_id = c.campaign_id AND (b.conversed_at AT TIME ZONE 'Europe/Moscow')::date = d;

    tg := opt.lead_target(c.campaign_id, p_default);
    cpl := CASE WHEN ld > 0 THEN sp / ld END;
    geo := opt.lead_geo(c.campaign_id);
    nm := coalesce(nullif(c.net_name,''), c.campaign_id);

    IF ld >= 2 AND cpl > tg THEN
      why := 'цена лида выше цели';
    ELSIF ld = 0 AND sp > 2 * tg THEN
      why := 'расход больше двух целей, чистых лидов нет';
    ELSE
      CONTINUE;
    END IF;

    SELECT * INTO prev FROM opt.cpl_alert_log a WHERE a.campaign_id = c.campaign_id AND a.day = d ORDER BY a.seq DESC LIMIT 1;
    IF FOUND THEN
      IF prev.cpl IS NULL OR cpl IS NULL OR cpl < prev.cpl * 1.5 THEN CONTINUE; END IF;
      seq := prev.seq + 1;
    ELSE
      seq := 1;
    END IF;

    INSERT INTO opt.cpl_alert_log(campaign_id, day, seq, spend, leads, cpl, target) VALUES (c.campaign_id, d, seq, sp, ld, cpl, tg);
    PERFORM opt.notify('alert', 'cpl:' || c.campaign_id || ':' || d || ':' || seq,
      format('Цена лида выше цели: %s (%s), кампания %s. Сегодня: расход $%s, чистых лидов %s, подозрительных лидов %s, продаж %s, CPL по чистым %s, цель $%s. Причина: %s.%s',
        nm, geo, c.campaign_id, round(sp::numeric, 2), ld, sus, sa,
        CASE WHEN cpl IS NULL THEN '—' ELSE '$' || round(cpl::numeric, 2) END,
        round(tg::numeric, 2), why,
        CASE WHEN seq > 1 THEN ' Повтор: CPL вырос на 50% или больше.' ELSE '' END));
    n := n + 1;
  END LOOP;
  RETURN n;
END $$;

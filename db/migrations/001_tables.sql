-- Все сутки считаются по Europe/Moscow: так режет статистику YouTarget. Деньги в USD.
CREATE SCHEMA IF NOT EXISTS opt;
SET search_path = opt, public;

CREATE TABLE campaign_cfg (
  campaign_id     text PRIMARY KEY,
  network         text NOT NULL DEFAULT 'youtarget',
  mode            text NOT NULL DEFAULT 'auto' CHECK (mode IN ('off','shadow','auto')),
  override_mode   text CHECK (override_mode IN ('off','shadow','auto')),  -- рубильник scripts/ctl.sh, важнее .env
  -- цели
  target_msg      float8 NOT NULL DEFAULT 0.69 CHECK (target_msg > 0),    -- цена лида (старт диалога), основная метрика
  target_qual     float8 NOT NULL DEFAULT 2.78 CHECK (target_qual > 0),   -- цена квалификации
  target_sale     float8 NOT NULL DEFAULT 100  CHECK (target_sale > 0),   -- желаемый CAC
  max_cac         float8 NOT NULL DEFAULT 200,                            -- потолок CAC
  initial_msg     float8,                                                 -- точка отсчёта для границ автокалибровки
  initial_qual    float8,
  -- статистика
  tol_msg         float8 NOT NULL DEFAULT 1.5,
  tol_qual        float8 NOT NULL DEFAULT 2.5,
  tol_sale        float8 NOT NULL DEFAULT 2.0,
  alpha           float8 NOT NULL DEFAULT 0.05 CHECK (alpha > 0 AND alpha < 0.5),
  alpha_strict    float8 NOT NULL DEFAULT 0.01 CHECK (alpha_strict > 0 AND alpha_strict < 0.5), -- крупные зоны и источники
  lookback_days   int    NOT NULL DEFAULT 60,
  sale_lag_days   int    NOT NULL DEFAULT 5,
  -- ставка
  bid_event       text   NOT NULL DEFAULT 'message' CHECK (bid_event IN ('message','qualified')),
  base_cpm        float8 NOT NULL DEFAULT 1.5 CHECK (base_cpm > 0),
  bid_share       float8 NOT NULL DEFAULT 0.8,
  prior_spend     float8 NOT NULL DEFAULT 15,
  weight_min      float8 NOT NULL DEFAULT 0.3,
  weight_max      float8 NOT NULL DEFAULT 1.0 CHECK (weight_max <= 1.0),  -- автомат никогда не поднимает ставку выше ставки кампании
  weight_step     float8 NOT NULL DEFAULT 0.1,
  weight_min_imps int    NOT NULL DEFAULT 1000,
  -- предохранители
  max_kill_share  float8 NOT NULL DEFAULT 0.15,
  kill_floor      float8 NOT NULL DEFAULT 10,    -- суточный лимит отключений не меньше этой суммы расхода за 7 дней
  retest_days     int    NOT NULL DEFAULT 30,
  holdout_percent int    NOT NULL DEFAULT 0 CHECK (holdout_percent BETWEEN 0 AND 50),
  lead_stop_spend float8 NOT NULL DEFAULT 150,   -- с какого расхода за 7 дней можно остановить кампанию по цене лида
  -- состояние автопилота
  quality_through date,
  events_loaded_at timestamptz,
  spend_loaded_at timestamptz,
  net_editable    boolean,
  net_lock_reason text,
  coeff_scale     float8 CHECK (coeff_scale IN (1,100)),  -- в каких единицах сеть отдаёт 100% ставки; определяется сама
  canary_filter   boolean NOT NULL DEFAULT false,
  canary_coeff    boolean NOT NULL DEFAULT false,
  fail_streak     int NOT NULL DEFAULT 0,
  breaker_until   timestamptz,
  paused_at       timestamptz,
  paused_rule     text,
  last_day_done   date,
  last_calibration date,
  created_at      timestamptz NOT NULL DEFAULT now(),
  updated_at      timestamptz NOT NULL DEFAULT now(),
  CHECK (max_cac >= target_sale)
);
-- Трафик не из YouTarget: события опознаны, но решений по нему нет
INSERT INTO campaign_cfg (campaign_id, network, mode) VALUES ('other','other','off');

CREATE TABLE zone_spend (
  campaign_id text NOT NULL REFERENCES campaign_cfg,
  zone_id     text NOT NULL,
  source_id   text GENERATED ALWAYS AS (split_part(zone_id, ':', 1)) STORED,
  stat_date   date NOT NULL,
  impressions bigint NOT NULL DEFAULT 0 CHECK (impressions >= 0),
  spend       numeric(14,6) NOT NULL DEFAULT 0 CHECK (spend >= 0),
  loaded_at   timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (campaign_id, zone_id, stat_date)
);
CREATE INDEX ON zone_spend (campaign_id, stat_date);

CREATE TABLE zone_net (
  campaign_id text NOT NULL REFERENCES campaign_cfg,
  zone_id     text NOT NULL,
  enabled     boolean NOT NULL,
  coeff_raw   float8,
  bid_mode    text,
  seen_at     timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (campaign_id, zone_id)
);

CREATE TABLE click (
  subid       text PRIMARY KEY,
  campaign_id text NOT NULL REFERENCES campaign_cfg,
  zone_id     text NOT NULL DEFAULT '',
  clicked_at  timestamptz NOT NULL
);
CREATE INDEX ON click (campaign_id, zone_id, clicked_at);

CREATE TABLE event (
  id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  subid       text NOT NULL REFERENCES click ON DELETE CASCADE,
  type        text NOT NULL CHECK (type IN ('message','qualified','sale')),
  ext_id      text NOT NULL DEFAULT '',
  happened_at timestamptz NOT NULL,
  received_at timestamptz NOT NULL DEFAULT now(),
  amount      numeric(12,2),
  UNIQUE (subid, type, ext_id)
);
CREATE INDEX ON event (type, received_at);

CREATE TABLE status_map (
  status text PRIMARY KEY,
  type   text CHECK (type IN ('message','qualified','unqualified','sale'))  -- NULL = игнорировать
);
INSERT INTO status_map VALUES
  ('lead','message'),                                   -- старт диалога, шлёт бот
  ('reg','qualified'),('registration','qualified'),     -- этап «Квалифицированный лид» в CRM
  ('reject','unqualified'),('rejected','unqualified'),  -- сделку вернули с этапа
  ('sale','sale'),('trash',NULL);
CREATE TABLE unknown_status (status text PRIMARY KEY, seen bigint NOT NULL DEFAULT 1, last_seen timestamptz NOT NULL DEFAULT now());

-- Действует последняя по времени запись; порядок загрузки и случайные tid не важны
CREATE TABLE qual_log (
  conv_id text PRIMARY KEY, subid text NOT NULL REFERENCES click ON DELETE CASCADE,
  ok boolean NOT NULL, at timestamptz NOT NULL);
CREATE INDEX ON qual_log (subid, at);

CREATE TABLE zone_state (
  campaign_id text NOT NULL REFERENCES campaign_cfg,
  zone_id     text NOT NULL,
  state       text NOT NULL DEFAULT 'active' CHECK (state IN ('active','killed','probation')),
  weight      float8 NOT NULL DEFAULT 1,
  locked      boolean NOT NULL DEFAULT false,
  lock_reason text,
  kill_rule   text,
  kill_p      float8,
  stats_from  date NOT NULL DEFAULT '2000-01-01',
  since       timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (campaign_id, zone_id)
);

CREATE TABLE run (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  campaign_id text NOT NULL REFERENCES campaign_cfg,
  day date NOT NULL DEFAULT current_date,
  started_at timestamptz NOT NULL DEFAULT now(),
  healthy boolean NOT NULL,
  health jsonb NOT NULL
);

CREATE TABLE decision (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  run_id bigint REFERENCES run,
  campaign_id text NOT NULL REFERENCES campaign_cfg,
  level   text NOT NULL DEFAULT 'zone' CHECK (level IN ('zone','campaign')),
  unit_id text NOT NULL,
  action  text NOT NULL CHECK (action IN ('kill','restore','retest','weight','pause','resume')),
  rule    text NOT NULL,
  spend float8, events bigint, expected float8, p_value float8,
  old_weight float8, new_weight float8,
  status  text NOT NULL DEFAULT 'queued' CHECK (status IN ('shadow','queued','sending','applied','failed','expired')),
  attempts int NOT NULL DEFAULT 0,
  claimed_at timestamptz, applied_at timestamptz,
  api_response jsonb,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX decision_open ON decision (campaign_id, level, unit_id) WHERE status IN ('queued','sending');
CREATE INDEX ON decision (campaign_id, unit_id, action, status);

CREATE TABLE target_log (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  campaign_id text NOT NULL REFERENCES campaign_cfg, at timestamptz NOT NULL DEFAULT now(),
  old_msg float8, new_msg float8, old_qual float8, new_qual float8, basis jsonb);

-- Исходящие уведомления. dedupe_key не даёт слать одно и то же
CREATE TABLE outbox (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  dedupe_key text UNIQUE, level text NOT NULL CHECK (level IN ('info','warn','alert')),
  body text NOT NULL, created_at timestamptz NOT NULL DEFAULT now(), sent_at timestamptz);
CREATE INDEX ON outbox (id) WHERE sent_at IS NULL;

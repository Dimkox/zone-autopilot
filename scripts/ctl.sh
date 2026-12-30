#!/bin/sh
# Пульт управления. Рубильник действует сразу и важнее .env.
set -eu
cd "$(dirname "$0")/.."
if [ -n "${OPT_PSQL:-}" ]; then db() { $OPT_PSQL "$@"; }; else db() { docker compose exec -T postgres psql -U optimizer -d optimizer "$@"; }; fi
q() { db -X -v ON_ERROR_STOP=1 "$@"; }
case "${1:-help}" in
  off|shadow|auto|env) echo "SELECT opt.set_override(:'m') AS campaigns;" | q -q -v m="$1"; echo "режим: $1";;
  status) q -q <<'SQL'
\pset null '—'
SELECT campaign_id AS кампания, mode AS режим, round(spend::numeric,2) AS расход, leads AS лиды, round(cost_per_lead::numeric,2) AS лид, quals AS квалы, sales AS продажи, round(cac::numeric) AS cac, lead_status, sale_status, paused_at::timestamp(0) AS пауза FROM opt.v_campaign_status;
SELECT campaign_id AS кампания, network AS сеть, last_day_done AS расчёт, quality_through AS разобрано_по, spend_loaded_at::timestamp(0) AS расход, events_loaded_at::timestamp(0) AS keitaro, breaker_until::timestamp(0) AS предохранитель_до, canary_filter AS блок_проверен, CASE network WHEN 'youtarget' THEN canary_coeff END AS ставка_проверена, filter_id AS чёрный_список FROM opt.campaign_cfg WHERE network<>'other' AND managed ORDER BY 1;
SELECT c.campaign_id AS кампания, b.seen AS визиты_видны, b.usable AS клики_ленда_годятся, round((100*b.ctr)::numeric,1) AS ctr_ленда, round((100*b.blind_spend/nullif(b.spend,0))::numeric) AS слепой_расход_проц, c.net_pay_model AS оплата, c.base_cpm AS ставка, c.max_cpm AS потолок, c.bid_note AS ставкой_не_управляю, c.day_limit AS дневной_лимит, c.ramp_hold AS не_поднимать_до FROM opt.campaign_cfg c, opt.click_basis(c.campaign_id) b WHERE c.network<>'other' AND c.managed ORDER BY 1;
SELECT status, action, count(*) FROM opt.decision WHERE created_at > now()-interval '7 days' GROUP BY 1,2 ORDER BY 1,2;
SQL
  ;;
  runs) q -q -c "SELECT r.id AS расчёт, r.campaign_id AS кампания, r.started_at::timestamp(0) AS когда, r.healthy AS данные_ок, count(d.id) AS решений, count(d.id) FILTER (WHERE d.status='applied') AS применено FROM opt.run r LEFT JOIN opt.decision d ON d.run_id=r.id GROUP BY r.id ORDER BY r.id DESC LIMIT 15";;
  zones) echo "SELECT zone_id, state, weight, locked, round(spend::numeric,2) spend, (SELECT visits FROM opt.v_zone_click k WHERE k.campaign_id=v.campaign_id AND k.zone_id=v.zone_id) visits, (SELECT lp_clicks FROM opt.v_zone_click k WHERE k.campaign_id=v.campaign_id AND k.zone_id=v.zone_id) lp_clicks, msgs leads, quals, sales, kill_rule FROM opt.v_zone v WHERE campaign_id=:'c' ORDER BY spend DESC LIMIT 50;" | q -q -v c="${2:?кампания}";;
  holdout) q -q -c "SELECT * FROM opt.v_holdout ORDER BY 1,2";;
  rollback) printf '%s\n' "SELECT opt.rollback_run(:'r'::bigint) AS откатываю;" "SELECT * FROM opt.rollback_status(:'r'::bigint);" | q -q -v r="${2:?номер расчёта, см. runs}";;
  resume) echo "SELECT opt.request_resume(:'c');" | q -qAt -v c="${2:?кампания}"; echo "возобновлю в ближайшие 10 минут";;
  unlock) echo "UPDATE opt.zone_state SET locked=false, lock_reason=NULL WHERE campaign_id=:'c' AND zone_id=:'z' RETURNING zone_id;" | q -q -v c="${2:?кампания}" -v z="${3:?зона}";;
  *) echo "status | runs | zones КАМПАНИЯ | holdout | off | shadow | auto | env | rollback РАСЧЁТ | resume КАМПАНИЯ | unlock КАМПАНИЯ ЗОНА   (кампании ReachEffect: re и номер, например re123)";;
esac

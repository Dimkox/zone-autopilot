-- 023: флаги в строке для preflight идут по номеру.
-- В представлении флаги сортировались как текст, поэтому «47 (название неизвестно)» стояло после «334 …».
-- ts_flags_line() берёт готовый список из представления, сама функция не меняется.
SET search_path = opt, public;

CREATE OR REPLACE VIEW v_ts_flags AS
SELECT c.campaign_id, c.net_id, coalesce(c.net_countries, c.net_name, c.campaign_id) AS label,
       (SELECT count(*) FROM opt.ts_banner_flags f WHERE f.campaign_id=c.campaign_id) AS banners,
       (SELECT count(*) FROM opt.ts_banner_flags f WHERE f.campaign_id=c.campaign_id AND cardinality(f.flags)>0) AS flagged,
       -- название зависит только от номера, поэтому отдельные номера дают отдельные названия
       (SELECT string_agg(s.name, ', ' ORDER BY s.flag_id)
          FROM (SELECT DISTINCT x AS flag_id, opt.ts_flag_name(x) AS name
                  FROM opt.ts_banner_flags f, unnest(f.flags) x WHERE f.campaign_id=c.campaign_id) s) AS flags,
       (SELECT max(f.seen_at) FROM opt.ts_banner_flags f WHERE f.campaign_id=c.campaign_id) AS seen_at
FROM opt.campaign_cfg c WHERE c.network='trafficstars' AND c.mode <> 'off';

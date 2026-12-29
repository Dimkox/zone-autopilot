// Адаптер Remoby Public API (https://api.remoby.com/v1). Только чтение.
// Документация: https://api.remoby.com/openapi.yaml
// Зона = placement_id (token_11 = {{.PlacementID}} в источнике Binom Remoby_9).
// Исключение и своя цена задаются на traffic_unit_id (token_1), не на placement_id.
'use strict';

const DEFAULT_API_URL = 'https://api.remoby.com/v1';
const DEFAULT_TIMEOUT = 20000;
const STATS_COLUMNS = ['impressions', 'clicks', 'cost'];
const STATS_GROUP_BY = ['placement_id', 'traffic_unit_id'];

function num(v) {
  if (v === null || v === undefined || v === '') return null;
  if (typeof v === 'number') return Number.isFinite(v) ? v : null;
  const s = String(v).trim();
  if (!/^-?[0-9]+([.][0-9]+)?$/.test(s)) return null;
  return Number(s);
}

function problemText(status, body) {
  if (body && typeof body === 'object') {
    const t = [body.title, body.detail].filter(Boolean).join(': ');
    if (t) return 'HTTP ' + status + ' ' + t;
  }
  return 'HTTP ' + status;
}

function isProblem(body) {
  return Boolean(body && typeof body === 'object' && !Array.isArray(body) && body.title && body.status !== undefined && !Array.isArray(body.rows));
}

// Строки статистики -> зоны placement_id. placement_id 0 = пустой placement.
function parseStats(payload) {
  if (payload == null) return [];
  if (isProblem(payload)) throw new Error('Remoby: ' + problemText(payload.status, payload));
  const rows = Array.isArray(payload) ? payload : payload.rows;
  if (!Array.isArray(rows)) throw new Error('Remoby: unexpected stats payload');
  return rows.map(r => {
    const p = r && r.placement_id !== undefined && r.placement_id !== null ? String(r.placement_id).trim() : '';
    return {
      placement_id: p === '0' ? '' : p,
      traffic_unit_id: r && r.traffic_unit_id !== undefined && r.traffic_unit_id !== null ? String(r.traffic_unit_id).trim() : '',
      impressions: Math.max(0, num(r && r.impressions) || 0),
      clicks: Math.max(0, num(r && r.clicks) || 0),
      spend: Math.max(0, num(r && r.cost) || 0),
    };
  });
}

function excludedTrafficUnits(payload) {
  const items = payload && Array.isArray(payload.items) ? payload.items : [];
  return items.filter(x => x && x.status === 'excluded').map(x => String(x.traffic_unit_id));
}

function extractCampaignInfo(payload, campaignId) {
  if (!payload || typeof payload !== 'object') throw new Error('Remoby: empty campaign list');
  if (isProblem(payload)) throw new Error('Remoby: ' + problemText(payload.status, payload));
  let d = payload;
  if (Array.isArray(payload.items)) {
    d = payload.items.find(x => campaignId === undefined || String(x && x.id) === String(campaignId)) || null;
    if (!d) throw new Error('Remoby: campaign ' + campaignId + ' not in list');
  }
  return {
    id: String(d.id ?? ''),
    name: String(d.name ?? ''),
    status: String(d.status ?? ''),
    is_running: d.status === 'active',
    managed_type: String(d.managed_type ?? ''),
    pricing_model: String(d.pricing_model ?? ''),
    adv_type: String(d.adv_type ?? ''),
    bid: num(d.price) || 0,
    day_limit: num(d.limit_daily_budget) || 0,
    url: String(d.target_url ?? ''),
  };
}

function statsBody(campaignId, day, tzShift = 0) {
  return {
    filters: {
      date_from: day,
      date_to: day,
      campaign_id: { values: [Number(campaignId)] },
      timezone_shift: Number(tzShift) || 0,
    },
    group_by: STATS_GROUP_BY.slice(),
    columns: STATS_COLUMNS.slice(),
  };
}

const sleep = ms => new Promise(r => setTimeout(r, ms));

// GET/POST только на чтение. 429: ждём Retry-After (не больше 60 с) и повторяем, до 3 попыток.
async function remobyRequest(apiUrl, apiKey, method, path, body, fetchImpl = fetch, sleepImpl = sleep) {
  if (method !== 'GET' && !(method === 'POST' && path === '/advertiser/stats')) {
    throw new Error('Remoby: only read requests are allowed, got ' + method + ' ' + path);
  }
  const base = String(apiUrl || DEFAULT_API_URL).replace(/\/+$/, '');
  for (let attempt = 1; ; attempt++) {
    const res = await fetchImpl(base + path, {
      method,
      headers: { Authorization: 'Bearer ' + String(apiKey || ''), Accept: 'application/json', 'Content-Type': 'application/json' },
      body: body === undefined ? undefined : JSON.stringify(body),
      signal: AbortSignal.timeout(DEFAULT_TIMEOUT),
    });
    if (res.status === 429 && attempt < 3) {
      const ra = Number(res.headers && typeof res.headers.get === 'function' ? res.headers.get('retry-after') : 1);
      await sleepImpl(Math.min(Number.isFinite(ra) && ra > 0 ? ra : 1, 60) * 1000);
      continue;
    }
    let data = null;
    try { data = await res.json(); } catch {}
    return { status: res.status, body: data };
  }
}

async function fetchStatsDay(apiUrl, apiKey, campaignId, day, tzShift = 0, fetchImpl = fetch, sleepImpl = sleep) {
  const r = await remobyRequest(apiUrl, apiKey, 'POST', '/advertiser/stats', statsBody(campaignId, day, tzShift), fetchImpl, sleepImpl);
  if (r.status !== 200 || !r.body) throw new Error('Remoby stats ' + campaignId + ' ' + day + ': ' + problemText(r.status, r.body));
  return r.body;
}

module.exports = {
  DEFAULT_API_URL, STATS_COLUMNS, STATS_GROUP_BY,
  num, problemText, parseStats, excludedTrafficUnits, extractCampaignInfo, statsBody, remobyRequest, fetchStatsDay,
};

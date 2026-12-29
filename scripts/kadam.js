// Адаптер Kadam Advertiser API v1 (https://partners.kadam.net/api/v1). Только чтение.
'use strict';

const DEFAULT_API_URL = 'https://partners.kadam.net/api/v1';
const DEFAULT_TIMEOUT = 20000;

const PAYMENT_MODELS = { 0: 'CPC', 2: 'CPM', 4: 'CPA Target' };
const FORMATS = { 10: 'Native', 20: 'Banner', 30: 'Push', 40: 'Popunder', 70: 'Video', 100: 'In-Page Push' };
// 10 = Active; остальные статусы значат, что кампания не крутится
const ACTIVE_STATUS = 10;

function num(v) {
  if (v === null || v === undefined) return null;
  if (typeof v === 'number') return Number.isFinite(v) ? v : null;
  const s = String(v).replace(/[^0-9.-]/g, '');
  if (!/^-?[0-9]+([.][0-9]+)?$/.test(s)) return null;
  return Number(s);
}

function rowsOf(payload) {
  if (Array.isArray(payload)) return payload;
  if (payload && typeof payload === 'object') {
    if (payload.success === false) throw new Error('Kadam: error response');
    const body = payload.data && typeof payload.data === 'object' ? payload.data : payload;
    if (Array.isArray(body.rows)) return body.rows;
  }
  throw new Error('Kadam: unexpected sites payload');
}

// Расход площадки. spending — деньги, посчитанные сетью (верно и для CPC, и для CPM).
// Если spending нет: CPM = views * CPM / 1000, иначе clicks * CPC.
function siteSpend(row, paymentModel) {
  const spending = num(row?.spending);
  if (spending !== null) return Math.max(0, spending);
  if (String(paymentModel || '').toUpperCase() === 'CPM') {
    return Math.max(0, (num(row?.views) || 0) * (num(row?.CPM) || 0) / 1000);
  }
  return Math.max(0, (num(row?.clicks) || 0) * (num(row?.CPC) || 0));
}

function parseSitesReport(payload, paymentModel) {
  return rowsOf(payload)
    .filter(r => r && r.macrosId !== 'fullResult')
    .map(r => ({
      site_id: String(r.macrosId ?? r.site_id ?? '').trim(),
      views: Math.max(0, num(r.views) || 0),
      clicks: Math.max(0, num(r.clicks) || 0),
      spend: siteSpend(r, paymentModel),
      blocked: Boolean(r.isInBlackList),
    }));
}

function extractCampaignInfo(payload) {
  if (!payload || typeof payload !== 'object') throw new Error('Kadam: empty campaign card');
  const d = payload.data && typeof payload.data === 'object' ? payload.data : payload;
  const bids = Array.isArray(d.bids) ? d.bids.map(b => num(b?.bid)).filter(b => b !== null) : [];
  const countries = Array.isArray(d.bids) ? [...new Set(d.bids.flatMap(b => Array.isArray(b?.countries) ? b.countries : []))] : [];
  const status = num(d.status);
  return {
    id: String(d.id ?? ''),
    name: String(d.name ?? ''),
    status,
    is_running: status === ACTIVE_STATUS,
    format: FORMATS[d.type] || String(d.type ?? ''),
    payment_model: PAYMENT_MODELS[d.cpType] || String(d.cpType ?? ''),
    bid: bids.length ? Math.max(...bids) : 0,
    countries,
    day_limit: num(d.dayMoneyLimit) || 0,
    url: String(d.url ?? ''),
  };
}

// Смещение часового пояса аккаунта (часы от UTC) -> имя зоны Postgres
function tzName(offset) {
  const o = Number(offset);
  if (!Number.isFinite(o) || o === 0) return 'UTC';
  return 'Etc/GMT' + (o > 0 ? '-' : '+') + Math.abs(o);
}

async function kadamRequest(apiUrl, apiKey, method, path, body, fetchImpl = fetch) {
  const base = String(apiUrl || DEFAULT_API_URL).replace(/\/+$/, '');
  const res = await fetchImpl(base + path, {
    method,
    headers: { Authorization: 'Bearer ' + String(apiKey || ''), Accept: 'application/json', 'Content-Type': 'application/json' },
    body: body === undefined ? undefined : JSON.stringify(body),
    signal: AbortSignal.timeout(DEFAULT_TIMEOUT),
  });
  let data = null;
  try { data = await res.json(); } catch {}
  return { status: res.status, body: data };
}

// Все страницы отчёта по площадкам за один день одной кампании
async function fetchSitesDay(apiUrl, apiKey, campaignId, day, tzOffset = 0, fetchImpl = fetch) {
  const rows = [];
  let page = 1, more = true;
  while (more && page <= 100) {
    const r = await kadamRequest(apiUrl, apiKey, 'POST', '/stats/sites', {
      page, perPage: 500,
      filters: { campaignIds: [Number(campaignId)], dateFrom: day, dateTo: day, timezone: Number(tzOffset) || 0 },
    }, fetchImpl);
    if (r.status !== 200 || !r.body || r.body.success === false) throw new Error('Kadam stats/sites ' + campaignId + ' ' + day + ': HTTP ' + r.status);
    const d = r.body.data || {};
    rows.push(...(d.rows || []));
    more = Boolean(d.isHasNextPage);
    page++;
  }
  return { data: { rows, isHasNextPage: more } };
}

module.exports = { DEFAULT_API_URL, PAYMENT_MODELS, FORMATS, num, siteSpend, parseSitesReport, extractCampaignInfo, tzName, kadamRequest, fetchSitesDay };

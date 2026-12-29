// Адаптер Binom v2 Public API (/public/api/v1/*, заголовок api-key). Только чтение.
'use strict';

const DEFAULT_TIMEOUT = 30000;

function parseCampaignMap(raw) {
  const binomToNet = new Map();
  const netToBinom = new Map();
  for (const pair of String(raw || '').split(',').map(s => s.trim()).filter(Boolean)) {
    const idx = pair.indexOf(':');
    if (idx <= 0) continue;
    const bId = pair.slice(0, idx).trim();
    const nId = pair.slice(idx + 1).trim();
    if (!bId || !nId) continue;
    binomToNet.set(bId, nId);
    if (!netToBinom.has(nId)) netToBinom.set(nId, []);
    netToBinom.get(nId).push(bId);
  }
  return { binomToNet, netToBinom };
}

function shortTokenKey(tokenName) {
  const m = String(tokenName || '').match(/^token_(\d+)$/i);
  return m ? `t${m[1]}` : null;
}

function extractToken(row, tokenName) {
  if (!row || !tokenName) return '';
  if (row[tokenName] !== undefined && row[tokenName] !== null) return String(row[tokenName]);
  const shortKey = shortTokenKey(tokenName);
  if (shortKey && row[shortKey] !== undefined && row[shortKey] !== null) return String(row[shortKey]);
  if (row.tokens && typeof row.tokens === 'object') {
    if (row.tokens[tokenName] !== undefined && row.tokens[tokenName] !== null) return String(row.tokens[tokenName]);
    if (shortKey && row.tokens[shortKey] !== undefined && row.tokens[shortKey] !== null) return String(row.tokens[shortKey]);
    const idx = tokenName.replace(/^token_/i, '');
    if (row.tokens[idx] !== undefined && row.tokens[idx] !== null) return String(row.tokens[idx]);
  }
  return '';
}

function normalizeConversion(row, opts = {}) {
  const zoneToken = opts.zoneToken || 'token_1';
  const campaignToken = opts.campaignToken || 'token_2';
  const zoneCol = opts.zoneCol || zoneToken;
  const campaignCol = opts.campaignCol || campaignToken;
  const binomToNet = opts.campaignMap?.binomToNet || new Map();

  // в /conversions нет click_id: id строки и есть номер клика
  const subId = String(row.click_id ?? row.clickid ?? row.sub_id ?? row.clickId ?? (row.conversed_at !== undefined ? row.id : '') ?? '').trim();
  const rawStatus = row.status ?? row.cnv_status ?? row.conversion_status ?? 'lead';
  const status = String(rawStatus || 'lead').trim().toLowerCase() || 'lead';
  const clickDt = row.click_time ?? row.click_datetime ?? row.clickDate ?? row.click_date ?? (row.conversed_at !== undefined ? row.clicked_at : '') ?? '';
  const postbackDt = row.postback_time ?? row.postback_datetime ?? row.conversed_at ?? row.date ?? row.created_at ?? row.createdAt ?? clickDt ?? '';
  const convId = String(row.id ?? row.conversion_id ?? row.cnv_id ?? (subId ? `${subId}:${status}:${postbackDt}` : '')).trim();
  const revenue = row.payout ?? row.revenue ?? null;

  const zone = extractToken(row, zoneToken);
  let campaign = extractToken(row, campaignToken);
  if (!campaign) {
    const bCampId = String(row.campaign_id ?? row.campaignId ?? ((String(row.campaign ?? '').match(/\(id:(\d+)\)/) || [])[1] ?? '')).trim();
    if (bCampId && binomToNet.has(bCampId)) campaign = binomToNet.get(bCampId);
  }

  return {
    conversion_id: convId,
    sub_id: subId,
    status,
    click_datetime: clickDt ? String(clickDt) : '',
    postback_datetime: postbackDt ? String(postbackDt) : '',
    revenue: revenue === '' ? null : revenue,
    [zoneCol]: zone,
    [campaignCol]: campaign,
  };
}

function normalizeVisitsReport(reportsByCampaign, opts = {}) {
  const zoneCol = opts.zoneCol || opts.zoneToken || 'token_1';
  const campaignCol = opts.campaignCol || opts.campaignToken || 'token_2';
  const binomToNet = opts.campaignMap?.binomToNet || new Map();

  const rows = [];
  let total = 0;

  for (const item of reportsByCampaign) {
    const bCampId = String(item.binomCampaignId || '');
    const body = item.body;
    if (!body || !Array.isArray(body.report)) {
      return { error: body?.errors?.message || body?.message || 'неожиданный ответ Binom report/campaign' };
    }
    const mappedCampaign = binomToNet.get(bCampId) || '';
    const count = body.totals && body.totals.total_count !== undefined && body.totals.total_count !== null
      ? Number(body.totals.total_count)
      : body.report.length;
    total += Number.isFinite(count) ? count : body.report.length;

    for (const r of body.report) {
      if (!r || r.id === 'totals') continue;
      const zone = String(r.name ?? r[opts.zoneToken || 'token_1'] ?? '').trim();
      const camp = mappedCampaign || String(r[opts.campaignToken || 'token_2'] ?? '').trim();
      rows.push({
        [zoneCol]: zone,
        [campaignCol]: camp,
        clicks: Number(r.clicks ?? 0),
        lp_clicks: Number(r.lander_clicks ?? r.lp_clicks ?? 0),
        bots: Number(r.bots ?? 0),
      });
    }
  }

  return { rows, total };
}

function buildQuery(params) {
  const sp = new URLSearchParams();
  for (const [k, v] of Object.entries(params || {})) {
    if (v === undefined || v === null || v === '') continue;
    if (Array.isArray(v)) {
      for (const item of v) sp.append(k, String(item));
    } else {
      sp.append(k, String(v));
    }
  }
  const qs = sp.toString();
  return qs ? '?' + qs : '';
}

function parseBinomProxy(proxy) {
  let parsed;
  try { parsed = new URL(proxy); } catch {
    throw new Error('BINOM_PROXY должен быть HTTP URL прокси');
  }
  if (parsed.protocol !== 'http:' || !parsed.hostname) {
    throw new Error('BINOM_PROXY должен быть HTTP URL прокси');
  }
  return parsed;
}

function proxyFetch(target, options, proxy) {
  const http = require('node:http');
  const https = require('node:https');
  const tls = require('node:tls');
  const net = require('node:net');
  const zlib = require('node:zlib');
  const url = new URL(target);
  const prx = parseBinomProxy(proxy);
  const signal = options.signal;

  return new Promise((resolve, reject) => {
    const sockets = new Set();
    let done = false;
    const track = s => { if (s) sockets.add(s); return s; };
    const cleanup = () => {
      done = true;
      if (signal) signal.removeEventListener('abort', abort);
    };
    const fail = err => {
      if (done) return;
      cleanup();
      for (const s of sockets) s.destroy();
      reject(err);
    };
    const abort = () => fail(signal.reason || new Error('Binom request aborted'));
    if (signal) {
      if (signal.aborted) return fail(signal.reason || new Error('Binom request aborted'));
      signal.addEventListener('abort', abort, { once: true });
    }
    try {
      if (url.protocol !== 'https:' && url.protocol !== 'http:') throw new Error('Неверный BINOM_URL');
      const proxyHeaders = {};
      if (prx.username || prx.password) {
        const auth = decodeURIComponent(prx.username) + ':' + decodeURIComponent(prx.password);
        proxyHeaders['proxy-authorization'] = 'Basic ' + Buffer.from(auth).toString('base64');
      }
      const proxyHost = prx.hostname.replace(/^\[|\]$/g, '');
      const host = url.hostname.replace(/^\[|\]$/g, '');
      const port = Number(url.port || (url.protocol === 'https:' ? 443 : 80));

      const receive = res => {
        const chunks = [];
        res.on('data', c => chunks.push(c));
        res.on('error', fail);
        res.on('end', () => {
          if (done) return;
          try {
            let body = Buffer.concat(chunks);
            const encoding = String(res.headers['content-encoding'] || '').toLowerCase();
            if (encoding === 'gzip') body = zlib.gunzipSync(body);
            else if (encoding === 'deflate') body = zlib.inflateSync(body);
            else if (encoding === 'br') body = zlib.brotliDecompressSync(body);
            else if (encoding && encoding !== 'identity') throw new Error('Неподдерживаемое сжатие ответа Binom');
            const status = res.statusCode;
            const response = new Response([204, 205, 304].includes(status) ? null : body, { status });
            cleanup();
            for (const s of sockets) s.destroy();
            resolve(response);
          } catch (e) { fail(e); }
        });
      };

      const headers = { ...options.headers, 'accept-encoding': 'identity', connection: 'close' };
      if (url.protocol === 'http:') {
        const req = http.request({
          host: proxyHost, port: Number(prx.port || 80),
          method: 'GET', path: url.href, agent: false,
          headers: { ...headers, host: url.host, ...proxyHeaders },
        }, receive);
        req.on('socket', track);
        req.on('error', fail);
        req.end();
        return;
      }

      const authority = (net.isIPv6(host) ? '[' + host + ']' : host) + ':' + port;
      const connect = http.request({
        host: proxyHost, port: Number(prx.port || 80),
        method: 'CONNECT', path: authority, agent: false,
        headers: { host: authority, ...proxyHeaders },
      });
      connect.on('socket', track);
      connect.on('error', fail);
      connect.on('connect', (res, socket, head) => {
        track(socket);
        if (done) return socket.destroy();
        if (res.statusCode !== 200) return fail(new Error('Binom proxy CONNECT: HTTP ' + res.statusCode));
        if (head && head.length) socket.unshift(head);
        const secure = track(tls.connect({
          socket, servername: net.isIP(host) ? undefined : host,
          rejectUnauthorized: true,
        }));
        secure.on('error', fail);
        secure.once('secureConnect', () => {
          if (done) return;
          const agent = new https.Agent({ keepAlive: false });
          agent.createConnection = () => secure;
          const req = https.request({
            host, port, servername: net.isIP(host) ? undefined : host,
            method: 'GET', path: url.pathname + url.search,
            headers: { ...headers, host: url.host },
            agent,
          }, receive);
          req.on('error', fail);
          req.end();
        });
      });
      connect.end();
    } catch (e) { fail(e); }
  });
}

async function binomRequest(baseUrl, apiKey, endpoint, params = {}, opts = {}) {
  const root = String(baseUrl || '').replace(/\/+$/, '');
  const url = `${root}/public/api/v1${endpoint}${buildQuery(params)}`;
  const proxy = String(opts.proxy !== undefined ? opts.proxy : (process.env.BINOM_PROXY || '')).trim();
  const fetchFn = opts.fetch || (proxy ? (target, options) => proxyFetch(target, options, proxy) : fetch);
  const r = await fetchFn(url, {
    method: 'GET',
    headers: { 'api-key': String(apiKey || '') },
    signal: AbortSignal.timeout(opts.timeoutMs || DEFAULT_TIMEOUT),
  });
  let body = null;
  try { body = await r.json(); } catch {}
  return { status: r.status, body, url };
}

async function listCampaigns(baseUrl, apiKey, opts = {}) {
  const res = await binomRequest(baseUrl, apiKey, '/info/campaign', {}, opts);
  if (res.status !== 200 || !Array.isArray(res.body)) {
    return { ok: false, status: res.status, body: res.body, campaigns: [] };
  }
  const campaigns = res.body.filter(c => c && c.id !== 'totals' && !c.is_deleted);
  return { ok: true, status: res.status, campaigns };
}

async function listTrafficSources(baseUrl, apiKey, opts = {}) {
  const res = await binomRequest(baseUrl, apiKey, '/info/traffic_source', {}, opts);
  if (res.status !== 200 || !Array.isArray(res.body)) {
    return { ok: false, status: res.status, body: res.body, sources: [] };
  }
  const sources = res.body.filter(s => s && s.id !== 'totals' && !s.is_deleted);
  return { ok: true, status: res.status, sources };
}

async function fetchConversions(baseUrl, apiKey, opts = {}) {
  // Одна страница: выдача курсорная, limit не больше 3000. За 30 дней конверсий сейчас десятки.
  const limit = Math.min(opts.limit || 3000, 3000);
  const all = [];
  {
    const params = {
      datePreset: opts.from && opts.to ? 'custom_time' : (opts.datePreset || 'last_30_days'),
      dateFrom: opts.from ? `${opts.from} 00:00:00` : undefined,
      dateTo: opts.to ? `${opts.to} 23:59:59` : undefined,
      limit,
    };
    // /conversions: на этом трекере /conversion/list всегда пуст. Ответ {rows, pageInfo}, limit не больше 3000.
    const res = await binomRequest(baseUrl, apiKey, '/conversions', { ...params, limit: Math.min(limit, 3000), timezone: 'Europe/Moscow' }, opts);
    const body = res.body && !Array.isArray(res.body) && Array.isArray(res.body.rows) ? res.body.rows : res.body;
    if (res.status !== 200 || !Array.isArray(body)) {
      return { ok: false, status: res.status, body: res.body, rows: all };
    }
    all.push(...body);
  }
  const normalized = all.map(r => normalizeConversion(r, opts));
  return { ok: true, status: 200, rawCount: all.length, rows: normalized };
}

async function fetchVisitsReport(baseUrl, apiKey, opts = {}) {
  const zoneToken = opts.zoneToken || 'token_1';
  const timezone = opts.timezone || 'Europe/Moscow';
  const campaignMap = opts.campaignMap || parseCampaignMap(opts.campaignMapRaw || '');
  let ids = opts.binomCampaignIds;
  if (!ids || !ids.length) {
    if (campaignMap.binomToNet.size > 0) {
      ids = [...campaignMap.binomToNet.keys()];
    } else {
      const list = await listCampaigns(baseUrl, apiKey, opts);
      if (!list.ok) return { ok: false, status: list.status, body: list.body, report: { error: `info/campaign: HTTP ${list.status}` } };
      ids = list.campaigns.map(c => String(c.id));
    }
  }
  if (!ids.length) return { ok: true, status: 200, report: { rows: [], total: 0 } };

  const perCamp = [];
  for (const bId of ids) {
    const res = await binomRequest(baseUrl, apiKey, '/report/campaign', {
      datePreset: 'custom_time',
      dateFrom: `${opts.from || opts.day} 00:00:00`,
      dateTo: `${opts.to || opts.day} 23:59:59`,
      timezone,
      sortColumn: 'clicks',
      sortType: 'desc',
      'ids[]': [bId],
      'groupings[]': [zoneToken],
      limit: opts.limit || 50000,
      offset: 0,
    }, opts);
    if (res.status !== 200) {
      return { ok: false, status: res.status, body: res.body, report: { error: `report/campaign ${bId}: HTTP ${res.status}` } };
    }
    perCamp.push({ binomCampaignId: bId, body: res.body });
  }

  return {
    ok: true,
    status: 200,
    report: normalizeVisitsReport(perCamp, { ...opts, campaignMap }),
  };
}

module.exports = {
  parseCampaignMap,
  shortTokenKey,
  extractToken,
  normalizeConversion,
  normalizeVisitsReport,
  binomRequest,
  parseBinomProxy,
  listCampaigns,
  listTrafficSources,
  fetchConversions,
  fetchVisitsReport,
};

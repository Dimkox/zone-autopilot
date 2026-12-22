// Имитация YouTarget, Keitaro и Telegram для сквозного теста. Состояние в памяти, управление через /_state и /_set.
const http = require('http');
const S = { conversions: [], zones: {}, spend: {}, campaign: { id: 101, cost: 1.5, payment_model: 'cpm', optimization_type: null, is_running: true }, sent: [], writes: [], tgDown: false, badChat: false, updates: [], fail: {}, badAuth: 0, editable: true, scale: 100, wrapRows: true };
const J = (r, c, b) => { r.writeHead(c, { 'content-type': 'application/json' }); r.end(b === undefined ? '' : JSON.stringify(b)); };
http.createServer((q, r) => {
  let raw = ''; q.on('data', d => raw += d); q.on('end', () => {
    const u = new URL(q.url, 'http://x'), p = u.pathname; let b = {}; try { b = raw ? JSON.parse(raw) : {}; } catch { return J(r, 400, { e: 'json' }); }
    if (p === '/_state') return J(r, 200, S);
    if (p === '/_set') { Object.assign(S, b); return J(r, 200, {}); }
    for (const k of Object.keys(S.fail)) if ((q.method + p).includes(k) && S.fail[k] > 0) { S.fail[k]--; return J(r, 500, { error: 'injected' }); }
    if (p === '/admin_api/v1/conversions/log') {
      if (q.headers['api-key'] !== 'kt-test-key') { S.badAuth++; return J(r, 401, {}); }
      const cols = b.columns; const rows = S.conversions.slice(b.offset, b.offset + b.limit).map(x => Object.fromEntries(cols.map(c => [c, x[c] ?? ''])));
      S.pages = (S.pages || 0) + 1; return J(r, 200, S.wrapRows ? { rows, total: S.conversions.length } : rows);
    }
    if (p === '/admin_api/v1/campaigns') return J(r, 200, [{ id: 1 }, { id: 2 }]);
    if (p === '/admin_api/v1/clicks/log') return J(r, 200, { rows: [], total: 7 });
    if (p.startsWith('/bot')) { if (!p.startsWith('/bottg-test-token/')) { S.badAuth++; return J(r, 401, { ok: false }); } if (S.tgDown) return r.destroy();
      if (p.includes('/getChat')) return J(r, S.badChat ? 400 : 200, S.badChat ? { ok: false, description: 'Bad Request: chat not found' } : { ok: true });
      if (p.includes('/getMe')) return J(r, 200, { ok: true, result: {} }); if (p.includes('/getUpdates')) return J(r, 200, { ok: true, result: S.updates || [] }); S.sent.push(b.text); return J(r, 200, { ok: true, result: { message_id: S.sent.length } }); }
    if (p === '/heartbeat') { S.beats = (S.beats || 0) + 1; return J(r, 200, {}); }
    if (p.startsWith('/yt')) {
      if (q.headers.authorization !== 'Token yt-test-token') { S.badAuth++; return J(r, 401, {}); }
      const P = p.slice(3);
      if (P === '/selective_coeffs' && q.method === 'GET') {
        const from = u.searchParams.get('date_from'), to = u.searchParams.get('date_to'), s = u.searchParams.get('search_term'), page = +(u.searchParams.get('page') || 1), pp = +u.searchParams.get('per_page');
        let ids = Object.keys(S.zones).filter(z => Object.keys(S.spend[z] || {}).some(d => d >= from && d <= to)); if (s) ids = ids.filter(z => z === s);
        const items = ids.slice((page - 1) * pp, page * pp).map(z => { let sp = 0; for (const [d, v] of Object.entries(S.spend[z])) if (d >= from && d <= to) sp += v; return { zone_id: z, imps: Math.round(sp / 1.5 * 1000), advspent: sp, clicks: 0, conversions: 0, enabled: S.zones[z].enabled, coeff: S.zones[z].coeff * S.scale / 100, mode: 'percent' }; });
        return J(r, 200, { page_info: { has_next: page * pp < ids.length, total_count: ids.length }, items, is_autocreated: false, is_editable: S.editable, lock_reason: S.editable ? null : 'bidder_rules' });
      }
      if (q.method === 'PUT' && P === '/selective_coeffs') { S.writes.push(b); if (b.mode !== 'percent' || typeof b.coeff !== 'number') return J(r, 400, {}); S.zones[b.zone_id].coeff = b.coeff * 100 / S.scale; return J(r, 204); }
      if (q.method === 'PUT' && P === '/selective_coeffs/filter') { S.writes.push(b); S.zones[b.zone_id].enabled = b.enabled; return J(r, 204); }
      if (q.method === 'POST' && P === '/campaigns/batch/status') { S.writes.push(b); if (!(S.ignoreStart && b.status === 'start')) S.campaign.is_running = b.status === 'start'; return J(r, 204); }
      if (q.method === 'POST' && P === '/campaigns/101/rec_cost') return J(r, 200, { all_views: 1e6, available_views: 4e5, rec_cost: 6.82, min_cost: 0.5 });
      if (q.method === 'POST' && P === '/stat/report/nested') {
        if (b.group_by?.[0] === 'campaign_id') return J(r, 200, { items: [{ campaign_id: 101, imps: { current: 400 }, bids: { current: 10000 } }] });
        const okBody = b.date_from === b.date_to && b.group_by?.[0] === 'zone' && b.metrics?.includes('bids') && b.campaign_ids?.[0] === 101 && b.limit <= 1000; S.reports = (S.reports || 0) + 1;
        if (!okBody || S.noStat) return J(r, okBody ? 403 : 422, { message: 'Permission denied' });
        return J(r, 200, { items: Object.keys(S.zones).filter(z => S.spend[z]?.[b.date_from]).map(z => { const imps = Math.round(S.spend[z][b.date_from] / 1.5 * 1000); return { zone: z, imps, bids: imps * 10 }; }) });
      }
      if (P === '/campaigns/101') return J(r, 200, S.campaign);
    }
    J(r, 404, { path: p });
  });
}).listen(+process.env.MOCK_PORT || 8899, '127.0.0.1');

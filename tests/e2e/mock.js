// Имитация YouTarget, ReachEffect, Keitaro и Telegram для сквозного теста. Состояние в памяти, управление через /_state и /_set.
const http = require('http');
const S = { conversions: [], zones: {}, spend: {}, campaign: { id: 101, cost: 1.5, payment_model: 'cpm', optimization_type: null, is_running: true }, sent: [], writes: [], tgDown: false, badChat: false, updates: [], fail: {}, badAuth: 0, editable: true, scale: 100, wrapRows: true, visits: {}, dayLimit: 5000,
  re: { spend: {}, card: { id: 500, name: 'pop', ad_type: 11, selling_type: 1, is_active: true, is_paused: false, is_deleted: false, pending_state: 0, use_daily_budget: true, daily_budget: 5000 }, ads: [{ id: 71, isactive: true, bid_amount: 0.2 }, { id: 72, isactive: false, bid_amount: 0.9 }], lists: [{ id: 3, type: 'domain_excl', name: 'zone-autopilot 500', is_active: true, items: ['x'] }], writes: [], calls: 0, scopes: ['account.read', 'campaigns.read', 'campaigns.write', 'campaigns.toggle', 'creatives.read', 'stats.read', 'tracking.read', 'tracking.write'], minBid: '0.140000' } };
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
    if (p === '/admin_api/v1/report/build') {
      if (q.headers['api-key'] !== 'kt-test-key') { S.badAuth++; return J(r, 401, {}); }
      if (S.noVisits) return J(r, 422, { error: 'Metric lp_clicks is not found' });
      const [z, c] = b.grouping, sum = {}; for (const [d, zs] of Object.entries(S.visits)) if (d >= b.range.from && d <= b.range.to) for (const [k, v] of Object.entries(zs)) { const [src, camp] = k.split('|').reverse(), o = sum[k] = sum[k] || { [z]: src.replace(':', '%3A'), [c]: camp || '101', clicks: 0, lp_clicks: 0, bots: 0 }; o.clicks += v[0]; o.lp_clicks += v[1]; }
      const rows = Object.values(sum); return J(r, 200, { rows: rows.slice(0, b.limit), total: rows.length + (S.cutRows || 0) });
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
        if (b.group_by?.[0] === 'datetime') { S.totals = (S.totals || 0) + 1; if (b.currency_num !== 840 || !b.metrics?.includes('advspent')) return J(r, 422, {});
          const t = {}; for (const o of Object.values(S.spend)) for (const [d, v] of Object.entries(o)) if (d >= b.date_from && d <= b.date_to) t[d] = (t[d] || 0) + v; return J(r, 200, { items: Object.entries(t).map(([d, v]) => ({ datetime: d, advspent: { current: v * (S.totalK || 1) } })) }); }
        if (b.group_by?.[0] === 'campaign_id') return J(r, 200, { items: [{ campaign_id: 101, imps: { current: 400 }, bids: { current: 10000 } }] });
        const okBody = b.date_from === b.date_to && b.group_by?.[0] === 'zone' && b.metrics?.includes('bids') && b.campaign_ids?.[0] === 101 && b.limit <= 1000; S.reports = (S.reports || 0) + 1;
        if (!okBody || S.noStat) return J(r, okBody ? 403 : 422, { message: 'Permission denied' });
        return J(r, 200, { items: Object.keys(S.zones).filter(z => S.spend[z]?.[b.date_from]).map(z => { const imps = Math.round(S.spend[z][b.date_from] / 1.5 * 1000); return { zone: z, imps, bids: imps * 10 }; }) });
      }
      if (P === '/campaigns/101/limits') return J(r, 200, { id: 101, limit_money: null, limit_money_day: S.dayLimit, currency_id: 1 });
      if (q.method === 'PUT' && P === '/campaigns/101/cost_update') { S.writes.push(b); if (!(+b.cost > 0) || Object.keys(b).length !== 1) return J(r, 422, {}); S.campaign.cost = +b.cost; return J(r, 204); }
      if (P === '/campaigns/101') return J(r, 200, S.campaign);
    }
    if (p.startsWith('/re/')) {
      const R = S.re, P = p.slice(3), list = P.match(/^\/filters\/subid_excl\/(\d+)(\/items(?:\/(.+))?)?$/), only = (...k) => Object.keys(b).every(x => k.includes(x)); R.calls++;
      if (q.headers.authorization !== 'Bearer re-test-key') { S.badAuth++; return J(r, 401, { error: 'unauthorized', message: 'Invalid API key' }); }
      const view = f => ({ ...f, item_count: f.items.length, items: f.items.length ? f.items : null, applies_to: !f.ad_type ? 'all_campaigns' : f.campaign_ids?.length ? 'listed_campaigns' : 'all_campaigns_of_ad_type' });
      if (P === '/account') return J(r, 200, { user_id: 1, api_key: { id: 1, scopes: R.scopes } });
      if (P === '/advertiser/stats') {
        const g = k => u.searchParams.get(k), from = g('from'), to = g('to'), pp = +g('per_page'), page = +(g('page') || 1); if (g('filter[campaign_id]') !== '500' || g('group_by') !== 'subid' || pp > 1000) return J(r, 422, { error: 'validation_error' });
        const all = Object.entries(R.spend).map(([z, o]) => [z, Object.entries(o).reduce((a, [d, v]) => d >= from && d <= to ? a + v : a, 0)]).filter(x => x[1] > 0), t = all.reduce((a, x) => a + x[1], 0), views = v => Math.round(v / 0.2 * 1000);
        const rows = all.slice((page - 1) * pp, page * pp).map(([z, v]) => ({ subid: z, views: views(v), clicks: 0, paid: +v.toFixed(4) })); R.pages = (R.pages || 0) + 1;
        return J(r, 200, { from, to, group_by: ['subid'], page, per_page: pp, rows: rows.length ? rows : null, total_rows: all.length, timezone: 'Europe/Amsterdam', totals: { views: views(t), clicks: 0, paid: +t.toFixed(4) } });
      }
      if (P === '/filters' && q.method === 'GET') return J(r, 200, { data: R.lists.filter(f => f.type === u.searchParams.get('type')).map(({ items, campaign_ids, ...f }) => ({ ...f, item_count: items.length })), offered_types: R.offered || ['subid_excl'] });
      if (P === '/filters' && q.method === 'POST') { R.writes.push(['POST', P, b]);
        if (!only('type', 'name', 'items', 'ad_type', 'campaign_type', 'campaign_ids')) return J(r, 422, { error: 'unknown_fields' }); if (R.lists.some(f => f.type === b.type && f.name === b.name)) return J(r, 422, { error: 'duplicate_name' });
        const f = { id: 40 + R.lists.length, type: b.type, name: b.name, ad_type: b.ad_type || 0, campaign_ids: b.campaign_ids, is_active: true, items: b.items }; R.lists.push(f); if (R.dropReply) { R.dropReply = false; return r.destroy(); } return J(r, 201, view(f)); }
      if (list) { const f = R.lists.find(x => x.type === 'subid_excl' && x.id === +list[1]); if (!f) return J(r, 404, { error: 'not_found' });
        if (q.method === 'GET') return J(r, 200, view(f)); R.writes.push([q.method, P, b]);
        if (q.method === 'POST' && list[2]) { f.items = [...new Set([...f.items, ...b.items])]; return J(r, 200, { id: f.id, items: f.items }); }
        if (q.method === 'DELETE' && list[3]) { const z = decodeURIComponent(list[3]), had = f.items.includes(z); f.items = f.items.filter(x => x !== z); return had ? J(r, 200, { removed: z }) : J(r, 404, { error: 'not_found' }); } }
      if (P === '/campaigns/ron/500') return J(r, 200, R.card);
      if (P === '/campaigns/ron/500/min-bid') return J(r, 200, { campaigns: R.minBid });
      if (P === '/campaigns/ron/500/ads') return J(r, 200, { data: R.ads, meta: { current_page: 1, last_page: 1, total: R.ads.length } });
      if (P === '/campaigns/ron/500/active' && q.method === 'PATCH') { R.writes.push(['PATCH', P, b]); if (typeof b.active !== 'boolean') return J(r, 422, {}); R.card = { ...R.card, is_active: b.active, is_paused: !b.active }; return J(r, 200, { id: 500, changed: true, is_active: b.active, pending_state: 0 }); }
      if (P === '/campaigns/ron/500/bids' && q.method === 'PATCH') { R.writes.push(['PATCH', P, b]); if (b.mode !== 'set' || !(b.value >= +R.minBid)) return J(r, 422, { error: 'validation_error' });
        R.ads = R.ads.map(a => !b.ad_ids?.length || b.ad_ids.includes(a.id) ? { ...a, bid_amount: Math.round(b.value * 100) / 100 } : a); return J(r, 200, { updated: 1, mode: 'set', bid_unit: 'currency' }); }
    }
    (S.miss = S.miss || []).push(q.method + ' ' + p); J(r, 404, { path: p });
  });
}).listen(+process.env.MOCK_PORT || 8899, '127.0.0.1');

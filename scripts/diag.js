// Диагностика связи. Только чтение; вместо ключей показывает их длину.
const E = process.env, day = n => new Date(Date.now() + 3 * 36e5 - n * 864e5).toISOString().slice(0, 10);
const go = async (u, o = {}) => { const t = Date.now(); try { const r = await fetch(u, { ...o, signal: AbortSignal.timeout(15000) }); let b = null; try { b = await r.json(); } catch {} return { s: r.status, b, ms: Date.now() - t }; } catch (e) { return { s: e.cause?.code || e.name, ms: Date.now() - t }; } };
const kt = (p, b) => go(`${(E.KEITARO_URL || '').replace(/\/+$/, '')}/admin_api/v1${p}`, { method: b ? 'POST' : 'GET', headers: { 'Api-Key': E.KEITARO_API_KEY, 'content-type': 'application/json' }, body: b && JSON.stringify(b) });
const rows = r => r.b?.rows ?? r.b, count = r => r.s !== 200 ? `ответ ${r.s}` : (r.b?.total ?? rows(r)?.length ?? 0), dec = x => { try { return decodeURIComponent(x || '—'); } catch { return x; } };
(async () => {
  console.log('Ключи в контейнере'); for (const k of ['YOUTARGET_API_TOKEN', 'REACHEFFECT_API_KEY', 'KEITARO_API_KEY', 'BINOM_API_KEY', 'TELEGRAM_BOT_TOKEN', 'TELEGRAM_CHAT_ID']) console.log(`  ${k}: ${(E[k] || '').length} символов`);
  console.log(`Режим ${E.OPTIMIZER_MODE}, BASE_CPM ${E.BASE_CPM}${E.REACHEFFECT_CAMPAIGN_IDS ? `, для ReachEffect ${E.REACHEFFECT_BASE_CPM || E.BASE_CPM}` : ''}`);
  for (const id of (E.YOUTARGET_CAMPAIGN_IDS || '').split(',').map(x => x.trim()).filter(Boolean)) { const c = await go(`${E.YOUTARGET_API_URL}/campaigns/${id}`, { headers: { Authorization: `Token ${E.YOUTARGET_API_TOKEN}` } }); console.log(`YouTarget, кампания ${id}: ответ ${c.s}${c.s === 200 ? `, ставка ${c.b.cost}, ${c.b.is_running ? 'работает' : 'не работает'}` : ` ${c.b?.message || c.b?.detail || ''}`}`); }
  for (const id of (E.YOUTARGET_CAMPAIGN_IDS || '').split(',').map(x => x.trim()).filter(Boolean)) {
    const h = { Authorization: `Token ${E.YOUTARGET_API_TOKEN}`, 'content-type': 'application/json' }, r = await go(`${E.YOUTARGET_API_URL}/campaigns/${id}/rec_cost`, { method: 'POST', headers: h, body: JSON.stringify({ campaign_id: +id }) });
    if (r.s === 200) console.log(`  рынок: рекомендованная ставка ${r.b?.rec_cost ?? '—'}, минимальная ${r.b?.min_cost ?? '—'} (в валюте кабинета), доступно показов ${r.b?.available_views ?? '—'} из ${r.b?.all_views ?? '—'}`); else console.log(`  рынок: ответ ${r.s}`);
    const l = await go(`${E.YOUTARGET_API_URL}/campaigns/${id}/limits`, { headers: h }); console.log(`  дневной лимит: ${l.s === 200 ? l.b?.limit_money_day ?? 'не задан' : `ответ ${l.s}`}, потолок ставки MAX_CPM: ${E.MAX_CPM || 'не задан, ставку не поднимаю'}`);
    const w = await go(`${E.YOUTARGET_API_URL}/stat/report/nested`, { method: 'POST', headers: h, body: JSON.stringify({ date_from: day(7), date_to: day(0), timezone: 3, campaign_ids: [+id], group_by: ['campaign_id'], metrics: ['bids', 'imps'], limit: 1, offset: 0, skip_summary: true }) }), v = x => typeof x === 'object' ? x?.current : x, i = w.b?.items?.[0];
    console.log(`  win-rate за 7 дней: ${w.s !== 200 ? `ответ ${w.s}` : i && v(i.bids) ? `${(100 * v(i.imps) / v(i.bids)).toFixed(1)}% (${v(i.imps)} показов из ${v(i.bids)} ставок)` : 'данных нет'}`);
  }
  const re = p => go(`${E.REACHEFFECT_API_URL}${p}`, { headers: { Authorization: `Bearer ${E.REACHEFFECT_API_KEY}` } }), cpc = require('./cpc');
  for (const id of (E.REACHEFFECT_CAMPAIGN_IDS || '').split(',').map(x => x.trim().replace(/^re/, '')).filter(Boolean)) {
    const c = await re(`/campaigns/ron/${id}`), model = c.s === 200 ? cpc.payModel('reacheffect', c.b) : null, bid = c.s === 200 ? cpc.bidSettings(E, 'reacheffect', model) : {}; console.log(`ReachEffect, кампания ${id}: ответ ${c.s}${c.s === 200 ? `, оплата ${model}, ${c.b.is_paused ? 'остановлена' : 'включена'}, дневной бюджет ${c.b.use_daily_budget ? c.b.daily_budget : 'не задан'}` : ` ${c.b?.message || c.b?.error || ''}`}`); if (c.s !== 200) continue;
    const a = await re(`/campaigns/ron/${id}/ads?per_page=100`), m = await re(`/campaigns/ron/${id}/min-bid`), l = await re(`/campaigns/ron/${id}/delivery`), f = await re('/filters?type=subid_excl'), own = (f.b?.data || []).find(x => x.name === `zone-autopilot ${id}`);
    console.log(`  ставки работающих объявлений: ${a.s === 200 ? (a.b?.data || []).filter(x => x.isactive).map(x => x.bid_amount).join(', ') || 'нет' : `ответ ${a.s}`}, минимальная ${m.s === 200 ? +m.b?.campaigns : `ответ ${m.s}`}, в .env ${bid.baseName}=${bid.base ?? 'не задана'}, потолок ${bid.capName}=${bid.cap ?? 'не задан, ставку не поднимаю'}`);
    if (l.s === 200) console.log(`  показы идут: ${l.b?.serving ? 'да' : 'нет'}${(l.b?.reasons || []).map(x => `; ${x.code}`).join('')}`); console.log(`  чёрный список автопилота: ${f.s !== 200 ? `ответ ${f.s}` : own ? `источников ${own.item_count}, ${own.is_active ? 'включён' : 'ВЫКЛЮЧЕН'}` : 'ещё не создан'}`);
    const s = await re(`/advertiser/stats?from=${day(6)}&to=${day(0)}&group_by=subid&metrics=views,paid&filter[campaign_id]=${id}&per_page=5&sort=-paid`), r = s.b?.rows || [], n = r.find(x => !x.subid); console.log(s.s !== 200 ? `  источники: ответ ${s.s} ${s.b?.message || ''}` : `  за 7 дней источников ${s.b?.total_rows ?? 0}, расход ${s.b?.totals?.paid ?? 0}, время сети ${s.b?.timezone || 'не указано'}${n ? `, без номера источника ${n.paid}` : ''}. Первые: ${r.map(x => `${x.subid || '—'} ${x.paid}`).join('; ') || 'нет'}`);
  }
  const tracker = (E.TRACKER || 'keitaro').trim().toLowerCase();
  console.log(`Трекер: ${tracker}`);
  if (tracker === 'binom') {
    const binom = require('./binom');
    const zt = E.BINOM_ZONE_TOKEN || 'token_1', ct = E.BINOM_CAMPAIGN_TOKEN || 'token_2';
    const cmap = binom.parseCampaignMap(E.BINOM_CAMPAIGN_MAP);
    const camps = await binom.listCampaigns(E.BINOM_URL, E.BINOM_API_KEY);
    console.log(`Binom, видно кампаний: ${camps.ok ? camps.campaigns.length : 'ответ ' + camps.status}`);
    const convs = await binom.fetchConversions(E.BINOM_URL, E.BINOM_API_KEY, { from: day(30), to: day(0), zoneToken: zt, campaignToken: ct, campaignMap: cmap, maxPages: 1 });
    console.log(`Binom, конверсий за 30 дней: ${convs.ok ? convs.rows.length : 'ответ ' + convs.status}`);
    const vis = await binom.fetchVisitsReport(E.BINOM_URL, E.BINOM_API_KEY, { from: day(7), to: day(0), zoneToken: zt, campaignToken: ct, campaignMap: cmap, limit: 50 });
    if (!vis.ok || vis.report.error) console.log(`Binom, отчёт по ленду: ${vis.report?.error || vis.status}`);
    else {
      console.log(`Binom за 7 дней: зона, кампания, визиты, клики ленда, боты (первые 5 из ${vis.report.total})`);
      for (const r of vis.report.rows.slice(0, 5)) console.log(`  ${dec(r[zt])}  ${r[ct] || '—'}  ${r.clicks ?? '—'}  ${r.lp_clicks ?? '—'}  ${r.bots ?? '—'}`);
    }
  } else {
    console.log(`Keitaro, видно кампаний: ${count(await kt('/campaigns'))}`);
    const z = E.KEITARO_ZONE_PARAM || 'sub_id_1', p = E.KEITARO_CAMPAIGN_PARAM || 'sub_id_2', range = n => ({ from: day(n), to: day(0), timezone: 'Europe/Moscow' });
    for (const n of [30, 365]) for (const [k, t] of [['clicks', 'кликов'], ['conversions', 'конверсий']]) console.log(`Keitaro, ${t} за ${n} дней: ${count(await kt(`/${k}/log`, { range: range(n), columns: ['sub_id'], limit: 1000, offset: 0 }))}`);
    const v = await kt('/report/build', { range: range(7), metrics: ['clicks', 'lp_clicks', 'bots'], grouping: [z, p], sort: [{ name: 'clicks', order: 'DESC' }], limit: 5, offset: 0 });
    if (v.s !== 200) console.log(`Keitaro, отчёт по ленду: ответ ${v.s} ${JSON.stringify(v.b || '').slice(0, 200)}`); else { console.log(`Keitaro за 7 дней: зона, кампания, визиты, клики ленда, боты (первые 5 из ${v.b?.total ?? rows(v)?.length})`); for (const r of (Array.isArray(rows(v)) ? rows(v) : []).slice(0, 5)) console.log(`  ${dec(r[z])}  ${r[p] || '—'}  ${r.clicks ?? '—'}  ${r.lp_clicks ?? '—'}  ${r.bots ?? '—'}`); }
    const last = await kt('/conversions/log', { range: range(30), columns: ['status', 'postback_datetime', z, p], sort: [{ name: 'postback_datetime', order: 'DESC' }], limit: 5, offset: 0 });
    if (last.s === 200 && rows(last)?.length) { console.log('Последние конверсии: время, статус, зона, кампания'); for (const r of rows(last).slice(0, 5)) console.log(`  ${r.postback_datetime}  ${r.status}  ${dec(r[z])}  ${r[p] || '—'}`); }
    if (E.TELEGRAM_BOT_TOKEN) { const t = []; for (let i = 0; i < 5; i++) { const r = await go(`${E.TELEGRAM_API_URL}/bot${E.TELEGRAM_BOT_TOKEN}/getMe`); t.push(r.s === 200 ? `${r.ms} мс` : r.s); } console.log(`Telegram, 5 попыток: ${t.join(', ')}`); }
  
  }
})();

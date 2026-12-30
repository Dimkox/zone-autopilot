// Проверка ключей и настроек до запуска. Только чтение: ничего не меняет ни в рекламных сетях, ни в Keitaro.
const E = process.env; let bad = 0, warn = 0;
const say = (l, t) => { if (l === 'НЕТ') bad++; if (l === '!') warn++; console.log(`${l.padEnd(4)} ${t}`); };
const call = async (url, o = {}) => { const r = await fetch(url, { ...o, signal: AbortSignal.timeout(20000) }); let b = null; try { b = await r.json(); } catch {} return { s: r.status, b }; };
const safe = async (name, f) => { try { await f(); } catch (e) { say('НЕТ', `${name}: ${e.cause?.code || e.message}`); } };
const msk = n => new Date(Date.now() + 3 * 36e5 - n * 864e5).toISOString().slice(0, 10);
const ids = (s, cut) => (s || '').split(',').map(x => x.trim().replace(cut || '', '')).filter(Boolean);
const NEED = ['account.read', 'stats.read', 'campaigns.read', 'campaigns.toggle', 'creatives.read', 'tracking.read', 'tracking.write'];
(async () => {
  const YT = ids(E.YOUTARGET_CAMPAIGN_IDS), RE = ids(E.REACHEFFECT_CAMPAIGN_IDS, /^re/), TS = ids(E.TRAFFICSTARS_CAMPAIGN_IDS, /^ts/), KD = ids(E.KADAM_CAMPAIGN_IDS, /^kd/), RM = ids(E.REMOBY_CAMPAIGN_IDS, /^rm/);
  if (!YT.length && !RE.length && !TS.length && !KD.length && !RM.length) say('НЕТ', 'нет ни одной кампании: заполните YOUTARGET_CAMPAIGN_IDS, REACHEFFECT_CAMPAIGN_IDS, TRAFFICSTARS_CAMPAIGN_IDS, KADAM_CAMPAIGN_IDS или REMOBY_CAMPAIGN_IDS');
  if (E.YOUTARGET_API_TOKEN && !YT.length) say('!', 'YouTarget: ключ есть, а YOUTARGET_CAMPAIGN_IDS пуст. Эта сеть не управляется');
  if (E.REACHEFFECT_API_KEY && !RE.length) say('!', 'ReachEffect: ключ есть, а REACHEFFECT_CAMPAIGN_IDS пуст. Эта сеть не управляется');
  if (E.TRAFFICSTARS_REFRESH_TOKEN && !TS.length) say('!', 'TrafficStars: токен есть, а TRAFFICSTARS_CAMPAIGN_IDS пуст. Эта сеть не собирается');
  if (E.KADAM_API_KEY && !KD.length) say('!', 'Kadam: ключ есть, а KADAM_CAMPAIGN_IDS пуст. Эта сеть не собирается');
  if (!(E.REMOBY_API_KEY || '').trim()) say('ок', 'Remoby: не настроен (REMOBY_API_KEY пуст), сеть выключена');
  else if (!RM.length) say('!', 'Remoby: ключ есть, а REMOBY_CAMPAIGN_IDS пуст. Эта сеть не собирается');
  if (RM.length && (E.REMOBY_API_KEY || '').trim()) say('ок', `Remoby: ключ задан, кампаний ${RM.length} (${RM.join(', ')}), запись только в режиме auto`);
  if (RM.length && !(E.REMOBY_API_KEY || '').trim()) say('!', 'Remoby: заданы REMOBY_CAMPAIGN_IDS, но REMOBY_API_KEY пуст. Сеть выключена, пока нет ключа');
  if (KD.length) {
    if (!E.KADAM_API_KEY) say('НЕТ', 'Kadam: заданы KADAM_CAMPAIGN_IDS, но KADAM_API_KEY пуст');
    else say('ок', `Kadam: ключ задан, кампаний ${KD.length} (${KD.join(', ')}), отключение зон — только запись, ставки площадок при оплате за клик — в режиме auto`);
  }
  if (TS.length) {
    if (!E.TRAFFICSTARS_REFRESH_TOKEN) say('НЕТ', 'TrafficStars: заданы TRAFFICSTARS_CAMPAIGN_IDS, но TRAFFICSTARS_REFRESH_TOKEN пуст');
    else say('ок', `TrafficStars: токен задан, кампаний ${TS.length} (${TS.join(', ')}), режим только чтение (ротация refresh_token в БД)`);
    // Флаги ограничений креативов из последнего почасового снимка в базе. Строку готовит opt.ts_flags_line() и передаёт scripts/up.sh;
    // сам preflight токен не трогает: токен ротируется при каждом обновлении
    const fl = (E.TS_FLAGS_SUMMARY || '').trim();
    say('ок', fl || 'TrafficStars: флаги ограничений креативов ещё не собраны (появятся после первого почасового сбора)');
  }
  const yt = { headers: { Authorization: `Token ${E.YOUTARGET_API_TOKEN}` } };
  for (const id of YT) await safe(`YouTarget ${id}`, async () => {
    const c = await call(`${E.YOUTARGET_API_URL}/campaigns/${id}`, yt);
    if (c.s === 401) return say('НЕТ', 'YouTarget: токен не принят (401). Выпустите новый: Настройки → Интеграции → API-токены');
    if (c.s !== 200) return say('НЕТ', `YouTarget: кампания ${id}, ответ ${c.s}. Проверьте токен и ID`);
    say('ок', `YouTarget: кампания ${id}, оплата ${c.b.payment_model}, ставка ${c.b.cost}, ${c.b.is_running ? 'работает' : 'остановлена'}`);
    if (c.b.optimization_type) say('НЕТ', `кампания ${id}: выключите оптимизацию YouTarget (${c.b.optimization_type})`);
    const r = +c.b.cost / +E.BASE_CPM; if (!(r >= 0.2 && r <= 5)) say('НЕТ', `кампания ${id}: ставка ${c.b.cost} не похожа на BASE_CPM=${E.BASE_CPM}. Поставьте в .env ставку в долларах`);
    if (E.MAX_CPM) {
      if (!(+E.MAX_CPM >= +c.b.cost)) say('НЕТ', `кампания ${id}: MAX_CPM=${E.MAX_CPM} ниже нынешней ставки ${c.b.cost}. Поднимите потолок или оставьте его пустым`);
      const l = await call(`${E.YOUTARGET_API_URL}/campaigns/${id}/limits`, yt), d = +l.b?.limit_money_day;
      say(d > 0 ? 'ок' : '!', d > 0 ? `ставку поднимаю сам до ${E.MAX_CPM}, дневной лимит ${d}` : `кампания ${id}: MAX_CPM задан, но дневного лимита в кабинете нет (ответ ${l.s}). Без него ставку не поднимаю`);
    }
    if (/smart/i.test(c.b.payment_model || '')) say('!', `кампания ${id}: SMART CPM, коэффициент ограничит максимум ставки, а не саму ставку`);
    const z = await call(`${E.YOUTARGET_API_URL}/selective_coeffs?campaign_id=${id}&date_from=${msk(29)}&date_to=${msk(0)}&currency_num=840&per_page=100&page=1`, yt);
    if (z.s !== 200 || !Array.isArray(z.b?.items)) return say('НЕТ', `YouTarget: список зон, ответ ${z.s}`);
    if (z.b.is_editable === false) say('НЕТ', `кампания ${id}: зоны менять нельзя (${z.b.lock_reason}). Выключите автоправила`); else say('ок', `зоны доступны для правок, показано ${z.b.items.length} из ${z.b.page_info?.total_count}`);
    const m = {}; for (const i of z.b.items) m[i.coeff] = (m[i.coeff] || 0) + 1; const top = Object.entries(m).sort((a, b) => b[1] - a[1])[0];
    if (top) say(['1', '100'].includes(top[0]) ? 'ок' : '!', `100% ставки в этой сети записывается как ${top[0]}`); else say('!', 'зон пока нет: единица коэффициента определится после первых показов');
  });
  if (RE.length) await safe('ReachEffect', async () => {
    const cpc = require('./cpc'), mode = E.OPTIMIZER_MODE || 'shadow';
    const re = p => call(`${E.REACHEFFECT_API_URL}${p}`, { headers: { Authorization: `Bearer ${E.REACHEFFECT_API_KEY}` } }), base = +(E.REACHEFFECT_BASE_CPM || E.BASE_CPM), top = E.REACHEFFECT_MAX_CPM;
    const k = await re('/account'); if (k.s === 401) return say('НЕТ', 'ReachEffect: ключ не принят (401). Выпустите новый: MyAccount → API access');
    if (k.s === 403) return say('НЕТ', 'ReachEffect: ответ 403. У ключа нет права account.read или закрыт IP сервера');
    if (k.s !== 200) return say('НЕТ', `ReachEffect: проверка ключа, ответ ${k.s}`);
    const has = k.b?.api_key?.scopes, miss = Array.isArray(has) ? [...NEED, ...(top || E.REACHEFFECT_MAX_CPC ? ['campaigns.write'] : [])].filter(x => !['*', x, x.replace(/\..*/, '.*')].some(y => has.includes(y))) : []; if (miss.length) say('НЕТ', `ReachEffect: ключу не хватает прав: ${miss.join(', ')}`); else say('ок', 'ReachEffect: ключ принят, прав достаточно');
    const f = await re('/filters?type=subid_excl'), offered = f.b?.offered_types; if (f.s !== 200) say('НЕТ', `ReachEffect: чёрные списки, ответ ${f.s}`); else if (Array.isArray(offered) && !offered.includes('subid_excl')) say('НЕТ', 'ReachEffect: сеть не даёт создавать списки источников (subid_excl). Отключать их будет нечем, спросите поддержку');
    for (const id of RE) {
      const c = await re(`/campaigns/ron/${id}`); if (c.s !== 200) { say('НЕТ', `ReachEffect: кампания ${id}, ответ ${c.s}. Проверьте номер`); continue; }
      const a = await re(`/campaigns/ron/${id}/ads?per_page=100`), on = (a.b?.data || []).filter(x => x.isactive && !x.is_deleted && x.bid_amount > 0), b = [...new Set(on.map(x => x.bid_amount))];
      // модель оплаты читается из карточки сети: 0 = оплата за клик, 1 = за показы, остальное = за действие
      const model = cpc.payModel('reacheffect', c.b), d = c.b.use_daily_budget ? +c.b.daily_budget : 0;
      say('ок', `ReachEffect: кампания ${id}, оплата ${model === 'CPA' ? `за действие (тип ${c.b.selling_type})` : model}, ставка ${b.join(' и ') || '—'}, ${c.b.is_paused ? 'остановлена' : 'включена'}`);
      if (c.b.ad_type !== 11) say(model === 'CPC' ? 'ок' : '!', `кампания ${id}: формат ${c.b.ad_type_label || c.b.ad_type}`);
      if (model === 'CPA') say('НЕТ', `кампания ${id}: оплата не по CPM и не по CPC (тип ${c.b.selling_type}). SmartCPA и другие модели сами меняют ставку, поставьте CPM или CPC`);
      if (a.s !== 200) say('НЕТ', `кампания ${id}: объявления, ответ ${a.s}`); else if (!b.length) say('!', `кампания ${id}: нет работающих объявлений со ставкой`);
      else if (b.length > 1) say('!', `кампания ${id}: у объявлений разные ставки. Источники чистить буду, ставку менять нет`);
      else if (model === 'CPC') {
        // оплата за клик: ставка сверяется с REACHEFFECT_BASE_CPC, потолок REACHEFFECT_MAX_CPC — с нынешней ставкой
        if (c.b.use_dynamic_costs === true || ['1', 'true', 'on'].includes(String(c.b.use_dynamic_costs)) || +c.b.default_bid_type === 1 || +c.b.bidruleset_id > 0) say('!', `кампания ${id}: ставку меняет сама сеть (автоподъём, умная ставка или правила ставок). Выключите в кабинете, иначе ставку за клик не меняю`);
        const m = await re(`/campaigns/ron/${id}/min-bid`), min = m.s === 200 ? +m.b?.campaigns : NaN;
        if (Number.isNaN(min)) say('!', `кампания ${id}: минимальная ставка сети не прочитана (ответ ${m.s}). Ставку считаю без неё`);
        for (const [l, t] of cpc.bidChecks({ id, bid: b[0], settings: cpc.bidSettings(E, 'reacheffect', 'CPC'), min, mode, daily: d, label: 'ставку за клик' })) say(l, t);
      } else if (model === 'CPM') { const r = b[0] / base; if (!(r >= 0.2 && r <= 5)) say('НЕТ', `кампания ${id}: ставка ${b[0]} не похожа на REACHEFFECT_BASE_CPM=${base}. Впишите в .env ставку в долларах`); }
      if (!(d > 0)) say('!', `кампания ${id}: дневного бюджета нет. Поставьте его в кабинете: резкий расход ограничивает только он`);
      // потолок CPM к кампании за клик не относится: там другая единица, для неё есть REACHEFFECT_MAX_CPC
      if (top && model === 'CPM') { if (!(+top >= Math.max(...b, 0))) say('НЕТ', `кампания ${id}: REACHEFFECT_MAX_CPM=${top} ниже нынешней ставки ${b}. Поднимите потолок или оставьте его пустым`); else if (d > 0) say('ок', `ставку поднимаю сам до ${top}, дневной бюджет ${d}`); }
    }
  });
  if (KD.length && E.KADAM_API_KEY) await safe('Kadam', async () => {
    const cpc = require('./cpc'), mode = E.OPTIMIZER_MODE || 'shadow';
    const kb = (E.KADAM_API_URL || 'https://partners.kadam.net/api/v1').replace(/\/+$/, '');
    const kh = { headers: { Authorization: `Bearer ${E.KADAM_API_KEY}`, Accept: 'application/json' } };
    const me = await call(`${kb}/me`, kh);
    if (me.s === 401 || me.s === 403) return say('НЕТ', `Kadam: ключ не принят (${me.s})`);
    if (me.s !== 200) return say('НЕТ', `Kadam: проверка ключа, ответ ${me.s}`);
    const acc = me.b?.data || {};
    say('ок', `Kadam: ключ принят, аккаунт ${acc.id}, баланс ${acc.balance} ${String(acc.currency || '').toUpperCase()}, часовой пояс UTC${Number(acc.timezone) >= 0 ? '+' : ''}${acc.timezone ?? 0}`);
    // расход Kadam записывается в валюте аккаунта без пересчёта, а цели и ставки в .env заданы в USD
    if (String(acc.currency || '').toUpperCase() !== 'USD') say('!', `Kadam: валюта аккаунта ${acc.currency || 'не указана'}, а цели и ставки в .env в долларах. Расход сравнивается с ними без пересчёта`);
    // домен в CAMPAIGN_DOMAIN: пусто = ссылки кампаний не проверяем
    const home = (E.CAMPAIGN_DOMAIN || '').trim().toLowerCase();
    for (const id of KD) {
      const c = await call(`${kb}/campaigns/${id}`, kh);
      if (c.s !== 200) { say('НЕТ', `Kadam: кампания ${id}, ответ ${c.s}. Проверьте номер`); continue; }
      const d = c.b?.data || {};
      const pm = { 0: 'CPC', 2: 'CPM', 4: 'CPA Target' }[d.cpType] || d.cpType;
      const bids = Array.isArray(d.bids) ? d.bids.map(x => x.bid).join('/') : '—';
      say('ок', `Kadam: кампания ${id} «${d.name}», оплата ${pm}, ставка ${bids}, статус ${d.status === 10 ? 'активна' : d.status}, дневной лимит ${d.dayMoneyLimit ?? '—'}`);
      if (home && d.url && !String(d.url).toLowerCase().includes(home)) say('!', `Kadam: кампания ${id} ведёт не на ${home}`);
      if (String(d.cpType) === '0') {
        // оплата за клик: ставка площадки = целевая цена лида × CR, потолок KADAM_MAX_CPC. Ставка кампании (самая высокая
        // из ставок по странам, как в сборщике) сверяется с KADAM_BASE_CPC и остаётся для площадок без своей ставки
        const own = Array.isArray(d.bids) ? d.bids.map(x => String(x?.bid ?? '').trim()).filter(x => /^[0-9]+([.][0-9]+)?$/.test(x)) : [];
        if (!own.length) say('!', `Kadam: кампания ${id}: ставка кампании не прочитана. Ставки площадок считать не от чего`);
        else for (const [l, t] of cpc.bidChecks({ id, bid: Math.max(...own), settings: cpc.bidSettings(E, 'kadam', 'CPC'), min: cpc.num(E.KADAM_MIN_CPC), mode, daily: +d.dayMoneyLimit, label: 'ставки площадок' })) say(l, t);
      }
    }
    if ((E.TRACKER || '').trim().toLowerCase() === 'binom') {
      const map = String(E.BINOM_CAMPAIGN_MAP || '');
      const miss = KD.filter(id => !new RegExp('\\d+:kd' + id + '(,|$)').test(map.replace(/\s/g, '')));
      if (miss.length) say('!', `Kadam: добавьте в BINOM_CAMPAIGN_MAP пары binom_id:kd<ID> для кампаний ${miss.join(', ')}. Без них визиты Kadam группируются по общему BINOM_ZONE_TOKEN`);
    }
  });
  if (RM.length && (E.REMOBY_API_KEY || '').trim()) await safe('Remoby', async () => {
    const rb = (E.REMOBY_API_URL || 'https://api.remoby.com/v1').replace(/\/+$/, '');
    const rh = { headers: { Authorization: `Bearer ${E.REMOBY_API_KEY.trim()}`, Accept: 'application/json' } };
    const bal = await call(`${rb}/advertiser/balance`, rh);
    if (bal.s === 401 || bal.s === 403) return say('НЕТ', `Remoby: ключ не принят (${bal.s}${bal.b?.detail ? ', ' + bal.b.detail : ''})`);
    if (bal.s !== 200) return say('НЕТ', `Remoby: проверка ключа, ответ ${bal.s}`);
    say('ок', `Remoby: ключ принят, баланс ${bal.b?.balance} ${bal.b?.currency || ''}`);
    for (const id of RM) {
      const c = await call(`${rb}/campaigns?id=${encodeURIComponent(id)}`, rh);
      const d = c.s === 200 && Array.isArray(c.b?.items) ? c.b.items.find(x => String(x.id) === String(id)) : null;
      if (!d) { say('НЕТ', `Remoby: кампания ${id}, ответ ${c.s}. Проверьте номер`); continue; }
      say('ок', `Remoby: кампания ${id} «${d.name}», оплата ${d.pricing_model ?? '—'}, ставка ${d.price ?? '—'}, статус ${d.status}, дневной лимит ${d.limit_daily_budget ?? '—'}${d.managed_type === 'managed' ? ', ведёт менеджер Remoby' : ''}`);
    }
    if ((E.TRACKER || '').trim().toLowerCase() === 'binom') {
      const map = String(E.BINOM_CAMPAIGN_MAP || '');
      const miss = RM.filter(id => !new RegExp('\\d+:rm' + id + '(,|$)').test(map.replace(/\s/g, '')));
      if (miss.length) say('!', `Remoby: добавьте в BINOM_CAMPAIGN_MAP пары binom_id:rm<ID> для кампаний ${miss.join(', ')}. Без них визиты Remoby группируются по общему BINOM_ZONE_TOKEN`);
    }
  });
  const tracker = (E.TRACKER || 'keitaro').trim().toLowerCase();
  if (tracker !== 'keitaro' && tracker !== 'binom') say('НЕТ', `TRACKER=${E.TRACKER}: поддерживаются только keitaro и binom`);
  if (tracker === 'binom') {
    const binom = require('./binom');
    await safe('Binom', async () => {
      if (!E.BINOM_URL || !E.BINOM_API_KEY) return say('НЕТ', 'Binom: заполните BINOM_URL и BINOM_API_KEY в .env');
      if ((E.BINOM_PROXY || '').trim()) binom.parseBinomProxy(E.BINOM_PROXY.trim());
      const zt = E.BINOM_ZONE_TOKEN || 'token_1', ct = E.BINOM_CAMPAIGN_TOKEN || 'token_2';
      const cmap = binom.parseCampaignMap(E.BINOM_CAMPAIGN_MAP);
      const camps = await binom.listCampaigns(E.BINOM_URL, E.BINOM_API_KEY);
      if (!camps.ok) return say('НЕТ', `Binom: список кампаний, ответ ${camps.status}. Проверьте BINOM_URL и BINOM_API_KEY`);
      say('ок', `Binom v2: подключён, активных кампаний ${camps.campaigns.length}${cmap.binomToNet.size ? `, в BINOM_CAMPAIGN_MAP: ${cmap.binomToNet.size}` : ''}`);
      const vis = await binom.fetchVisitsReport(E.BINOM_URL, E.BINOM_API_KEY, { from: msk(7), to: msk(0), zoneToken: zt, campaignToken: ct, campaignMap: cmap });
      if (!vis.ok || vis.report.error) say('!', `Binom: отчёт по кликам ленда (${vis.report?.error || vis.status}). Запуску не мешает, но мусорные зоны будут отсеиваться медленнее`);
      else if (!vis.report.rows.length) say('!', 'Binom: визитов по кампаниям за 7 дней нет');
      else {
        const clicks = vis.report.rows.reduce((a, r) => a + +(r.clicks || 0), 0);
        const lp = vis.report.rows.reduce((a, r) => a + +(r.lp_clicks || 0), 0);
        say(lp ? 'ок' : '!', `Binom: визитов из зон ${clicks}, кликов с ленда ${lp}`);
      }
      const convs = await binom.fetchConversions(E.BINOM_URL, E.BINOM_API_KEY, { from: msk(30), to: msk(0), zoneToken: zt, campaignToken: ct, campaignMap: cmap, maxPages: 1 });
      if (!convs.ok) return say('НЕТ', `Binom: список конверсий, ответ ${convs.status}`);
      say('ок', `Binom: журнал конверсий читается, последних записей ${convs.rows.length}`);
      if (!convs.rows.length) say('!', 'конверсий за 30 дней нет: проверить статусы и зоны пока не на чем');
    });
  } else {
    await safe('Keitaro', async () => {
      const zp = E.KEITARO_ZONE_PARAM || 'sub_id_1', cp = E.KEITARO_CAMPAIGN_PARAM || 'sub_id_2';
      const v = await call(`${E.KEITARO_URL.replace(/\/+$/, '')}/admin_api/v1/report/build`, { method: 'POST', headers: { 'Api-Key': E.KEITARO_API_KEY, 'content-type': 'application/json' },
        body: JSON.stringify({ range: { from: msk(7), to: msk(0), timezone: 'Europe/Moscow' }, metrics: ['clicks', 'lp_clicks', 'bots'], grouping: [zp, cp], sort: [{ name: 'clicks', order: 'DESC' }], limit: 1000, offset: 0 }) });
      const ours = r => /^\d+(:|%3A)/i.test(r[zp] || '') || (RE.includes(String(r[cp] || '').replace(/^re/, '')) && RE.length > 0);
      const vr = (Array.isArray(v.b?.rows) ? v.b.rows : []).filter(ours), sum = f => vr.reduce((a, r) => a + +(r[f] || 0), 0);
      if (v.s !== 200 || !Array.isArray(v.b?.rows)) say('!', `Keitaro: отчёт по кликам ленда, ответ ${v.s}. Запуску не мешает, но мусорные зоны будут отсеиваться медленнее`);
      else if (!vr.length) say('!', 'Keitaro: визитов с кампаний автопилота за 7 дней нет');
      else say(sum('lp_clicks') ? 'ок' : '!', `Keitaro: визитов из зон ${sum('clicks')}, кликов с ленда ${sum('lp_clicks')}${sum('lp_clicks') ? '' : '. Кнопка ведёт в бота мимо Keitaro: проверьте, что в ней {offer}'}`);
      const k = await call(`${E.KEITARO_URL.replace(/\/+$/, '')}/admin_api/v1/conversions/log`, { method: 'POST', headers: { 'Api-Key': E.KEITARO_API_KEY, 'content-type': 'application/json' },
        body: JSON.stringify({ range: { from: msk(30), to: msk(0), timezone: 'Europe/Moscow' }, columns: ['conversion_id', 'sub_id', 'status', 'click_datetime', 'postback_datetime', 'revenue', zp, cp], sort: [{ name: 'postback_datetime', order: 'DESC' }], limit: 500, offset: 0 }) });
      const rows = k.b?.rows ?? k.b; if (k.s !== 200 || !Array.isArray(rows)) return say('НЕТ', `Keitaro: журнал конверсий, ответ ${k.s} ${JSON.stringify(k.b || '').slice(0, 200)}`);
      say('ок', `Keitaro: журнал конверсий читается, последних записей ${rows.length}`); if (!rows.length) return say('!', 'конверсий за 30 дней нет: проверить статусы и зоны пока не на чем');
      const miss = ['sub_id', 'status', 'click_datetime', 'postback_datetime', 'conversion_id'].filter(c => rows.every(r => r[c] === undefined)); if (miss.length) say('НЕТ', `Keitaro не вернул колонки: ${miss.join(', ')}`);
      const known = ['lead', 'reg', 'registration', 'reject', 'rejected', 'sale', 'trash'], st = {}; for (const r of rows) st[r.status] = (st[r.status] || 0) + 1;
      for (const [s, n] of Object.entries(st)) say(known.includes(String(s).toLowerCase()) ? 'ок' : 'НЕТ', `статус «${s}»: ${n}${known.includes(String(s).toLowerCase()) ? '' : ', неизвестен. Добавьте его в opt.status_map'}`);
      const pop = rows.filter(r => /^\d+(:|%3A)/i.test(r[zp] || '')); if (YT.length) say(pop.length ? 'ок' : '!', `зона YouTarget в ${zp}: у ${pop.length} из ${rows.length}`);
      if (RE.length) { const own = rows.filter(r => RE.includes(String(r[cp] || '').replace(/^re/, '')) && !pop.includes(r)), src = own.filter(r => r[zp]).length; say(own.length && src ? 'ок' : '!', `лидов ReachEffect по номеру кампании в ${cp}: ${own.length}, из них с источником в ${zp}: ${src}${own.length ? '' : '. Без номера кампании лиды этой сети не опознать: в ссылке нужен re{campaignid}'}`); }
      if (pop.length) { const camp = pop.filter(r => r[cp]).length; say(camp ? 'ок' : '!', `ID кампании в ${cp}: у ${camp} из ${pop.length}${camp ? '' : '. С одной кампанией это не мешает'}`); }
      const p = (n, f) => rows.filter(r => f(String(r.status).toLowerCase())).length; const regs = new Set(rows.filter(r => /^reg/.test(r.status)).map(r => r.sub_id)), leads = new Set(rows.filter(r => r.status === 'lead').map(r => r.sub_id));
      const lost = [...regs].filter(x => !leads.has(x)).length; if (lost) say('!', `у ${lost} квалификаций нет отдельного лида в Keitaro: выгрузка перезаписывает старт диалога. Автопилот восстановит его сам, но отчёты Keitaro занижены`);
    });
  
  }
  if (E.TELEGRAM_BOT_TOKEN && !E.TELEGRAM_CHAT_ID) say('НЕТ', 'Telegram: TELEGRAM_CHAT_ID пуст. Номер чата покажет make chat-id');
  else if (E.TELEGRAM_BOT_TOKEN) {
    let c, err; for (let i = 0; i < 3 && !c; i++) try { c = await call(`${E.TELEGRAM_API_URL}/bot${E.TELEGRAM_BOT_TOKEN}/getChat?chat_id=${encodeURIComponent(E.TELEGRAM_CHAT_ID)}`); } catch (e) { err = e.cause?.code || e.name; }
    if (!c) say('!', `Telegram: нет связи (${err}), 3 попытки. Запуску не мешает: сообщения копятся в базе и уйдут, когда связь появится`);
    else say(c.b?.ok ? 'ок' : 'НЕТ', c.b?.ok ? 'Telegram: чат доступен' : `Telegram: ${c.b?.description || c.s}`);
  }
  else say('!', 'Telegram не настроен: сообщения будут копиться в базе');
  console.log(bad ? `\nНайдено проблем: ${bad}. Исправьте их до запуска.` : `\nМожно запускать${warn ? `, предупреждений: ${warn}` : ''}.`); process.exit(bad ? 1 : 0);
})();

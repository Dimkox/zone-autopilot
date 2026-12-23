// Сквозной тест: настоящий n8n + настоящий Postgres + имитация внешних API.
// Нужны PG*-переменные (scripts/testdb.sh) и N8N_BIN с путём к n8n той же версии, что в docker-compose.yml.
const { spawnSync, spawn, execFileSync } = require('child_process'); const fs = require('fs'), path = require('path'), os = require('os');
const root = path.resolve(__dirname, '../..'), N8N = process.env.N8N_BIN || 'n8n', PORT = 8899, M = `http://127.0.0.1:${PORT}`;
const db = 'opt_e2e_' + process.pid, dir = fs.mkdtempSync(path.join(os.tmpdir(), 'n8n-e2e-'));
const secrets = ['kt-test-key', 'yt-test-token', 're-test-key', 'tg-test-token', 'db-test-password'];
const env = { ...process.env, PGDATABASE: db, N8N_USER_FOLDER: dir, N8N_ENCRYPTION_KEY: 'e2e-only-key', N8N_DIAGNOSTICS_ENABLED: 'false', N8N_BLOCK_ENV_ACCESS_IN_NODE: 'false', GENERIC_TIMEZONE: 'Europe/Moscow', N8N_LOG_LEVEL: 'error', N8N_RUNNERS_BROKER_PORT: '5690', N8N_PORT: '5691',
  OPT_DB_HOST: process.env.PGHOST, OPT_DB_PORT: process.env.PGPORT || '5432', OPT_DB_NAME: db, OPT_DB_USER: process.env.PGUSER || 'postgres', OPT_DB_PASSWORD: 'db-test-password',
  YOUTARGET_API_URL: M + '/yt', YOUTARGET_API_TOKEN: 'yt-test-token', YOUTARGET_CAMPAIGN_IDS: '101', REACHEFFECT_API_URL: M + '/re', REACHEFFECT_API_KEY: 're-test-key', REACHEFFECT_CAMPAIGN_IDS: '', REACHEFFECT_BASE_CPM: '0.2', REACHEFFECT_MAX_CPM: '0.5', KEITARO_URL: M + '/', KEITARO_API_KEY: 'kt-test-key', KEITARO_ZONE_PARAM: 'sub_id_1', KEITARO_CAMPAIGN_PARAM: 'sub_id_2',
  OPTIMIZER_MODE: 'auto', TARGET_LEAD: '0.69', TARGET_QUAL: '2.78', TARGET_CAC: '100', MAX_CAC: '200', BASE_CPM: '1.5', MAX_CPM: '1.8', HOLDOUT_PERCENT: '0', TELEGRAM_API_URL: M, TELEGRAM_BOT_TOKEN: 'tg-test-token', TELEGRAM_CHAT_ID: '-100', HEARTBEAT_URL: M + '/heartbeat' };
let ok = 0, bad = 0; const eq = (n, a, b) => { const p = JSON.stringify(a) === JSON.stringify(b); p ? ok++ : bad++; console.log(`${p ? '  ok  ' : 'ОШИБКА'} ${n}${p ? '' : `: получено ${JSON.stringify(a)}, ожидалось ${JSON.stringify(b)}`}`); };
const sql = (q, d = db) => execFileSync('psql', ['-qAtX', '-v', 'ON_ERROR_STOP=1', '-d', d, '-c', q], { env }).toString().trim();
const n8n = (...a) => spawnSync(N8N, a, { env, encoding: 'utf8', timeout: 240000, maxBuffer: 1e9 });
const wf = (id, expectFail) => { const r = n8n('execute', '--id=' + id); const good = r.status === 0 && !/Execution was NOT successful/.test(r.stdout + r.stderr); if (good === !!expectFail) { console.log((r.stdout + r.stderr).split('\n').filter(l => /rror|message/.test(l)).slice(0, 12).join('\n').slice(0, 2500)); } eq(`воркфлоу ${id} ${expectFail ? 'сообщил об ошибке' : 'выполнен'}`, good, !expectFail); };
const get = async () => (await fetch(M + '/_state', { headers: { connection: 'close' } })).json(), set = b => fetch(M + '/_set', { method: 'POST', headers: { connection: 'close' }, body: JSON.stringify(b) });
const day = n => new Date(Date.now() + 3 * 3600e3 - n * 864e5).toISOString().slice(0, 10);
// ReachEffect: подключается к уже работающей базе, YouTarget при этом не задет
const reach = async () => {
  const R = async () => (await get()).re, setR = async p => set({ re: { ...await R(), ...p } }), q = () => sql(`UPDATE opt.decision SET claimed_at=NULL WHERE status='queued'`);
  wf('zaCollectRe00001'); wf('zaApplyRe0000001'); eq('ReachEffect не настроен: ни одного запроса', (await R()).calls, 0);
  const spend = {}, conv = [], visits = {}, src = (z, d, v) => { (spend[z] = spend[z] || {})[day(d)] = v; if (z) (visits[day(d)] = visits[day(d)] || {})['re500|' + z] = [Math.round(v / 0.2 * 640), z === 'bg' ? 900 : 60]; };
  const lead = (z, d, st = 'lead', sub = 're.' + conv.length, c = 're500') => { conv.push({ conversion_id: 'r' + conv.length, sub_id: sub, status: st, click_datetime: `${day(d)} 09:00:00`, postback_datetime: `${day(d)} 09:05:00`, revenue: 0, sub_id_1: z, sub_id_2: c }); return sub; };
  for (let d = 1; d <= 8; d++) { src('bg', d, 60); for (let i = 0; i < 110; i++) { const s = lead('bg', d, 'lead', undefined, i % 2 ? 're500' : '500'); if (i < 45) lead('bg', d, 'reg', s); } src('', d, 3); for (let i = 0; i < 5; i++) lead('', d); }
  for (let i = 0; i < 1100; i++) src('tail' + i, 2, 0.002);  // две страницы отчёта
  src('dead+1/a', 3, 9); src('dead2', 3, 7); src('dead3', 3, 5);
  await set({ conversions: conv, visits, wrapRows: true }); await setR({ spend }); env.REACHEFFECT_CAMPAIGN_IDS = '500';
  const yt = (await get()).writes.length; wf('zaCollectRe00001'); sql(`UPDATE opt.campaign_cfg SET override_mode='off' WHERE campaign_id='101'`); wf('zaCollectKt00001'); wf('zaCollectRe00001');
  const paid = Object.values(spend).flatMap(o => Object.values(o)).reduce((a, b) => a + b, 0);
  eq('расход по источникам, все страницы', sql(`SELECT count(DISTINCT zone_id)||':'||round(sum(spend),2) FROM opt.zone_spend WHERE campaign_id='re500'`), Object.keys(spend).length + ':' + paid.toFixed(2)); eq('итог кампании', +sql(`SELECT round(sum(spend),2) FROM opt.campaign_spend WHERE campaign_id='re500'`), +paid.toFixed(2));
  eq('лиды у ReachEffect, с re и без', sql(`SELECT count(DISTINCT e.subid) FROM opt.event e JOIN opt.click k USING (subid) WHERE k.campaign_id='re500' AND e.type='message'`), String(new Set(conv.map(c => c.sub_id)).size)); eq('визиты у ReachEffect', sql(`SELECT count(DISTINCT zone_id) FROM opt.zone_visit WHERE campaign_id='re500' AND zone_id<>''`), String(Object.keys(spend).length - 1));
  eq('ставка, лимит, объявления', sql(`SELECT base_cpm||':'||day_limit||':'||net_ads::text||':'||coalesce(filter_id::text,'-') FROM opt.campaign_cfg WHERE campaign_id='re500'`), '0.2:5000:{71}:-');
  sql(`UPDATE opt.campaign_cfg SET bid_since=current_date-9, sale_lag_days=60 WHERE campaign_id='re500'`); wf('zaAutopilot00001');
  eq('план ReachEffect', sql(`SELECT string_agg(unit_id||':'||action, ',' ORDER BY unit_id) FROM opt.decision WHERE campaign_id='re500' AND status='queued'`), 'bid:bid,dead+1/a:kill,dead2:kill,dead3:kill');
  // список создан, а ответ потерян: второй раз находим его по имени, а не создаём
  await setR({ dropReply: true }); wf('zaApplyRe0000001'); let r = await R(), own = () => r.lists.filter(f => f.name === 'zone-autopilot 500' && f.type === 'subid_excl');
  eq('ответ потерян: не засчитано, ставка прошла', [own().length, sql(`SELECT count(*) FROM opt.decision WHERE campaign_id='re500' AND status='applied' AND action='kill'`), r.ads.map(a => a.bid_amount)], [1, '0', [0.25, 0.9]]);
  q(); wf('zaApplyRe0000001'); r = await R(); eq('список найден и не продублирован', [own().length, own()[0].items.length, own()[0].campaign_ids, own()[0].ad_type], [1, 1, [500], 11]);
  wf('zaApplyRe0000001'); r = await R(); eq('остальные источники отключены', [[...own()[0].items].sort(), sql(`SELECT count(*) FROM opt.decision WHERE campaign_id='re500' AND status IN ('queued','sending')`)], [['dead+1/a', 'dead2', 'dead3'], '0']);
  eq('список другого типа не тронут', r.lists[0].items, ['x']); wf('zaCollectRe00001'); eq('свои правки не приняты за ручные', sql(`SELECT count(*) FROM opt.lock_manual('re500')`), '0');
  // поздняя продажа возвращает источник
  sql(`UPDATE opt.zone_state SET since=now()-interval '1 day' WHERE campaign_id='re500' AND zone_id='dead+1/a'; UPDATE opt.decision SET applied_at=now()-interval '1 day' WHERE campaign_id='re500'; INSERT INTO opt.decision(campaign_id,unit_id,action,rule,old_weight) VALUES ('re500','dead+1/a','restore','late_sale',1)`);
  wf('zaApplyRe0000001'); r = await R(); eq('источник возвращён, знаки в номере не мешают', [[...own()[0].items].sort(), sql(`SELECT state FROM opt.zone_state WHERE campaign_id='re500' AND zone_id='dead+1/a'`)], [['dead2', 'dead3'], 'active']);
  // человек вынул источник из списка
  await setR({ lists: r.lists.map(f => f.id === own()[0].id ? { ...f, items: ['dead3'] } : f) }); sql(`UPDATE opt.zone_state SET since=now()-interval '1 day' WHERE campaign_id='re500'`); wf('zaCollectRe00001'); eq('ручное включение закреплено', sql(`SELECT string_agg(z, ',') FROM opt.lock_manual('re500') z`), 'dead2');
  // остановка и запуск
  sql(`INSERT INTO opt.decision(campaign_id,level,unit_id,action,rule) VALUES ('re500','campaign','re500','pause','tracking_today')`); wf('zaApplyRe0000001'); eq('кампания остановлена', [(await R()).card.is_paused, sql(`SELECT paused_rule FROM opt.campaign_cfg WHERE campaign_id='re500'`)], [true, 'tracking_today']);
  sql(`SELECT opt.request_resume('re500')`); wf('zaApplyRe0000001'); eq('и запущена', [(await R()).card.is_paused, sql(`SELECT paused_at IS NULL FROM opt.campaign_cfg WHERE campaign_id='re500'`)], [false, 't']);
  eq('YouTarget при этом не задет', (await get()).writes.length, yt); sql(`INSERT INTO opt.decision(campaign_id,unit_id,action,rule) VALUES ('re500','tail1','kill','msg_cost'); INSERT INTO opt.decision(campaign_id,level,unit_id,action,rule,old_weight,new_weight) VALUES ('re500','campaign','bid','bid','ramp',0.25,0.3)`); wf('zaApply000000001'); eq('воркфлоу YouTarget чужую очередь не берёт', sql(`SELECT status FROM opt.decision WHERE unit_id='tail1'`), 'queued');
};
(async () => {
  const mock = spawn(process.execPath, [path.join(__dirname, 'mock.js')], { env: { ...env, MOCK_PORT: PORT }, stdio: 'inherit' });
  try {
    await new Promise(r => setTimeout(r, 700)); sql(`CREATE DATABASE ${db}`, 'postgres'); execFileSync('sh', [path.join(root, 'db/migrate.sh')], { env });
    // данные: 260 зон, 1300+ конверсий, то есть несколько страниц у обоих API
    const zones = {}, spend = {}, conv = []; let k = 0;
    const lead = (z, d, st = 'lead', sub = `28pd${++k}.3.e`, h = '12:00:00') => { conv.push({ conversion_id: 'c' + conv.length, sub_id: sub, status: st, click_datetime: `${day(d)} 00:00:30`, postback_datetime: `${day(d)} ${h}`, revenue: 0, sub_id_1: z.replace(':', '%3A'), sub_id_2: '101' }); return sub; };
    const zone = (z, d, s) => { zones[z] = zones[z] || { enabled: true, coeff: 100 }; (spend[z] = spend[z] || {})[day(d)] = s; };
    for (let d = 1; d <= 8; d++) { zone('900:bg', d, 100); for (let i = 0; i < 160; i++) lead('900:bg', d); for (let i = 0; i < 40; i++) lead('900:bg', d, 'reg', conv[conv.length - 160 + i * 0].sub_id, '18:00:00'); }
    for (let i = 0; i < 255; i++) zone(`800:z${i}`, 2, 0.01);
    zone('1:dead', 3, 6); zone('2:dead', 3, 5); zone('3:weak', 3, 20); for (let i = 0; i < 16; i++) lead('3:weak', 3);
    const s = lead('3:weak', 3); lead('3:weak', 3, 'reg', s, '13:00:00'); lead('3:weak', 3, 'reject', s, '14:00:00');
    // Keitaro: фон кликает, дорогие мёртвые зоны тоже видны, «немая» зона тратит, но никто не жмёт кнопку
    zone('4:mute', 2, 0.9); const visits = {}; for (const [z, o] of Object.entries(spend)) for (const [d, v] of Object.entries(o)) (visits[d] = visits[d] || {})[z] = [Math.round(v * 430), z === '900:bg' ? 1100 : z === '3:weak' ? 90 : 0];
    conv.sort((a, b) => a.postback_datetime < b.postback_datetime ? -1 : 1);
    await set({ zones, spend, visits, conversions: conv });
    eq('импорт ключей-ссылок', n8n('import:credentials', '--input=' + path.join(root, 'n8n/credentials/credentials.json')).status, 0);
    eq('импорт воркфлоу', n8n('import:workflow', '--separate', '--input=' + path.join(root, 'n8n/workflows')).status, 0);
    const ids = fs.readdirSync(path.join(root, 'n8n/workflows')).map(f => JSON.parse(fs.readFileSync(path.join(root, 'n8n/workflows', f))).id);
    eq('публикация воркфлоу', ids.map(id => n8n('publish:workflow', '--id=' + id).status), ids.map(() => 0));

    wf('zaCollectKt00001'); wf('zaCollectYt00001'); wf('zaCollectKt00001');
    const subs = new Set(conv.map(c => c.sub_id)).size;
    eq('все лиды в базе', +sql(`SELECT count(*) FROM opt.event WHERE type='message'`), subs);
    eq('откат reject учтён', sql(`SELECT count(*) FROM opt.event WHERE subid='${s}' AND type='qualified'`), '0');
    eq('все зоны всех страниц', +sql('SELECT count(DISTINCT zone_id) FROM opt.zone_spend'), Object.keys(zones).length);
    eq('расход сходится', +sql('SELECT round(sum(spend),2) FROM opt.zone_spend'), +Object.values(spend).flatMap(o => Object.values(o)).reduce((a, b) => a + b, 0).toFixed(2));
    eq('первая загрузка за 30 дней', sql('SELECT min(stat_date)::text FROM opt.zone_spend'), day(8));
    eq('единица коэффициента', sql(`SELECT coeff_scale FROM opt.campaign_cfg WHERE campaign_id='101'`), '100');
    eq('win-rate собран', sql(`SELECT count(*)||':'||round(100*max(win_rate)) FROM opt.zone_spend z, opt.v_win_rate WHERE z.bids>0`), Object.values(spend).reduce((n, o) => n + Object.keys(o).length, 0) + ':10');
    eq('визиты и клики ленда собраны', sql(`SELECT count(*)||':'||sum(lp_clicks) FROM opt.zone_visit WHERE stat_date >= current_date-14`), Object.values(visits).reduce((n, o) => n + Object.keys(o).length, 0) + ':' + Object.values(visits).flatMap(o => Object.values(o)).reduce((n, v) => n + v[1], 0));
    eq('итог кампании и дневной лимит', sql(`SELECT count(*)||':'||(sum(spend)=(SELECT sum(spend) FROM opt.zone_spend))||':'||(SELECT day_limit FROM opt.campaign_cfg WHERE campaign_id='101') FROM opt.campaign_spend`), '8:true:5000');
    sql(`UPDATE opt.campaign_cfg SET bid_since=current_date-9, sale_lag_days=60`); // продажам рано: судим по лидам
    wf('zaAutopilot00001');
    eq('план на день', sql(`SELECT string_agg(unit_id||':'||action, ',' ORDER BY unit_id) FROM opt.decision WHERE status='queued' AND unit_id NOT LIKE '900%'`), '1:dead:kill,2:dead:kill,3:weak:weight,4:mute:kill,bid:bid');
    eq('немая зона отключена по кликам', sql(`SELECT rule FROM opt.decision WHERE unit_id='4:mute'`), 'click_cost');
    let st = await get(); eq('до применения в сеть ничего не ушло', st.writes.length, 0);
    wf('zaApply000000001'); st = await get();
    eq('пробная запись: по одной каждого вида', [Object.values(st.zones).filter(z => !z.enabled).length, st.writes.length], [1, 3]); eq('ставка кампании поднята в пределах потолка', [st.campaign.cost > 1.57 && st.campaign.cost <= 1.8, sql(`SELECT base_cpm||':'||(bid_since=current_date) FROM opt.campaign_cfg WHERE campaign_id='101'`)], [true, st.campaign.cost + ':true']);
    // сбой сети на второй волне
    await set({ fail: { 'PUT/yt/selective_coeffs/filter': 1 } }); wf('zaApply000000001');
    eq('сбой записи: решение вернулось в очередь', sql(`SELECT count(*) FROM opt.decision WHERE status='queued' AND attempts=1 AND action='kill'`), '1');
    sql(`UPDATE opt.decision SET claimed_at=now()-interval '10 min' WHERE status='queued'`); wf('zaApply000000001'); st = await get();
    eq('повтор дожал', ['1:dead', '2:dead', '4:mute', '3:weak'].map(z => st.zones[z].enabled), [false, false, false, true]);
    eq('коэффициент в сети = в базе', Math.round(st.zones['3:weak'].coeff), Math.round(100 * +sql(`SELECT weight FROM opt.zone_state WHERE zone_id='3:weak'`)));
    eq('очередь пуста', sql(`SELECT count(*) FROM opt.decision WHERE status IN ('queued','sending')`), '0');
    const w = st.writes.length; wf('zaApply000000001'); wf('zaAutopilot00001'); st = await get(); eq('повторный запуск ничего не меняет', [st.writes.length, sql('SELECT count(*) FROM opt.run')], [w, '1']);
    wf('zaCollectYt00001'); eq('свои правки не приняты за ручные', sql(`SELECT count(*) FROM opt.lock_manual('101')`), '0');
    wf('zaWatchdog000001'); st = await get(); eq('отчёт дошёл в чат один раз', st.sent.filter(t => /Кампания 101/.test(t) && /Решения: отключить 3/.test(t)).length, 1); eq('внешний пульс', st.beats >= 1, true);
    wf('zaWatchdog000001'); eq('без повторов', (await get()).sent.length, st.sent.length);
    // отчёт с win-rate закрыт: сбор расхода всё равно засчитан, в чат уходит одно предупреждение
    sql(`UPDATE opt.campaign_cfg SET spend_loaded_at=NULL`); await set({ noStat: true }); wf('zaCollectYt00001'); eq('без win-rate сбор завершён', sql(`SELECT (spend_loaded_at IS NOT NULL)||':'||(SELECT count(*) FROM opt.outbox WHERE dedupe_key LIKE 'bids:%') FROM opt.campaign_cfg WHERE campaign_id='101'`), 'true:1'); await set({ noStat: false }); wf('zaWatchdog000001');
    // отчёт по ленду закрыт или обрезан: лиды собраны, старые клики целы
    { const n = sql('SELECT sum(lp_clicks) FROM opt.zone_visit'); for (const f of [{ noVisits: true }, { noVisits: false, cutRows: 5 }]) { await set(f); wf('zaCollectKt00001'); } eq('без отчёта по ленду сбор завершён, клики целы', sql(`SELECT (events_loaded_at > now()-interval '2 min')||':'||(SELECT sum(lp_clicks) FROM opt.zone_visit)||':'||(SELECT count(*) FROM opt.outbox WHERE dedupe_key LIKE 'visits:%') FROM opt.campaign_cfg WHERE campaign_id='101'`), `true:${n}:1`); await set({ cutRows: 0 }); }
    // сегодня деньги уходят, а лидов нет: остановка без ожидания завтрашнего расчёта; лиды дошли — запуск
    { const sp = { ...spend, '900:bg': { ...spend['900:bg'], [day(0)]: 60 } }; await set({ spend: sp }); wf('zaCollectYt00001'); wf('zaCollectKt00001'); sql(`UPDATE opt.campaign_cfg SET spend_loaded_at=now(), events_loaded_at=now()+interval '10 min', pace_checked_at=NULL`); wf('zaWatchdog000001'); wf('zaApply000000001');
      eq('остановлена в тот же день', [(await get()).campaign.is_running, sql(`SELECT paused_rule FROM opt.campaign_cfg WHERE campaign_id='101'`)], [false, 'tracking_today']);
      const stamp = new Date(Date.now() + 3 * 36e5).toISOString().slice(0, 19).replace('T', ' '), late = Array.from({ length: 95 }, (_, i) => ({ ...conv[0], conversion_id: 'late' + i, sub_id: 'late.' + i, status: 'lead', sub_id_1: '900%3Abg', click_datetime: stamp, postback_datetime: stamp })); await set({ conversions: [...conv, ...late] }); wf('zaCollectKt00001'); wf('zaCollectYt00001'); wf('zaWatchdog000001'); wf('zaApply000000001');
      eq('лиды дошли: запущена сама', [(await get()).campaign.is_running, sql(`SELECT paused_at IS NULL FROM opt.campaign_cfg WHERE campaign_id='101'`)], [true, 't']); await set({ spend, conversions: conv }); }
    // ставку или лимит сменили в кабинете уже после сбора данных: повышение из очереди не уходит
    { const bid = async (why, patch) => { const base = +sql(`SELECT base_cpm FROM opt.campaign_cfg WHERE campaign_id='101'`); sql(`UPDATE opt.campaign_cfg SET max_cpm=9 WHERE campaign_id='101'; INSERT INTO opt.decision(campaign_id,level,unit_id,action,rule,old_weight,new_weight) VALUES ('101','campaign','bid','bid','ramp',${base},${base}*1.2)`);
        const s0 = await get(); await set(patch(s0.campaign)); const n = s0.writes.filter(w => 'cost' in w).length; wf('zaApply000000001');
        eq(`повышение не ушло: ${why}`, [(await get()).writes.filter(w => 'cost' in w).length - n, sql(`SELECT status||': '||(api_response->>'why') FROM opt.decision WHERE action='bid' ORDER BY id DESC LIMIT 1`).replace(/[\d.]+/g, 'N')], [0, why]); };
      await bid('expired: ставка в кабинете уже N, а не N', c => ({ campaign: { ...c, cost: 1.1 } })); eq('ставка человека на месте', [(await get()).campaign.cost, sql(`SELECT base_cpm FROM opt.campaign_cfg WHERE campaign_id='101'`)], [1.1, '1.1']);
      await bid('expired: дневного лимита в кабинете нет', () => ({ dayLimit: null })); await set({ dayLimit: 5000 }); }
    // Keitaro лежит
    const t0 = sql(`SELECT events_loaded_at FROM opt.campaign_cfg WHERE campaign_id='101'`); await set({ fail: { 'conversions/log': 99 } }); wf('zaCollectKt00001', true);
    eq('сбой сбора не выдан за успех', sql(`SELECT events_loaded_at FROM opt.campaign_cfg WHERE campaign_id='101'`), t0); await set({ fail: {} });
    // пустой журнал и ответ массивом
    await set({ conversions: [], wrapRows: false }); wf('zaCollectKt00001'); eq('пустой журнал: загрузка засчитана', sql(`SELECT events_loaded_at <> '${t0}' FROM opt.campaign_cfg WHERE campaign_id='101'`), 't');
    await set({ conversions: [{ ...conv[0], sub_id: 'arr.1', conversion_id: 'arr' }] }); wf('zaCollectKt00001'); eq('ответ массивом', sql(`SELECT count(*) FROM opt.click WHERE subid='arr.1'`), '1');
    // остановка кампании: $700 без продаж
    sql(`UPDATE opt.campaign_cfg SET last_day_done=NULL, quality_through=current_date-1, sale_lag_days=0`); wf('zaAutopilot00001'); wf('zaApply000000001'); eq('кампания остановлена при CAC выше потолка', [(await get()).campaign.is_running, sql(`SELECT paused_rule FROM opt.campaign_cfg WHERE campaign_id='101'`)], [false, 'cac_ceiling']);
    // запуск вручную: пока сеть не подтвердила, кампания считается остановленной
    sql(`SELECT opt.request_resume('101')`); await set({ ignoreStart: true }); wf('zaApply000000001'); eq('запуск не подтверждён: пауза сохранена', sql(`SELECT (paused_at IS NOT NULL)||':'||(SELECT status FROM opt.decision WHERE action='resume' AND rule='manual') FROM opt.campaign_cfg WHERE campaign_id='101'`), 'true:queued');
    await set({ ignoreStart: false }); sql(`UPDATE opt.decision SET claimed_at=NULL WHERE status='queued'`); wf('zaApply000000001'); eq('запуск подтверждён', [(await get()).campaign.is_running, sql(`SELECT (paused_at IS NULL)||':'||(SELECT status FROM opt.decision WHERE action='resume' AND rule='manual') FROM opt.campaign_cfg WHERE campaign_id='101'`)], [true, 'true:applied']);
    await reach(); // вторая сеть включается позже первой, на той же базе
    eq('лишних адресов не запрашивали', (await get()).miss || [], []); eq('ошибок авторизации не было', (await get()).badAuth, 0);
    // ключи не осели в n8n
    const dump = fs.readdirSync(path.join(dir, '.n8n')).filter(f => /sqlite/.test(f)).map(f => fs.readFileSync(path.join(dir, '.n8n', f), 'latin1')).join(''); eq('ключей нет в базе n8n', secrets.filter(x => dump.includes(x)), []);
    const ex = path.join(dir, 'c.json'); n8n('export:credentials', '--all', '--decrypted', '--output=' + ex); eq('в n8n только ссылки на .env', secrets.filter(x => fs.readFileSync(ex, 'utf8').includes(x)), []);
  } catch (e) { bad++; console.log('ОШИБКА', e.stack); } finally {
    mock.kill(); if (!process.env.KEEP) { try { sql(`DROP DATABASE IF EXISTS ${db} WITH (FORCE)`, 'postgres'); fs.rmSync(dir, { recursive: true, force: true }); } catch {} } else console.log(db, dir);
    console.log(bad ? `СКВОЗНОЙ ТЕСТ: ошибок ${bad}, прошло ${ok}` : `СКВОЗНОЙ ТЕСТ: все проверки прошли (${ok})`); process.exit(bad ? 1 : 0);
  }
})();

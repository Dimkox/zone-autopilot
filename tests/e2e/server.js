// Тест сервера: воркфлоу запускаются по расписанию, сбой воркфлоу доходит до чата.
// Расписание на время теста ускорено до раза в минуту.
// Нужны PG*-переменные (scripts/testdb.sh) и N8N_BIN с путём к n8n той же версии, что в docker-compose.yml.
const { spawnSync, spawn, execFileSync } = require('child_process'); const fs = require('fs'), path = require('path'), os = require('os');
const root = path.resolve(__dirname, '../..'), N8N = process.env.N8N_BIN || 'n8n', PORT = 8898, M = `http://127.0.0.1:${PORT}`;
const db = 'optimizer', dir = fs.mkdtempSync(path.join(os.tmpdir(), 'n8n-srv-'));
const secrets = ['kt-test-key', 'yt-test-token', 're-test-key', 'tg-test-token', 'db-test-password'];
const env = { ...process.env, PGDATABASE: db, N8N_USER_FOLDER: dir, N8N_ENCRYPTION_KEY: 'e2e-only-key', N8N_DIAGNOSTICS_ENABLED: 'false', N8N_BLOCK_ENV_ACCESS_IN_NODE: 'false', GENERIC_TIMEZONE: 'Europe/Moscow', N8N_LOG_LEVEL: 'error', N8N_RUNNERS_BROKER_PORT: '5692', N8N_PORT: '5693', N8N_LISTEN_ADDRESS: '127.0.0.1', DB_TYPE: 'postgresdb', DB_POSTGRESDB_HOST: process.env.PGHOST, DB_POSTGRESDB_PORT: process.env.PGPORT || '5432', DB_POSTGRESDB_USER: 'n8n', DB_POSTGRESDB_DATABASE: 'n8n', DB_POSTGRESDB_PASSWORD: 'n8n-db-pass', N8N_DB_PASSWORD: 'n8n-db-pass',
  OPT_DB_HOST: process.env.PGHOST, OPT_DB_PORT: process.env.PGPORT || '5432', OPT_DB_NAME: db, OPT_DB_USER: 'optimizer', OPT_DB_PASSWORD: 'db-test-password',
  YOUTARGET_API_URL: M + '/yt', YOUTARGET_API_TOKEN: 'yt-test-token', YOUTARGET_CAMPAIGN_IDS: '101', REACHEFFECT_API_URL: M + '/re', REACHEFFECT_API_KEY: '', REACHEFFECT_CAMPAIGN_IDS: '', KEITARO_URL: M + '/', KEITARO_API_KEY: 'kt-test-key', KEITARO_ZONE_PARAM: 'sub_id_1', KEITARO_CAMPAIGN_PARAM: 'sub_id_2',
  OPTIMIZER_MODE: 'auto', TARGET_LEAD: '0.69', TARGET_QUAL: '2.78', TARGET_CAC: '100', MAX_CAC: '200', BASE_CPM: '1.5', HOLDOUT_PERCENT: '0', TELEGRAM_API_URL: M, TELEGRAM_BOT_TOKEN: 'tg-test-token', TELEGRAM_CHAT_ID: '-100', HEARTBEAT_URL: M + '/heartbeat' };
let ok = 0, bad = 0; const eq = (n, a, b) => { const p = JSON.stringify(a) === JSON.stringify(b); p ? ok++ : bad++; console.log(`${p ? '  ok  ' : 'ОШИБКА'} ${n}${p ? '' : `: получено ${JSON.stringify(a)}, ожидалось ${JSON.stringify(b)}`}`); };
const sql = (q, d = db) => execFileSync('psql', ['-qAtX', '-v', 'ON_ERROR_STOP=1', '-d', d, '-c', q], { env }).toString().trim();
const n8n = (...a) => spawnSync(N8N, a, { env, encoding: 'utf8', timeout: 240000, maxBuffer: 1e9 });
const wf = (id, expectFail) => { const r = n8n('execute', '--id=' + id); const good = r.status === 0 && !/Execution was NOT successful/.test(r.stdout + r.stderr); if (good === !!expectFail) { console.log((r.stdout + r.stderr).split('\n').filter(l => /rror|message/.test(l)).slice(0, 12).join('\n').slice(0, 2500)); } eq(`воркфлоу ${id} ${expectFail ? 'сообщил об ошибке' : 'выполнен'}`, good, !expectFail); };
const get = async () => (await fetch(M + '/_state', { headers: { connection: 'close' } })).json(), set = b => fetch(M + '/_set', { method: 'POST', headers: { connection: 'close' }, body: JSON.stringify(b) });
const drop = () => { for (const d of ['optimizer', 'n8n']) sql(`DROP DATABASE IF EXISTS ${d} WITH (FORCE)`, 'postgres'); };
const day = n => new Date(Date.now() + 3 * 3600e3 - n * 864e5).toISOString().slice(0, 10);
(async () => {
  const mock = spawn(process.execPath, [path.join(__dirname, 'mock.js')], { env: { ...env, MOCK_PORT: PORT }, stdio: 'inherit' }); let srv;
  try {
    await new Promise(r => setTimeout(r, 700)); drop();
    // тот же путь, что в docker-compose: setup.sh → preflight → n8n-import.sh → start
    execFileSync('sh', [path.join(root, 'db/setup.sh')], { env }); eq('setup.sh повторяется безопасно', spawnSync('sh', [path.join(root, 'db/setup.sh')], { env }).status, 0);
    const pf = () => spawnSync(process.execPath, [path.join(root, 'scripts/preflight.js')], { env, encoding: 'utf8' });
    const now = new Date(Date.now() + 3 * 36e5).toISOString().slice(0, 19).replace('T', ' '); const row = (i, st) => ({ conversion_id: 'p' + i, sub_id: 's' + i, status: st, click_datetime: now, postback_datetime: now, revenue: 0, sub_id_1: '5%3Aabc', sub_id_2: '101' });
    await set({ zones: { '5:abc': { enabled: true, coeff: 100 } }, spend: { '5:abc': { [now.slice(0, 10)]: 1 } }, conversions: [row(1, 'lead'), row(2, 'reg')] });
    let p = pf(); eq('preflight: всё готово', p.status, 0); console.log(p.stdout.replace(/^/gm, '    '));
    await set({ editable: false, conversions: [row(1, 'lead'), row(2, 'deposit_x')] }); p = pf(); eq('preflight ловит автоправила и незнакомый статус', [p.status, /автоправила/.test(p.stdout), /deposit_x/.test(p.stdout)], [1, true, true]); await set({ editable: true, conversions: [] });
    // клики ленда и потолок ставки
    { const pfm = m => spawnSync(process.execPath, [path.join(root, 'scripts/preflight.js')], { env: { ...env, MAX_CPM: m }, encoding: 'utf8' }).stdout, d0 = now.slice(0, 10);
      await set({ conversions: [row(1, 'lead')], visits: { [d0]: { '5:abc': [40, 0] } } }); eq('preflight: кнопка ведёт мимо Keitaro', /мимо Keitaro/.test(pfm('')), true);
      await set({ visits: { [d0]: { '5:abc': [40, 3] } } }); eq('preflight: клики ленда видны', /визитов из зон 40, кликов с ленда 3/.test(pfm('')), true);
      await set({ noVisits: true }); const o = pfm(''); eq('preflight: нет отчёта по ленду, запуску не мешает', [/ответ 422/.test(o), /Можно запускать/.test(o)], [true, true]); await set({ noVisits: false });
      eq('preflight: потолок ниже ставки', /ниже нынешней ставки/.test(pfm('1')), true); eq('preflight: потолок и лимит на месте', /до 4, дневной лимит 5000/.test(pfm('4')), true);
      await set({ dayLimit: null }); eq('preflight: потолок без дневного лимита', /дневного лимита в кабинете нет/.test(pfm('4')), true); await set({ dayLimit: 5000, conversions: [] }); }
    // ReachEffect: проверка ключа, прав, оплаты и ставок
    { const E = { REACHEFFECT_API_KEY: 're-test-key', REACHEFFECT_CAMPAIGN_IDS: '500', REACHEFFECT_BASE_CPM: '0.2' }, go = (e = {}, f = 'preflight.js') => spawnSync(process.execPath, [path.join(root, 'scripts', f)], { env: { ...env, ...E, ...e }, encoding: 'utf8' }), re0 = (await get()).re, re = async x => set({ re: { ...re0, ...x } });
      await set({ conversions: [{ ...row(1, 'lead'), sub_id_1: 'src-7', sub_id_2: 're500' }, row(2, 'lead')] }); await re({ spend: { 'src-7': { [now.slice(0, 10)]: 3 }, '': { [now.slice(0, 10)]: 1 } } });
      let x = go(); eq('preflight: обе сети готовы', [x.status, /прав достаточно/.test(x.stdout), /кампания 500, оплата CPM, ставка 0.2, включена/.test(x.stdout), /лидов ReachEffect.*: 1, .*: 1/.test(x.stdout)], [0, true, true, true]); console.log(x.stdout.replace(/^/gm, '    '));
      x = go({ YOUTARGET_API_TOKEN: '', YOUTARGET_CAMPAIGN_IDS: '' }); eq('preflight: только ReachEffect', [x.status, /зона YouTarget/.test(x.stdout)], [0, false]);
      x = go({ YOUTARGET_CAMPAIGN_IDS: '', REACHEFFECT_CAMPAIGN_IDS: '' }); eq('preflight: ни одной кампании', [x.status, /ни одной кампании/.test(x.stdout)], [1, true]);
      x = go({ REACHEFFECT_API_KEY: 'wrong' }); eq('preflight: ключ ReachEffect не принят', [x.status, /MyAccount/.test(x.stdout)], [1, true]);
      await re({ scopes: ['account.read', 'stats.read'], card: { ...re0.card, selling_type: 2 }, offered: ['domain_excl'] }); x = go(); eq('preflight: нет прав, не CPM, списки закрыты', [x.status, /не хватает прав: campaigns.read.*tracking.write/.test(x.stdout), /оплата не по CPM/.test(x.stdout), /subid_excl/.test(x.stdout)], [1, true, true, true]);
      await re({ scopes: re0.scopes.filter(s => s !== 'campaigns.write') }); eq('preflight: право менять ставку нужно только с потолком', [go().status, /не хватает прав: campaigns.write/.test(go({ REACHEFFECT_MAX_CPM: '0.5' }).stdout)], [0, true]);
      await re({ ads: [{ id: 1, isactive: true, bid_amount: 0.2 }, { id: 2, isactive: true, bid_amount: 0.3 }], card: { ...re0.card, use_daily_budget: false } }); x = go({ REACHEFFECT_MAX_CPM: '0.1' }); eq('preflight: разные ставки, нет бюджета, низкий потолок', [x.status, /разные ставки/.test(x.stdout), /дневного бюджета нет/.test(x.stdout), /ниже нынешней/.test(x.stdout)], [1, true, true, true]);
      await re({ spend: { 'src-7': { [now.slice(0, 10)]: 3 }, '': { [now.slice(0, 10)]: 1 } } }); x = go({}, 'diag.js'); eq('diag: ReachEffect', [x.status, /ReachEffect, кампания 500: ответ 200, оплата CPM, включена/.test(x.stdout), /минимальная 0.14/.test(x.stdout), /источников 2, расход 4, время сети Europe\/Amsterdam, без номера источника 1/.test(x.stdout), secrets.some(s => x.stdout.includes(s))], [0, true, true, true, false]); console.log(x.stdout.split('\n').filter(l => /ReachEffect|^  /.test(l)).slice(0, 12).join('\n').replace(/^/gm, '    '));
      await re({}); await set({ conversions: [] }); }
    // помощники первого запуска: chat-id.js, diag.js и поведение проверки при сбоях Telegram и токена
    const js = (f, e = {}) => spawnSync(process.execPath, [path.join(root, 'scripts', f)], { env: { ...env, ...e }, encoding: 'utf8' }), clean = x => !secrets.some(s => (x.stdout + x.stderr).includes(s));
    p = js('chat-id.js'); eq('chat-id: боту никто не писал', [p.status, /напишите боту/i.test(p.stdout)], [1, true]);
    await set({ updates: [{ message: { chat: { id: 55, first_name: 'Анна' } } }, { my_chat_member: { chat: { id: -77, title: 'Отчёты' } } }] });
    p = js('chat-id.js'); eq('chat-id: личный чат и группа', [p.status, /TELEGRAM_CHAT_ID=55\b/.test(p.stdout), /TELEGRAM_CHAT_ID=-77\b/.test(p.stdout), clean(p)], [0, true, true, true]);
    await set({ conversions: [row(1, 'lead')] }); p = js('diag.js'); eq('diag: читает всё и не показывает ключи', [p.status, /YouTarget.*101.*200/.test(p.stdout), /lead.*5:abc.*101/.test(p.stdout), /рекомендованная ставка 6.82, минимальная 0.5/.test(p.stdout), clean(p)], [0, true, true, true, true]); console.log(p.stdout.replace(/^/gm, '    '));
    p = js('diag.js', { YOUTARGET_API_TOKEN: 'wrong' }); eq('diag: неверный токен виден', /401/.test(p.stdout), true);
    p = js('preflight.js', { YOUTARGET_API_TOKEN: 'wrong' }); eq('preflight: 401 с подсказкой', [p.status, /API-токены/.test(p.stdout)], [1, true]);
    await set({ tgDown: true }); p = pf(); eq('preflight: нет связи с Telegram, запуск не блокируется', [p.status, /Telegram/.test(p.stdout)], [0, true]);
    await set({ tgDown: false, badChat: true }); p = pf(); eq('preflight: неверный чат блокирует', [p.status, /chat not found/.test(p.stdout)], [1, true]); await set({ badChat: false, conversions: [] });
    const w = path.join(dir, 'n8n/workflows'); fs.mkdirSync(w, { recursive: true }); fs.cpSync(path.join(root, 'n8n/credentials'), path.join(dir, 'n8n/credentials'), { recursive: true });
    for (const f of fs.readdirSync(path.join(root, 'n8n/workflows'))) fs.writeFileSync(path.join(w, f), fs.readFileSync(path.join(root, 'n8n/workflows', f), 'utf8').replace(/("expression": ")[^"]+"/g, '$1* * * * *"'));
    const imp = spawnSync('sh', [path.join(root, 'scripts/n8n-import.sh')], { env: { ...env, PROJECT_ROOT: dir, N8N_BIN: N8N }, encoding: 'utf8', timeout: 240000 }); eq('n8n-import.sh', imp.status, 0); if (imp.status) console.log(imp.stdout.slice(-800), imp.stderr.slice(-1500));
    await set({ fail: { 'conversions/log': 9999 } });
    srv = spawn(N8N, ['start'], { env, stdio: ['ignore', fs.openSync(path.join(dir, 'log'), 'w'), 'ignore'], detached: true });
    let st, t = Date.now(), sent = ''; do { await new Promise(r => setTimeout(r, 5000)); st = await get(); sent = st.sent.join('|'); } while (Date.now() - t < 280000 && !(st.beats && /Сбой «10 Сбор: Keitaro»/.test(sent)));
    eq('расписание работает: пульс приходит сам', st.beats >= 1, true); eq('сбой воркфлоу дошёл в чат', /Сбой «10 Сбор: Keitaro»/.test(sent), true); eq('YouTarget при этом собирается', sql(`SELECT spend_loaded_at IS NOT NULL FROM opt.campaign_cfg WHERE campaign_id='101'`), 't');
    if (bad) console.log(fs.readFileSync(path.join(dir, 'log'), 'utf8').slice(-3000)); const ctl = (...a) => spawnSync('sh', [path.join(root, 'scripts/ctl.sh'), ...a], { env: { ...env, OPT_PSQL: 'psql -d optimizer' }, encoding: 'utf8' }); eq('пульт: status', [ctl('status').status, /101/.test(ctl('status').stdout)], [0, true]); ctl('off'); eq('пульт: рубильник', sql(`SELECT override_mode FROM opt.campaign_cfg WHERE campaign_id='101'`), 'off'); ctl('env'); eq('пульт: все команды', ['runs', 'rollback 1', 'holdout', 'zones 101', 'resume 101', 'unlock 101 5:abc', 'zones 101'].map(c => ctl(...c.split(' ')).status), [0, 0, 0, 0, 0, 0, 0]);
    console.log('пример сообщения:', st.sent.find(x => /Сбой/.test(x)));
  } catch (e) { bad++; console.log('ОШИБКА', e.stack); } finally {
    try { process.kill(-srv.pid, 'SIGKILL'); } catch {} mock.kill(); try { drop(); fs.rmSync(dir, { recursive: true, force: true }); } catch {}
    console.log(bad ? `ТЕСТ СЕРВЕРА: ошибок ${bad}, прошло ${ok}` : `ТЕСТ СЕРВЕРА: все проверки прошли (${ok})`); process.exit(bad ? 1 : 0);
  }
})();

'use strict';
// Оплата за клик (CPC): проверки preflight без сети (scripts/cpc.js и сам preflight с подставным fetch),
// узел минимальной ставки сборщика ReachEffect (25), запись ставок площадок Kadam (47), передача ставок в opt.sync_config
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { spawnSync } = require('node:child_process');
const { pathToFileURL } = require('node:url');
const cpc = require('../../scripts/cpc');

const ROOT = path.join(__dirname, '../..');
const workflow = name => require(`../../n8n/workflows/${name}`);
const node = (wf, id) => {
  const n = wf.nodes.find(x => x.id === id);
  assert.ok(n, `узел ${id} есть в воркфлоу`);
  return n;
};

// Код узла Code с подставными $input, $env, $('узел'), this.helpers.httpRequest и часами (как в workflow-code.test.js)
const START = 1700000000000;
async function run(jsCode, { items, env = {}, nodes = {}, http = [], clock = null }) {
  const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
  const fn = new AsyncFunction('$input', '$env', '$', 'setTimeout', jsCode);
  const waits = [];
  const calls = [];
  const realNow = Date.now;
  if (clock) { clock.t = START; Date.now = () => clock.t; }
  const client = {
    helpers: {
      httpRequest: async opts => {
        calls.push(opts);
        let next = http.shift();
        if (next && typeof next === 'object' && 'resp' in next && 'ms' in next) { clock.t += next.ms; next = next.resp; }
        else if (clock) clock.t += clock.httpMs || 0;
        if (next === undefined) throw new Error('лишний запрос: ' + opts.url);
        if (next instanceof Error) throw next;
        return next;
      },
    },
  };
  let out;
  try {
    out = await fn.call(
      client,
      { all: () => items, first: () => items[0] },
      env,
      name => {
        const known = nodes[name] || items;
        return { all: () => known, first: () => known[0], item: { json: items[0].json } };
      },
      (f, ms) => {
        waits.push(ms);
        if (clock) clock.t += ms;
        return setTimeout(f, 0);
      }
    );
  } finally { Date.now = realNow; }
  return { out, calls, waits, elapsed: clock ? clock.t - START : 0 };
}
const ok = body => ({ statusCode: 200, body });

// ===== scripts/cpc.js: модель оплаты и переменные ставки =====
test('модель оплаты читается из карточки сети: ReachEffect selling_type, Kadam cpType', () => {
  assert.equal(cpc.payModel('reacheffect', { selling_type: 0 }), 'CPC');
  assert.equal(cpc.payModel('reacheffect', { selling_type: '1' }), 'CPM');
  for (const t of [2, 3, '7', undefined, null]) assert.equal(cpc.payModel('reacheffect', { selling_type: t }), 'CPA', String(t));
  assert.equal(cpc.payModel('kadam', { cpType: 0 }), 'CPC');
  assert.equal(cpc.payModel('kadam', { cpType: '2' }), 'CPM');
  for (const t of [4, 1, undefined]) assert.equal(cpc.payModel('kadam', { cpType: t }), 'CPA', String(t));
});

test('ставка и потолок берутся из переменных своей модели оплаты', () => {
  const env = { REACHEFFECT_BASE_CPC: '0.1', REACHEFFECT_MAX_CPC: '0.3', REACHEFFECT_BASE_CPM: '0.2', REACHEFFECT_MAX_CPM: '0.55' };
  assert.deepEqual(cpc.bidSettings(env, 'reacheffect', 'CPC'), { base: 0.1, baseName: 'REACHEFFECT_BASE_CPC', cap: 0.3, capName: 'REACHEFFECT_MAX_CPC' });
  assert.deepEqual(cpc.bidSettings(env, 'reacheffect', 'CPM'), { base: 0.2, baseName: 'REACHEFFECT_BASE_CPM', cap: 0.55, capName: 'REACHEFFECT_MAX_CPM' });
  // пустая ставка CPC откатывается к ставке CPM; пустой потолок CPC — потолка нет (из CPM не подставляется: другие единицы)
  const noCpc = cpc.bidSettings({ ...env, REACHEFFECT_BASE_CPC: ' ', REACHEFFECT_MAX_CPC: '' }, 'reacheffect', 'CPC');
  assert.deepEqual([noCpc.base, noCpc.baseName, noCpc.cap, noCpc.capName], [0.2, 'REACHEFFECT_BASE_CPM', undefined, 'REACHEFFECT_MAX_CPC']);
  const common = cpc.bidSettings({ BASE_CPM: '1.5' }, 'reacheffect', 'CPC');
  assert.deepEqual([common.base, common.baseName, common.cap], [1.5, 'BASE_CPM', undefined]);
  const kd = cpc.bidSettings({ KADAM_BASE_CPC: '0.0015', KADAM_MAX_CPC: '0.002' }, 'kadam', 'CPC');
  assert.deepEqual([kd.base, kd.baseName, kd.cap, kd.capName], [0.0015, 'KADAM_BASE_CPC', 0.002, 'KADAM_MAX_CPC']);
  const kdCpm = cpc.bidSettings({ KADAM_BASE_CPM: '0.05', KADAM_MAX_CPM: '0.2' }, 'kadam', 'CPM');
  assert.deepEqual([kdCpm.base, kdCpm.baseName, kdCpm.cap, kdCpm.capName], [0.05, 'KADAM_BASE_CPM', 0.2, 'KADAM_MAX_CPM']);
});

test('CPC в preflight не ошибка: ставка сверяется с BASE_CPC, потолок MAX_CPC — с нынешней ставкой', () => {
  const s = cpc.bidSettings({ REACHEFFECT_BASE_CPC: '0.1', REACHEFFECT_MAX_CPC: '0.3' }, 'reacheffect', 'CPC');
  const ctx = { id: 're458760', settings: s, mode: 'auto', daily: 50, label: 'ставку за клик' };
  // кампания 458760: ставка $0.10 за клик, бюджет $50 в день
  assert.deepEqual(cpc.bidChecks({ ...ctx, bid: 0.1 }), [['ок', 'ставку за клик веду сам до 0.3, дневной лимит 50']]);
  assert.deepEqual(cpc.bidChecks({ ...ctx, bid: 0.25, mode: 'shadow', daily: 0 }), [['ок', 'ставку за клик меняю только в режиме auto, сейчас shadow: решение будет только в отчёте']]);
  assert.deepEqual(cpc.bidChecks({ ...ctx, bid: 0.35 }), [['НЕТ', 'кампания re458760: REACHEFFECT_MAX_CPC=0.3 ниже нынешней ставки 0.35. Поднимите потолок или оставьте его пустым']]);
  assert.deepEqual(cpc.bidChecks({ ...ctx, bid: 0.1, daily: 0 }), [['!', 'кампания re458760: REACHEFFECT_MAX_CPC задан, но дневного лимита в кабинете нет. Без него ставку за клик вверх не двигаю']]);
  const noCap = cpc.bidChecks({ ...ctx, settings: { ...s, cap: undefined }, bid: 0.1 });
  assert.deepEqual(noCap, [['!', 'кампания re458760: REACHEFFECT_MAX_CPC не задан. Без потолка ставку за клик не меняю']]);
  // ставка не похожа на BASE_CPC: в .env другая единица или ставка другой кампании
  const other = cpc.bidChecks({ ...ctx, bid: 0.01 });
  assert.deepEqual(other, [['НЕТ', 'кампания re458760: ставка 0.01 не похожа на REACHEFFECT_BASE_CPC=0.1. Впишите в .env ставку в долларах за клик'], ['ок', 'ставку за клик веду сам до 0.3, дневной лимит 50']]);
  // минимум сети: ниже ставки — справка, выше ставки — предупреждение, непрочитан — ничего
  assert.deepEqual(cpc.bidChecks({ ...ctx, bid: 0.1, min: 0.001 }), [['ок', 'ставку за клик веду сам до 0.3, дневной лимит 50'], ['ок', 'кампания re458760: минимальная ставка сети 0.001']]);
  assert.deepEqual(cpc.bidChecks({ ...ctx, bid: 0.1, min: 0.2 }).at(-1), ['!', 'кампания re458760: минимальная ставка сети 0.2 выше нынешней ставки 0.1']);
  assert.equal(cpc.bidChecks({ ...ctx, bid: 0.1, min: NaN }).length, 1);
  assert.equal(cpc.bidChecks({ ...ctx, bid: 0.1 }).length, 1);
  const kd = cpc.bidChecks({ ...ctx, bid: 0.0015, settings: cpc.bidSettings({ KADAM_BASE_CPC: '0.0015', KADAM_MAX_CPC: '0.002' }, 'kadam', 'CPC'), label: 'ставки площадок' });
  assert.deepEqual(kd, [['ок', 'ставки площадок веду сам до 0.002, дневной лимит 50']]);
});

// ===== preflight с подставной сетью: до оплаты за клик кампания 458760 была ошибкой «оплата не по CPM» =====
const preflight = (stub, env) => {
  const clean = { ...process.env };
  // настройки сетей берутся только из env теста, а не из оболочки
  for (const k of Object.keys(clean)) if (/^(YOUTARGET_|REACHEFFECT_|TRAFFICSTARS_|KADAM_|REMOBY_|BINOM_|KEITARO_|TELEGRAM_|CAMPAIGN_|TRACKER$|TARGET_|MAX_CAC$|MAX_CPM$|BASE_CPM$|OPTIMIZER_MODE$|HOLDOUT_PERCENT$|HEARTBEAT_URL$|TS_FLAGS_SUMMARY$)/i.test(k)) delete clean[k];
  const r = spawnSync(process.execPath, ['--import', pathToFileURL(path.join(__dirname, 'preflight-fetch-stub.mjs')).href, path.join(ROOT, 'scripts', 'preflight.js')],
    { env: { ...clean, ...env, PREFLIGHT_STUB: JSON.stringify(stub) }, encoding: 'utf8' });
  return { code: r.status, text: r.stdout + r.stderr };
};
const noLines = text => text.split('\n').filter(l => l.startsWith('НЕТ')).map(l => l.replace(/^НЕТ\s+/, 'НЕТ ').trim());
const keitaro = { 'https://k.test/admin_api/v1/report/build': { body: { rows: [] } }, 'https://k.test/admin_api/v1/conversions/log': { body: { rows: [] } } };
const cpcCard = { selling_type: 0, ad_type: 11, is_paused: false, use_daily_budget: true, daily_budget: 50 };
const reNet = card => ({
  'https://re.test/api/v1/account': { body: { api_key: { scopes: ['*'] } } },
  'https://re.test/api/v1/filters?type=subid_excl': { body: { offered_types: ['subid_excl'], data: [] } },
  ...keitaro,
  'https://re.test/api/v1/campaigns/ron/458760/ads': { body: { data: [{ isactive: true, bid_amount: 0.1 }] } },
  'https://re.test/api/v1/campaigns/ron/458760/min-bid': { body: { campaigns: '0.001000' } },
  'https://re.test/api/v1/campaigns/ron/458760': { body: card },
});
const reEnv = extra => ({ REACHEFFECT_CAMPAIGN_IDS: 're458760', REACHEFFECT_API_KEY: 'k', REACHEFFECT_API_URL: 'https://re.test/api/v1', KEITARO_URL: 'https://k.test', KEITARO_API_KEY: 'k', OPTIMIZER_MODE: 'shadow', REACHEFFECT_BASE_CPC: '0.10', REACHEFFECT_MAX_CPC: '0.3', ...extra });

test('preflight: кампания ReachEffect с оплатой за клик — не ошибка', () => {
  const r = preflight(reNet(cpcCard), reEnv());
  assert.equal(r.code, 0, r.text);
  assert.match(r.text, /ReachEffect: кампания 458760, оплата CPC, ставка 0\.1, включена/);
  assert.match(r.text, /кампания 458760: минимальная ставка сети 0\.001/);
  assert.match(r.text, /ставку за клик меняю только в режиме auto, сейчас shadow: решение будет только в отчёте/);
  assert.deepEqual(noLines(r.text), []);
});

test('preflight: в auto ставка за клик ведётся до MAX_CPC; потолок ниже ставки мешает запуску; без потолка — предупреждение', () => {
  const auto = preflight(reNet(cpcCard), reEnv({ OPTIMIZER_MODE: 'auto' }));
  assert.equal(auto.code, 0, auto.text);
  assert.match(auto.text, /ставку за клик веду сам до 0\.3, дневной лимит 50/);
  const low = preflight(reNet(cpcCard), reEnv({ REACHEFFECT_MAX_CPC: '0.05' }));
  assert.equal(low.code, 1, low.text);
  assert.deepEqual(noLines(low.text), ['НЕТ кампания 458760: REACHEFFECT_MAX_CPC=0.05 ниже нынешней ставки 0.1. Поднимите потолок или оставьте его пустым']);
  const noCap = preflight(reNet(cpcCard), reEnv({ REACHEFFECT_MAX_CPC: '' }));
  assert.equal(noCap.code, 0, noCap.text);
  assert.match(noCap.text, /REACHEFFECT_MAX_CPC не задан\. Без потолка ставку за клик не меняю/);
  // ставка в кабинете не похожа на REACHEFFECT_BASE_CPC: в .env, вероятно, стоит ставка за показы
  const other = preflight(reNet(cpcCard), reEnv({ REACHEFFECT_BASE_CPC: '0.0001' }));
  assert.equal(other.code, 1, other.text);
  assert.deepEqual(noLines(other.text), ['НЕТ кампания 458760: ставка 0.1 не похожа на REACHEFFECT_BASE_CPC=0.0001. Впишите в .env ставку в долларах за клик']);
});

test('preflight: CPM-кампания ReachEffect проверяется как раньше — по REACHEFFECT_BASE_CPM и REACHEFFECT_MAX_CPM', () => {
  const r = preflight(reNet({ ...cpcCard, selling_type: 1 }), reEnv({ REACHEFFECT_BASE_CPM: '0.2', REACHEFFECT_MAX_CPM: '0.55' }));
  assert.equal(r.code, 0, r.text);
  assert.match(r.text, /ReachEffect: кампания 458760, оплата CPM, ставка 0\.1, включена/);
  assert.match(r.text, /ставку поднимаю сам до 0\.55, дневной бюджет 50/);
  assert.doesNotMatch(r.text, /за клик/);
});

test('preflight: ставка меняется самой сетью и непрочитанный минимум — предупреждения, оплата за действие — ошибка', () => {
  const dyn = preflight(reNet({ ...cpcCard, use_dynamic_costs: true }), reEnv());
  assert.equal(dyn.code, 0, dyn.text);
  assert.match(dyn.text, /кампания 458760: ставку меняет сама сеть \(автоподъём, умная ставка или правила ставок\)\. Выключите в кабинете, иначе ставку за клик не меняю/);
  const cpa = preflight(reNet({ ...cpcCard, selling_type: 2 }), reEnv());
  assert.equal(cpa.code, 1, cpa.text);
  assert.deepEqual(noLines(cpa.text), ['НЕТ кампания 458760: оплата не по CPM и не по CPC (тип 2). SmartCPA и другие модели сами меняют ставку, поставьте CPM или CPC']);
  const noMin = preflight({ ...reNet(cpcCard), 'https://re.test/api/v1/campaigns/ron/458760/min-bid': { status: 500, body: { error: 'x' } } }, reEnv());
  assert.equal(noMin.code, 0, noMin.text);
  assert.match(noMin.text, /кампания 458760: минимальная ставка сети не прочитана \(ответ 500\)\. Ставку считаю без неё/);
});

test('preflight: кампания Kadam с оплатой за клик сверяется с KADAM_BASE_CPC и KADAM_MAX_CPC', () => {
  const net = {
    'https://kd.test/api/v1/me': { body: { data: { id: 7, balance: 0, currency: 'USD', timezone: 0 } } },
    'https://kd.test/api/v1/campaigns/985197': { body: { data: { name: 'Video', cpType: 0, bids: [{ bid: '0.0015' }], status: 10, dayMoneyLimit: 50, url: 'https://land.test/x' } } },
    ...keitaro,
  };
  const env = { KADAM_CAMPAIGN_IDS: 'kd985197', KADAM_API_KEY: 'k', KADAM_API_URL: 'https://kd.test/api/v1', KEITARO_URL: 'https://k.test', KEITARO_API_KEY: 'k', OPTIMIZER_MODE: 'auto', KADAM_BASE_CPC: '0.0015', KADAM_MAX_CPC: '0.002' };
  const r = preflight(net, env);
  assert.equal(r.code, 0, r.text);
  assert.match(r.text, /Kadam: ключ задан, кампаний 1 \(985197\), отключение зон — только запись, ставки площадок при оплате за клик — в режиме auto/);
  assert.match(r.text, /Kadam: кампания 985197 «Video», оплата CPC, ставка 0\.0015, статус активна, дневной лимит 50/);
  assert.match(r.text, /ставки площадок веду сам до 0\.002, дневной лимит 50/);
  const shadow = preflight(net, { ...env, OPTIMIZER_MODE: 'shadow' });
  assert.equal(shadow.code, 0, shadow.text);
  assert.match(shadow.text, /ставки площадок меняю только в режиме auto, сейчас shadow: решение будет только в отчёте/);
  const min = preflight(net, { ...env, KADAM_MIN_CPC: '0.002' });
  assert.equal(min.code, 0, min.text);
  assert.match(min.text, /кампания 985197: минимальная ставка сети 0\.002 выше нынешней ставки 0\.0015/);
  const low = preflight(net, { ...env, KADAM_MAX_CPC: '0.001' });
  assert.equal(low.code, 1, low.text);
  assert.deepEqual(noLines(low.text), ['НЕТ кампания 985197: KADAM_MAX_CPC=0.001 ниже нынешней ставки 0.0015. Поднимите потолок или оставьте его пустым']);
});

// ===== 25: сборщик ReachEffect читает минимальную ставку =====
const minBid = () => node(workflow('25-collect-reacheffect.json'), 're-min-bid').parameters.jsCode;
const ads = [{ json: { ok: true } }, { json: { ok: false } }, { json: { ok: true } }];
const list = [{ json: { campaign_id: 're458760', net_id: '458760' } }, { json: { campaign_id: 're1', net_id: '1' } }, { json: { campaign_id: 're2', net_id: '2' } }];
const reKey = { env: { REACHEFFECT_API_KEY: 'k', REACHEFFECT_API_URL: 'https://re.test/api/v1/' }, nodes: { 'Кампании': list } };

test('25: минимальная ставка читается на каждую кампанию, по одному разу', async () => {
  const r = await run(minBid(), { ...reKey, items: ads, http: [ok({ campaigns: '0.001000' }), { statusCode: 404, body: { error: 'no' } }, ok({ campaigns: '0.002000' })] });
  assert.deepEqual(r.out.map(x => x.json), [
    { ok: true, body: { campaigns: '0.001000' }, error: null },
    { ok: false, body: {}, error: 'HTTP 404' },
    { ok: true, body: { campaigns: '0.002000' }, error: null }]);
  assert.deepEqual(r.calls.map(c => [c.method, c.url, c.headers.Authorization]), [
    ['GET', 'https://re.test/api/v1/campaigns/ron/458760/min-bid', 'Bearer k'],
    ['GET', 'https://re.test/api/v1/campaigns/ron/1/min-bid', 'Bearer k'],
    ['GET', 'https://re.test/api/v1/campaigns/ron/2/min-bid', 'Bearer k']]);
  assert.ok(r.waits.length === r.calls.length && r.waits.every(w => w === 1100), 'пауза 1,1 с перед каждым запросом');
});

test('25: 429 и 5xx повторяются до трёх раз, 4xx — сразу; непрочитанный минимум не ошибка узла', async () => {
  const one = { ...reKey, items: ads.slice(0, 1) };
  const limited = await run(minBid(), { ...one, http: [{ statusCode: 429, body: '' }, { statusCode: 503, body: '' }, ok({ campaigns: '0.001000' })] });
  assert.equal(limited.calls.length, 3);
  assert.deepEqual(limited.out[0].json, { ok: true, body: { campaigns: '0.001000' }, error: null });
  const gone = await run(minBid(), { ...one, http: [{ statusCode: 404, body: { error: 'no' } }] });
  assert.equal(gone.calls.length, 1);
  assert.deepEqual(gone.out[0].json, { ok: false, body: {}, error: 'HTTP 404' });
  const dead = await run(minBid(), { ...one, http: [new Error('ECONNRESET'), new Error('ECONNRESET'), new Error('ECONNRESET')] });
  assert.equal(dead.calls.length, 3);
  assert.deepEqual([dead.out[0].json.ok, dead.out[0].json.error], [false, 'ECONNRESET']);
  const notJson = await run(minBid(), { ...one, http: [ok('<html>login</html>')] });
  assert.deepEqual(notJson.out[0].json, { ok: false, body: {}, error: 'ответ не JSON' });
  const broken = await run(minBid(), { ...one, http: [{ statusCode: 503, body: '' }, { statusCode: 503, body: '' }, { statusCode: 503, body: '' }] });
  assert.equal(broken.calls.length, 3);
  assert.equal(broken.out[0].json.error, 'HTTP 503');
});

test('25: «Загрузка завершена» передаёт минимум в SQL и предупреждает раз в сутки, когда он не прочитан', () => {
  const wf = workflow('25-collect-reacheffect.json'), fin = node(wf, '2f3b2823-0000-4000-8000-000000000013');
  const expr = fin.parameters.options.queryReplacement;
  assert.match(expr, /^=\{\{ (.*) \}\}$/);
  const val = new Function('$json', '$', `return ${expr.slice(4, -3)};`);
  const stubs = min => name => ({ item: { json: name === 'Кампании' ? { campaign_id: 're458760' } : name === 'Карточка кампании' ? cpcCard : name === 'Объявления и ставки' ? { ok: true } : min } });
  assert.deepEqual(val({}, stubs({ ok: true, body: { campaigns: '0.001000' }, error: null })), ['re458760', JSON.stringify(cpcCard), '{"ok":true}', true, '{"campaigns":"0.001000"}', '']);
  assert.deepEqual(val({}, stubs({ ok: false, body: {}, error: 'HTTP 404' })), ['re458760', JSON.stringify(cpcCard), '{"ok":true}', false, '{}', 'HTTP 404']);
  assert.match(fin.parameters.query, /opt\.load_re_min_bid\(\$1, CASE WHEN \$4::boolean THEN \$5::jsonb ELSE '\{\}' END\)/);
  assert.match(fin.parameters.query, /CASE WHEN \$4::boolean THEN NULL ELSE opt\.notify\('warn','rebmin:'\|\|\$1\|\|':'\|\|current_date,/);
  assert.match(fin.parameters.query, /не отдал минимальную ставку/);
  assert.match(fin.parameters.query, /opt\.mark_spend_loaded\(\$1\)/);
  const next = from => (wf.connections[from].main[0] || []).map(c => c.node);
  assert.deepEqual(next('Объявления и ставки'), ['Минимальная ставка']);
  assert.deepEqual(next('Минимальная ставка'), ['Загрузка завершена']);
  assert.equal(node(wf, 're-min-bid').type, 'n8n-nodes-base.code');
});

// ===== 47: запись ставок площадок Kadam укладывается в лимит времени узла =====
const kdWrite = () => node(workflow('47-apply-kadam.json'), 'kda-write').parameters.jsCode;
const kdDecisions = n => Array.from({ length: n }, (_, i) => ({ json: { decision_id: 100 + i, campaign_id: 'kd985197', net_id: '985197', zone_id: String(500 + i), bid: '0.0018', day_from: '2026-11-29', day_to: '2026-12-29' } }));
const kdKey = { env: { KADAM_API_KEY: 'k', KADAM_API_URL: 'https://kd.test/api/v1' } };
const kdVerify = { success: true, data: { rows: [{ macrosId: '500', hasBid: true, bid: '0.0018' }] } };

test('47: ставка площадки пишется PUT /stats/sites/bids и проверяется чтением по московским суткам', async () => {
  const put = { success: true, data: { updatedCount: 1 } };
  const r = await run(kdWrite(), { ...kdKey, items: kdDecisions(2), http: [ok(put), ok(kdVerify), { statusCode: 400, body: { msg: ['bad bid'] } }] });
  assert.deepEqual(r.calls.map(c => [c.method, c.url, c.headers.Authorization]), [
    ['PUT', 'https://kd.test/api/v1/stats/sites/bids', 'Bearer k'],
    ['POST', 'https://kd.test/api/v1/stats/sites', 'Bearer k'],
    ['PUT', 'https://kd.test/api/v1/stats/sites/bids', 'Bearer k']]);
  assert.deepEqual(r.calls[0].body, { campaignIds: [985197], bids: [{ zones: [500], bid: '0.0018' }] });
  assert.deepEqual(r.calls[1].body, { page: 1, perPage: 500, filters: { campaignIds: [985197], dateFrom: '2026-11-29', dateTo: '2026-12-29', timezone: 3, view: 'bids' } });
  assert.deepEqual(r.out.map(x => x.json), [
    { decision_id: 100, code: 200, reply: put, verify: kdVerify },
    { decision_id: 101, code: 400, reply: { msg: ['bad bid'] }, verify: { verify_status: null } }]);
  assert.ok(r.waits.length === 3 && r.waits.every(w => w === 300), 'пауза 300 мс перед каждым запросом');
  // непринятая сетью запись не проверяется чтением; сетевая ошибка — решение вернётся в очередь
  const dead = await run(kdWrite(), { ...kdKey, items: kdDecisions(1), http: [new Error('ECONNRESET')] });
  assert.deepEqual([dead.calls.length, dead.out[0].json], [1, { decision_id: 100, code: null, reply: { msg: 'ECONNRESET' }, verify: { verify_status: null } }]);
  // в сети только запись ставки и чтение: отключений площадок здесь нет
  assert.deepEqual([...kdWrite().matchAll(/call\.call\(this, '(PUT|POST|PATCH|DELETE|GET)'/g)].map(m => m[1]).sort(), ['POST', 'PUT']);
});

test('47: сутки окна приходят текстом; объект Date берётся по полям контейнера, а не по UTC', async () => {
  const items = [{ json: { ...kdDecisions(1)[0].json, day_from: new Date(2026, 11, 29), day_to: new Date(2026, 11, 30) } }];
  const r = await run(kdWrite(), { ...kdKey, items, http: [ok({ success: true }), ok({ data: { rows: [] } })] });
  assert.deepEqual([r.calls[1].body.filters.dateFrom, r.calls[1].body.filters.dateTo], ['2026-12-29', '2026-12-30']);
});

test('47: медленная сеть — узел останавливается раньше 300 секунд, остаток ждёт следующего запуска', async () => {
  // по 40,6 секунды на решение (пауза 300 мс и два запроса по 20 секунд): пятое начинается на 162,4 секунде, на шестое времени нет
  const r = await run(kdWrite(), { ...kdKey, items: kdDecisions(40), http: Array.from({ length: 80 }, () => ok({ success: true })), clock: { httpMs: 20000 } });
  assert.equal(r.calls.length, 10);
  assert.deepEqual(r.out.map(x => x.json.decision_id), [100, 101, 102, 103, 104]);
  assert.ok(r.elapsed === 203000, 'прошло ' + r.elapsed + ' мс');
});

test('47: ожидание после 429 не выходит за конец времени узла', async () => {
  const slow = ms => ({ ms, resp: { statusCode: 429, headers: { 'retry-after': '60' }, body: { msg: 'slow down' } } });
  // до конца времени узла больше минуты: узел ждёт Retry-After и повторяет
  const a = await run(kdWrite(), { ...kdKey, items: kdDecisions(1), http: [slow(150000), ok({ success: true }), ok({ data: { rows: [] } })], clock: { httpMs: 0 } });
  assert.equal(a.out[0].json.code, 200);
  assert.ok(a.elapsed === 210900, 'прошло ' + a.elapsed + ' мс');
  // до конца меньше минуты: ожидания и повтора нет, 429 уходит в kd_finish, решение вернётся в очередь
  const b = await run(kdWrite(), { ...kdKey, items: kdDecisions(1), http: [slow(175000)], clock: { httpMs: 0 } });
  assert.deepEqual(b.out[0].json, { decision_id: 100, code: 429, reply: { msg: 'slow down' }, verify: { verify_status: null } });
  assert.equal(b.calls.length, 1);
  assert.ok(b.elapsed === 175300, 'прошло ' + b.elapsed + ' мс');
});

test('47: очередь → запись → контрольное чтение → фиксация, как в 46; решения выдаёт только opt.kd_claim', () => {
  const wf = workflow('47-apply-kadam.json');
  const next = from => (wf.connections[from].main || []).map(b => b.map(c => c.node));
  assert.deepEqual(next('Каждые 10 минут'), [['Ключ задан']]);
  assert.deepEqual(next('Запустить сейчас'), [['Ключ задан']]);
  assert.deepEqual(next('Ключ задан'), [['Взять из очереди'], []]);
  assert.deepEqual(next('Взять из очереди'), [['Есть что применять']]);
  assert.deepEqual(next('Есть что применять'), [['Записать ставку в Kadam и проверить'], []]);
  assert.deepEqual(next('Записать ставку в Kadam и проверить'), [['Зафиксировать результат']]);
  assert.equal(node(wf, 'kda-claim').parameters.query, 'SELECT decision_id, campaign_id, net_id, zone_id, bid, day_from, day_to FROM opt.kd_claim(40)');
  const fin = node(wf, 'kda-finish').parameters;
  assert.equal(fin.query, 'SELECT opt.kd_finish($1::bigint, $2::int, $3::jsonb, $4::jsonb) AS result');
  assert.equal(fin.options.queryReplacement, '={{ [$json.decision_id, $json.code, JSON.stringify($json.reply ?? {}), JSON.stringify($json.verify ?? {})] }}');
  assert.equal(node(wf, 'kda-key').parameters.conditions.conditions[0].leftValue, "={{ ($env.KADAM_API_KEY || '').trim() }}");
  // в shadow очередь пуста — это проверено в SQL (tests/sql/24_cpc_bidding.psql, «в shadow ничего не выдаётся»)
});

test('все вызовы opt.sync_config передают ставки CPC обеих сетей; compose и .env.example их знают', () => {
  const dir = path.join(ROOT, 'n8n', 'workflows');
  const callers = fs.readdirSync(dir).filter(f => f.endsWith('.json') && fs.readFileSync(path.join(dir, f), 'utf8').includes('opt.sync_config'));
  assert.equal(callers.length, 7, callers.join(', '));
  for (const f of callers) assert.match(JSON.stringify(workflow(f)), /re_base_cpc: \$env\.REACHEFFECT_BASE_CPC, re_max_cpc: \$env\.REACHEFFECT_MAX_CPC, kd_base_cpc: \$env\.KADAM_BASE_CPC, kd_max_cpc: \$env\.KADAM_MAX_CPC, kd_min_cpc: \$env\.KADAM_MIN_CPC,/, f);
  const vars = ['REACHEFFECT_BASE_CPC', 'REACHEFFECT_MAX_CPC', 'KADAM_BASE_CPC', 'KADAM_MAX_CPC', 'KADAM_MIN_CPC'];
  const compose = fs.readFileSync(path.join(ROOT, 'docker-compose.yml'), 'utf8');
  for (const v of vars) assert.ok(compose.includes(`    ${v}: \${${v}:-}`), 'docker-compose: ' + v);
  const example = fs.readFileSync(path.join(ROOT, '.env.example'), 'utf8');
  for (const v of vars) assert.ok(example.includes(`\n${v}=\n`), '.env.example: ' + v);
  assert.match(example, /OPTIMIZER_MODE=shadow/);
});

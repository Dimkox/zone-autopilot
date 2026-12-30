'use strict';
// Код узлов Code из файлов воркфлоу выполняется здесь с подставными $input, $env, $('узел') и this.helpers.httpRequest.
// Так проверяется тот код, который работает в n8n, а не его копия в scripts/
const test = require('node:test');
const assert = require('node:assert/strict');

const workflow = name => require(`../../n8n/workflows/${name}`);
const node = (wf, id) => {
  const n = wf.nodes.find(x => x.id === id);
  assert.ok(n, `узел ${id} есть в воркфлоу`);
  return n;
};

// Запускает jsCode узла. http — последовательность ответов: значение, {status, body} или Error.
// clock — поддельные часы для проверки лимита времени узла: каждый сетевой запрос длится clock.httpMs, паузы тоже идут вперёд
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
      (fn2, ms) => {
        waits.push(ms);
        if (clock) clock.t += ms;
        return setTimeout(fn2, 0);
      }
    );
  } finally { Date.now = realNow; }
  return { out, calls, waits, elapsed: clock ? clock.t - START : 0 };
}
const ok = body => ({ statusCode: 200, body });
const camps = [{ json: { campaign_id: 'kd985197', net_id: '985197' } }, { json: { campaign_id: 'kd777', net_id: '777' } }];

// ===== Kadam: карточка кампании =====
test('Kadam: карточка читается, на кампанию один элемент', async () => {
  const code = node(workflow('27-collect-kadam.json'), 'kd-card').parameters.jsCode;
  const r = await run(code, { items: camps, env: { KADAM_API_KEY: 'k', KADAM_API_URL: 'http://kadam.test/api/v1/' }, http: [ok({ data: { status: 10 } }), ok({ data: { status: 10 } })] });
  assert.deepEqual(r.out.map(x => [x.json.campaign_id, x.json.ok, x.json.why]), [['kd985197', true, ''], ['kd777', true, '']]);
  assert.equal(r.out[0].json.body.data.status, 10);
  assert.deepEqual(r.calls.map(c => c.url), ['http://kadam.test/api/v1/campaigns/985197', 'http://kadam.test/api/v1/campaigns/777']);
  assert.equal(r.calls[0].headers.Authorization, 'Bearer k');
  assert.ok(r.waits.length >= r.calls.length && r.waits.every(w => w >= 300), 'пауза перед каждым запросом');
});

test('Kadam: таймаут на кампании не теряет кампанию, помечает карточку непрочитанной', async () => {
  const code = node(workflow('27-collect-kadam.json'), 'kd-card').parameters.jsCode;
  const e = Object.assign(new Error('The connection was aborted'), { code: 'ECONNABORTED' });
  const r = await run(code, { items: camps, env: { KADAM_API_KEY: 'k' }, http: [e, e, e, ok({ data: { status: 10 } })] });
  assert.deepEqual(r.out.map(x => [x.json.campaign_id, x.json.ok]), [['kd985197', false], ['kd777', true]]);
  assert.equal(r.out[0].json.body, null);
  assert.match(r.out[0].json.why, /connection was aborted/);
  assert.equal(r.calls.length, 4, 'три попытки по первой кампании, одна по второй');
});

test('Kadam: 4xx не повторяем, 429 и 5xx повторяем до трёх раз', async () => {
  const code = node(workflow('27-collect-kadam.json'), 'kd-card').parameters.jsCode;
  const one = [{ json: camps[0].json }];
  const notFound = await run(code, { items: one, env: {}, http: [{ statusCode: 404, body: { error: 'x' } }] });
  assert.equal(notFound.calls.length, 1);
  assert.deepEqual([notFound.out[0].json.ok, notFound.out[0].json.why], [false, 'HTTP 404']);
  const limited = await run(code, { items: one, env: {}, http: [{ statusCode: 429, body: '' }, { statusCode: 429, body: '' }, ok({ id: 1 })] });
  assert.equal(limited.calls.length, 3);
  assert.equal(limited.out[0].json.ok, true);
  const broken = await run(code, { items: one, env: {}, http: [{ statusCode: 503, body: '' }, { statusCode: 503, body: '' }, { statusCode: 503, body: '' }] });
  assert.equal(broken.calls.length, 3);
  assert.equal(broken.out[0].json.why, 'HTTP 503');
});

// ===== Kadam: расход по площадкам =====
const sitesCode = () => node(workflow('27-collect-kadam.json'), 'kd-sites').parameters.jsCode;
const sitesCtx = http => ({ items: [{ json: { campaign_id: 'kd985197', net_id: '985197', day: '2026-12-28' } }], env: { KADAM_API_KEY: 'k' }, nodes: { 'Профиль аккаунта': [{ json: { tz_offset: 3, tz_name: 'Etc/GMT-3' } }] }, http });

test('Kadam: страницы расхода склеиваются, фильтры и пауза на месте', async () => {
  const r = await run(sitesCode(), sitesCtx([ok({ success: true, data: { rows: [{ macrosId: '1' }], isHasNextPage: true } }), ok({ success: true, data: { rows: [{ macrosId: '2' }], isHasNextPage: false } })]));
  assert.deepEqual(r.out[0].json, { campaign_id: 'kd985197', day: '2026-12-28', body: { data: { rows: [{ macrosId: '1' }, { macrosId: '2' }], isHasNextPage: false } } });
  assert.deepEqual(r.calls.map(c => c.body.page), [1, 2]);
  assert.deepEqual(r.calls[0].body.filters, { campaignIds: [985197], dateFrom: '2026-12-28', dateTo: '2026-12-28', timezone: 3 });
  assert.ok(r.waits.length >= r.calls.length && r.waits.every(w => w >= 300), 'пауза перед каждым запросом');
});

test('Kadam: сетевая ошибка повторяется, затем отчёт читается', async () => {
  const r = await run(sitesCode(), sitesCtx([new Error('ECONNRESET'), ok({ success: true, data: { rows: [], isHasNextPage: false } })]));
  assert.equal(r.calls.length, 2);
  assert.equal(r.out[0].json.body.data.rows.length, 0);
});

test('Kadam: ответ без JSON или с ошибкой останавливает загрузку, а не пишет нулевой расход', async () => {
  await assert.rejects(run(sitesCode(), sitesCtx([ok('<html>login</html>')])), /ответ не JSON/);
  await assert.rejects(run(sitesCode(), sitesCtx([{ statusCode: 200, body: '' }])), /ответ не JSON/);
  await assert.rejects(run(sitesCode(), sitesCtx([ok({ success: false, msg: ['bad'] })])), /Kadam stats\/sites 985197 2026-12-28.*bad/);
  await assert.rejects(run(sitesCode(), sitesCtx([{ statusCode: 403, body: { error: 'no' } }])), /HTTP 403/);
  await assert.rejects(run(sitesCode(), sitesCtx([ok({ success: true, data: { rows: 'oops' } })])), /rows не массив/);
});

// ===== лимит времени узла Code: n8n останавливает узел через 300 секунд =====
const five = ['1', '2', '3', '4', '5'].map(n => ({ json: { campaign_id: 'x' + n, net_id: n } }));
const dead = () => Object.assign(new Error('timeout of 20000ms exceeded'), { code: 'ECONNABORTED' });

test('карточка кампании: сеть не отвечает — узел кончается раньше 300 секунд и на каждую кампанию остаётся элемент', async () => {
  for (const [file, id, ctx] of [
    ['27-collect-kadam.json', 'kd-card', { env: { KADAM_API_KEY: 'k' } }],
    ['28-collect-remoby.json', 'rm-card', { env: { REMOBY_API_KEY: 'k' } }],
    ['26-collect-trafficstars.json', 'ts-card-http', { env: {}, nodes: { 'Актуальный токен': [{ json: { access_token: 'at' } }] } }],
  ]) {
    const r = await run(node(workflow(file), id).parameters.jsCode, { items: five, http: Array.from({ length: 15 }, dead), clock: { httpMs: 20000 }, ...ctx });
    assert.equal(r.out.length, 5, file + ': элемент на каждую кампанию');
    assert.ok(r.out.every(x => x.json.ok === false && x.json.body === null), file);
    // три кампании по три попытки, у четвёртой время вышло на второй, пятая не начиналась
    assert.deepEqual([r.out[0].json.why, r.out[3].json.why, r.out[4].json.why].map(w => w.split(':')[0]), ['3 попытки', '2 попытки', 'время узла вышло'], file);
    assert.match(r.out[0].json.why, /3 попытки: timeout of 20000ms exceeded$/);
    assert.equal(r.calls.length, 11, file + ': запросы после конца времени не отправляются');
    assert.ok(r.elapsed >= 230000 && r.elapsed < 270000, file + ': прошло ' + r.elapsed + ' мс');
  }
});

test('карточка кампании: когда сеть отвечает, бюджет времени не мешает', async () => {
  const r = await run(node(workflow('27-collect-kadam.json'), 'kd-card').parameters.jsCode, { items: five, env: { KADAM_API_KEY: 'k' }, http: Array.from({ length: 5 }, () => ok({ data: { status: 10 } })), clock: { httpMs: 400 } });
  assert.ok(r.out.every(x => x.json.ok && x.json.why === ''));
});

const days = n => Array.from({ length: n }, (_, i) => ({ json: { campaign_id: 'kd985197', net_id: '985197', day: '2026-12-' + String(25 + i) } }));
const fine = () => ok({ success: true, data: { rows: [], isHasNextPage: false } });

test('расход Kadam: медленная сеть — узел падает своей ошибкой раньше 300 секунд', async () => {
  // отчёт читается, но по 25 секунд: одиннадцатый день начинается, когда бюджет времени вышел
  const clock = { httpMs: 25000 };
  await assert.rejects(run(sitesCode(), { ...sitesCtx(Array.from({ length: 12 }, fine)), items: days(11), clock }), /Kadam stats\/sites: время узла вышло/);
  assert.ok(clock.t - START >= 250000 && clock.t - START < 270000, 'прошло ' + (clock.t - START) + ' мс');
  // семь дней читаются медленно, на восьмом сеть падает: попытка оборвалась уже после конца времени, третьей нет
  const clock2 = { httpMs: 25000 };
  const r2 = await run(sitesCode(), { ...sitesCtx([...Array.from({ length: 7 }, fine), { ms: 30000, resp: new Error('ECONNRESET') }, { ms: 30000, resp: new Error('ECONNRESET') }]), items: days(8), clock: clock2 }).catch(e => e);
  assert.match(String(r2 && r2.message), /ECONNRESET/);
  assert.equal(clock2.t - START, 238700, 'прошло ' + (clock2.t - START) + ' мс');
});

test('расход Remoby: медленная сеть — узел падает своей ошибкой раньше 300 секунд', async () => {
  const code = node(workflow('28-collect-remoby.json'), 'rm-sites').parameters.jsCode;
  // по 26 секунд на отчёт (и на список traffic unit): девятый день начинается, когда бюджет времени вышел
  const clock = { httpMs: 26000 };
  await assert.rejects(run(code, { items: days(9), env: { REMOBY_API_KEY: 'k' }, http: Array.from({ length: 12 }, () => ok({ rows: [] })), clock }), /Remoby stats: время узла вышло/);
  assert.ok(clock.t - START >= 230000 && clock.t - START < 270000, 'прошло ' + (clock.t - START) + ' мс');
});

// ===== Binom: журнал конверсий =====
// ===== 46: запись в Remoby укладывается в лимит времени узла =====
const rmWrite = () => node(workflow('46-apply-remoby.json'), 'rma-write').parameters.jsCode;
const rmDecisions = n => Array.from({ length: n }, (_, i) => ({ json: { decision_id: 100 + i, campaign_id: 'rm55', net_id: '55', action: 'kill', unit_id: String(i + 1),
  method: 'PATCH', path: '/campaigns/55/traffic_units', body: { items: [{ traffic_unit_id: i + 1, excluded: true }] }, verify_path: '/campaigns/55/traffic_units' } }));
const rmKey = { env: { REMOBY_API_KEY: 'k' } };

test('46: запись в Remoby — на каждое решение запись, затем контрольное чтение', async () => {
  const r = await run(rmWrite(), { ...rmKey, items: rmDecisions(2), http: [ok({ items: [{ ok: true }] }), ok({ items: [{ status: 'excluded' }] }), ok({ items: [{ ok: true }] }), { statusCode: 403, body: { detail: 'no' } }] });
  assert.deepEqual(r.calls.slice(0, 2).map(c => [c.method, c.url, c.headers.Authorization]), [['PATCH', 'https://api.remoby.com/v1/campaigns/55/traffic_units', 'Bearer k'], ['GET', 'https://api.remoby.com/v1/campaigns/55/traffic_units', 'Bearer k']]);
  assert.deepEqual(r.calls[0].body, { items: [{ traffic_unit_id: 1, excluded: true }] });
  assert.deepEqual(r.out.map(x => x.json), [
    { decision_id: 100, code: 200, reply: { items: [{ ok: true }] }, verify: { items: [{ status: 'excluded' }] } },
    { decision_id: 101, code: 200, reply: { items: [{ ok: true }] }, verify: { verify_status: 403 } }]);
  assert.ok(r.waits.length === 4 && r.waits.every(w => w === 250), 'пауза 250 мс перед каждым запросом');
});

test('46: запись в Remoby — медленная сеть: узел останавливается раньше 300 секунд, остаток ждёт следующего запуска', async () => {
  // по 40,5 секунд на решение: пятое начинается в 162 секунды, на шестое времени нет
  const r = await run(rmWrite(), { ...rmKey, items: rmDecisions(40), http: Array.from({ length: 80 }, () => ok({ items: [] })), clock: { httpMs: 20000 } });
  assert.equal(r.calls.length, 10);
  assert.deepEqual(r.out.map(x => x.json.decision_id), [100, 101, 102, 103, 104]);
  assert.ok(r.elapsed === 202500, 'прошло ' + r.elapsed + ' мс');
});

test('46: запись в Remoby — ожидание после 429 не выходит за конец времени узла', async () => {
  const slow = ms => ({ ms, resp: { statusCode: 429, headers: { 'retry-after': '60' }, body: { detail: 'slow down' } } });
  // до конца времени узла больше минуты: узел ждёт Retry-After и повторяет
  const r = await run(rmWrite(), { ...rmKey, items: rmDecisions(1), http: [slow(150000), ok({ items: [{ ok: true }] }), ok({ items: [{ status: 'excluded' }] })], clock: { httpMs: 0 } });
  assert.equal(r.out[0].json.code, 200);
  assert.ok(r.elapsed === 210750, 'прошло ' + r.elapsed + ' мс');
  // до конца времени меньше минуты: ожидания и повтора нет, 429 уходит в rm_finish, решение вернётся в очередь
  const r2 = await run(rmWrite(), { ...rmKey, items: rmDecisions(1), http: [slow(175000)], clock: { httpMs: 0 } });
  assert.deepEqual(r2.out[0].json, { decision_id: 100, code: 429, reply: { detail: 'slow down' }, verify: { verify_status: null } });
  assert.equal(r2.calls.length, 1);
  assert.ok(r2.elapsed === 175250, 'прошло ' + r2.elapsed + ' мс');
});

const binomCode = () => node(workflow('10-collect-binom.json'), 'zaBinom-normc').parameters.jsCode;
const binomEnv = { BINOM_ZONE_TOKEN: 'token_1', BINOM_CAMPAIGN_TOKEN: 'token_2', BINOM_CAMPAIGN_MAP: '1855:86690' };
const binom = async (json, http) => run(binomCode(), { items: [{ json }], env: binomEnv, http });

test('Binom: строки журнала нормализуются как раньше, пустой журнал это пустой список', async () => {
  const rows = [
    { id: 1, click_id: 'c1', status: 'REG', t1: '10:20', campaign_id: 1855, payout: '1.5', click_time: '2026-12-28 10:00:00' },
    { clickid: 'c2', tokens: { token_1: 'zone9' } },
  ];
  const r = await binom(rows);
  assert.deepEqual(r.out[0].json.rows.map(x => [x.conversion_id, x.sub_id, x.status, x.token_1, x.token_2]), [['1', 'c1', 'reg', '10:20', '86690'], ['c2:lead:', 'c2', 'lead', 'zone9', '']]);
  for (const empty of [[], {}]) assert.deepEqual((await binom(empty)).out[0].json.rows, []);
});

test('Binom: строка без номера клика пропускается, остальные записываются', async () => {
  const r = await binom([{ name: 'totals' }, { click_id: 'c1', status: 'sale' }]);
  assert.deepEqual(r.out[0].json.rows.map(x => x.sub_id), ['c1']);
});

test('Binom: ответ без журнала останавливает загрузку', async () => {
  await assert.rejects(binom({ error: { message: 'Unauthorized', code: 401 } }), /вернул ошибку.*Unauthorized/);
  await assert.rejects(binom('<html>Panel</html>'), /текстом/);
  await assert.rejects(binom(''), /неожиданном виде|пустой/);
  await assert.rejects(binom({ data: [{ click_id: 'c1', status: 'sale' }] }), /нет click_id/);
  await assert.rejects(binom([null, { click_id: 'c1' }]), /не объект/);
  await assert.rejects(binom([{ click_id: 'c1' }, { click_id: 'c2' }]), /нет статуса/);
});

test('Binom: в строке лида остаётся номер кампании Binom — по нему ищется зона', async () => {
  const r = await binom([{ id: 'dcq1', campaign: '-1930-trs-preroll-uk-mob-ios (id:1930)', traffic_source: 'TrafficStars_9 (id:29)', clicked_at: '2026-12-30 01:05:07', conversed_at: '2026-12-30 01:09:00', status: 'reg', payout: null, offer: 'x', geo: 'UK' }]);
  assert.deepEqual(r.out[0].json.rows.map(x => [x.conversion_id, x.sub_id, x.status, x.click_datetime, x.binom_campaign_id, x.token_1, x.token_2]),
    [['dcq1', 'dcq1', 'reg', '2026-12-30 01:05:07', '1930', '', '']]);
});

// ===== Binom: зона лида и сутки отчёта =====
// Журнал конверсий Binom не отдаёт зону клика. Сборщик берёт её из отчёта кампании по зонам за три секунды вокруг клика:
// зона присваивается, если в отчёте ровно одна зона с лидом. Иначе зона остаётся пустой до следующего запуска.
const binomLeads = [
  { conversion_id: 'a', sub_id: 's1', status: 'reg', click_datetime: '2026-12-30 00:59:26', binom_campaign_id: '1929', token_1: '', token_2: 'ts1723362' },
  { conversion_id: 'b', sub_id: 's2', status: 'reg', click_datetime: '2026-12-30 00:52:38', binom_campaign_id: '1855', token_1: '590', token_2: 'ts1723313' },
  { conversion_id: 'c', sub_id: 's3', status: 'reg', click_datetime: '2026-12-30 00:59:59', binom_campaign_id: '1933', token_1: '', token_2: 'kd985197' },
  { conversion_id: 'd', sub_id: 's4', status: 'reg', click_datetime: '2026-12-30 01:34:16', binom_campaign_id: '1931', token_1: '', token_2: 'ts1723364' },
  { conversion_id: 'e', sub_id: 's5', status: 'reg', click_datetime: '2026-12-30T01:34:16', binom_campaign_id: '1931', token_1: '', token_2: 'ts1723364' },
];
const needZone = (subids, rows, env = {}) => run(node(workflow('10-collect-binom.json'), 'zaBinom-needzone').parameters.jsCode,
  { items: [{ json: { subids } }], env: { ...binomEnv, ...env }, nodes: { 'Нормализовать конверсии': [{ json: { rows } }] } });

test('Binom: отчёт за секунды клика готовится для лидов без зоны в ответе и в базе', async () => {
  const r = await needZone(['s4'], binomLeads);
  assert.deepEqual(r.out.map(x => x.json), [
    { lookup: true, i: 0, sub_id: 's1', binom_campaign_id: '1929', zone_token: 'token_1', from: '2026-12-30 00:59:25', to: '2026-12-30 00:59:27' },
    { lookup: true, i: 2, sub_id: 's3', binom_campaign_id: '1933', zone_token: 'token_1', from: '2026-12-30 00:59:58', to: '2026-12-30 01:00:00' },
  ]);
});

test('Binom: токен зоны для Kadam и Remoby берётся свой, как в отчёте по зонам', async () => {
  const lead = (sub, net, camp) => ({ conversion_id: sub, sub_id: sub, status: 'reg', click_datetime: '2026-12-30 10:00:00', binom_campaign_id: camp, token_1: '', token_2: net });
  const r = await needZone([], [lead('k1', 'kd985197', '1933'), lead('r1', 'rm100', '1940')], { KADAM_BINOM_ZONE_TOKEN: 'token_7', REMOBY_BINOM_ZONE_TOKEN: 'token_9' });
  assert.deepEqual(r.out.map(x => [x.json.sub_id, x.json.zone_token]), [['k1', 'token_7'], ['r1', 'token_9']]);
});

test('Binom: когда искать нечего, уходит один элемент без поиска — иначе события не запишутся', async () => {
  const r = await needZone(['s1', 's3', 's4', 's5'], binomLeads);
  assert.deepEqual(r.out.map(x => x.json), [{ lookup: false }]);
});

const zoneReply = report => ({ statusCode: 200, body: { report: [{ id: 'totals', name: 'totals', clicks: '50', leads: '3' }, ...report], totals: {} } });
const setZone = (items, rows, wanted) => run(node(workflow('10-collect-binom.json'), 'zaBinom-setzone').parameters.jsCode,
  { items: items.map(json => ({ json })), env: binomEnv, nodes: { 'Нормализовать конверсии': [{ json: { rows } }], 'Кому нужна зона': wanted.map(i => ({ json: { lookup: true, i } })) } });

test('Binom: зона лида берётся из отчёта с одной зоной с лидом, строка итогов не считается', async () => {
  const r = await setZone([zoneReply([{ id: 'r2', name: '4844373', clicks: '1', leads: '1' }]),
    zoneReply([{ id: 'r5', name: '4004815', clicks: '1', leads: '0' }, { id: 'r6', name: '4844373', clicks: '1', leads: '1' }])], JSON.parse(JSON.stringify(binomLeads)), [0, 2]);
  assert.deepEqual(r.out[0].json.rows.map(x => [x.sub_id, x.token_1]), [['s1', '4844373'], ['s2', '590'], ['s3', '4844373'], ['s4', ''], ['s5', '']]);
  assert.equal(r.out[0].json.rows[0].binom_campaign_id, '1929');
});

test('Binom: несколько зон с лидом, пустой отчёт и ошибка оставляют зону пустой', async () => {
  const r = await setZone([zoneReply([{ name: 'A', leads: '1' }, { name: 'B', leads: '1' }]), { statusCode: 200, body: { report: [] } }, { statusCode: 500, body: { errors: 'down' } }],
    JSON.parse(JSON.stringify(binomLeads)), [0, 2, 3]);
  assert.deepEqual(r.out[0].json.rows.map(x => x.token_1), ['', '590', '', '', '']);
});

test('Binom: без поиска зоны события уходят на запись как есть', async () => {
  const code = node(workflow('10-collect-binom.json'), 'zaBinom-nozone').parameters.jsCode;
  const r = await run(code, { items: [{ json: { lookup: false } }], env: {}, nodes: { 'Нормализовать конверсии': [{ json: { rows: binomLeads } }] } });
  assert.equal(r.out[0].json.rows, binomLeads);
});

test('Binom: сутки отчёта по зонам — московские для всех сетей, включая TrafficStars', async () => {
  const code = node(workflow('10-collect-binom.json'), 'zaBinom-pairs').parameters.jsCode;
  const ctx = env => ({ items: [{ json: { day: '2026-12-29' } }], env, nodes: { 'Есть дни': [{ json: { day: '2026-12-29' } }] } });
  const r = await run(code, ctx({ ...binomEnv, BINOM_CAMPAIGN_MAP: '1855:ts1723313,1933:kd985197,1940:rm100' }));
  assert.deepEqual(r.out.map(x => [x.json.net_campaign_id, x.json.zone_token, x.json.timezone]), [['ts1723313', 'token_1', 'Europe/Moscow'], ['kd985197', 'token_1', 'Europe/Moscow'], ['rm100', 'token_1', 'Europe/Moscow']]);
  const custom = await run(code, ctx({ BINOM_CAMPAIGN_MAP: '1855:ts1723313,1933:kd985197', BINOM_TIMEZONE: 'Etc/GMT-3', BINOM_TIMEZONE_TRAFFICSTARS: 'America/New_York' }));
  assert.deepEqual(custom.out.map(x => x.json.timezone), ['Europe/Moscow', 'Europe/Moscow']);
});

test('Binom: запрос зоны лида идёт через прокси и в том же времени суток, что и журнал конверсий', () => {
  const wf = workflow('10-collect-binom.json');
  const query = id => Object.fromEntries(node(wf, id).parameters.queryParameters.parameters.map(p => [p.name, p.value]));
  assert.equal(query('zaBinom-zone').timezone, 'Europe/Moscow');
  assert.equal(query('zaBinom-0002').timezone, 'Europe/Moscow');
  assert.equal(query('zaBinom-visits').timezone, 'Europe/Moscow');
  assert.deepEqual(query('zaBinom-zone'), { datePreset: 'custom_time', dateFrom: '={{ $json.from }}', dateTo: '={{ $json.to }}', timezone: 'Europe/Moscow', sortColumn: 'clicks', sortType: 'desc',
    'ids[]': '={{ $json.binom_campaign_id }}', 'groupings[]': "={{ $json.zone_token || $env.BINOM_ZONE_TOKEN || 'token_1' }}", limit: '50', offset: '0' });
  const next = from => wf.connections[from].main.map(o => o.map(x => x.node));
  assert.deepEqual(next('Нормализовать конверсии'), [['Зоны лидов в базе']]);
  assert.deepEqual(next('Есть лиды без зоны'), [['Зона лида'], ['Зона не нужна']]);
  assert.deepEqual([next('Поставить зона'), next('Зона не нужна')], [[['Записать события']], [['Записать события']]]);
  assert.equal(node(wf, 'zaBinom-ifzone').alwaysOutputData, undefined, 'у пустой ветки IF нет элемента: без поиска запроса зоны не будет');
  assert.equal(node(wf, 'zaBinom-ifzone').parameters.conditions.conditions[0].leftValue, '={{ $json.lookup === true }}');
  const binomHttp = wf.nodes.filter(n => n.type === 'n8n-nodes-base.httpRequest');
  for (const n of binomHttp) {
    assert.equal(n.parameters.options.proxy, "={{ ($env.BINOM_PROXY || '').trim() }}", n.name);
    assert.equal(n.credentials.httpHeaderAuth.name, 'Binom API', n.name);
  }
  assert.equal(node(wf, 'zaBinom-zone').parameters.url, node(wf, 'zaBinom-visits').parameters.url, 'зона лида читается тем же отчётом campaign');
});

// 30.12.2026 узел с незакрытым выражением в параметре остановил сборщик на сервере: n8n не вычислил параметр.
test('во всех воркфлоу у каждого выражения в параметрах есть закрывающие скобки', () => {
  const fs = require('node:fs');
  const path = require('node:path');
  const dir = path.join(__dirname, '../../n8n/workflows');
  const strings = v => typeof v === 'string' ? [v] : Array.isArray(v) ? v.flatMap(strings) : v && typeof v === 'object' ? Object.values(v).flatMap(strings) : [];
  const bad = [];
  for (const name of fs.readdirSync(dir).filter(n => n.endsWith('.json'))) {
    for (const n of workflow(name).nodes) {
      for (const s of strings(n.parameters || {})) {
        if ((s.match(/\{\{/g) || []).length !== (s.match(/\}\}/g) || []).length) bad.push(`${name} / ${n.name}: ${s.slice(0, 80)}`);
      }
    }
  }
  assert.deepEqual(bad, []);
});

// Параметры узлов Postgres заданы выражениями n8n. Здесь вычисляется код внутри {{ }}: ошибка в нём на сервере
// остановила сборщик 30.12.2026 (значение параметра оказалось не массивом).
test('Binom: параметры запросов узлов Postgres вычисляются в массив значений', async () => {
  const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
  const evalExpr = (text, { json = {}, nodes = {}, env = binomEnv } = {}) => {
    const m = String(text).match(/^=\{\{([\s\S]*)\}\}$/);
    assert.ok(m, 'выражение имеет вид ={{ … }}');
    const $ = name => ({ first: () => (nodes[name] || [{ json: {} }])[0], all: () => nodes[name] || [] });
    return new AsyncFunction('$json', '$env', '$', 'return ' + m[1])(json, env, $);
  };
  const param = id => node(workflow('10-collect-binom.json'), id).parameters.options.queryReplacement;
  const norm = { 'Нормализовать конверсии': [{ json: { rows: binomLeads } }] };
  assert.deepEqual(await evalExpr(param('zaBinom-knownzones'), { nodes: norm }), [JSON.stringify(binomLeads.map(r => r.sub_id))]);
  assert.deepEqual(await evalExpr(param('zaBinom-knownzones'), { nodes: { 'Нормализовать конверсии': [{ json: { rows: [] } }] } }), ['[]']);
  assert.deepEqual(await evalExpr(param('zaBinom-0003'), { json: { rows: binomLeads } }), [JSON.stringify(binomLeads), 'token_1', 'token_2']);
});

// ===== Remoby и TrafficStars: карточки =====
test('Remoby: карточка кампании, адрес и заголовок', async () => {
  const code = node(workflow('28-collect-remoby.json'), 'rm-card').parameters.jsCode;
  const r = await run(code, { items: camps, env: { REMOBY_API_KEY: 'r', REMOBY_API_URL: 'http://remoby.test/v1' }, http: [ok({ items: [{ id: 985197, price: 1.2 }] })] });
  assert.equal(r.calls[0].url, 'http://remoby.test/v1/campaigns?id=985197');
  assert.equal(r.calls[0].headers.Authorization, 'Bearer r');
  assert.equal(r.out[0].json.ok, true);
});

test('TrafficStars: карточка с токеном из узла «Актуальный токен»', async () => {
  const code = node(workflow('26-collect-trafficstars.json'), 'ts-card-http').parameters.jsCode;
  const r = await run(code, { items: camps, env: { TRAFFICSTARS_API_URL: 'http://ts.test' }, nodes: { 'Актуальный токен': [{ json: { access_token: 'at-1' } }] }, http: [ok({ id: 985197 }), ok({ id: 777 })] });
  assert.deepEqual(r.calls.map(c => [c.url, c.headers.Authorization]), [['http://ts.test/v1.1/campaigns/985197', 'Bearer at-1'], ['http://ts.test/v1.1/campaigns/777', 'Bearer at-1']]);
});

// ===== «Загрузка завершена»: выражение параметров =====
const expression = (file, id, env = {}) => {
  const expr = node(workflow(file), id).parameters.options.queryReplacement;
  assert.match(expr, /^=\{\{ (.*) \}\}$/);
  return new Function('$json', '$', '$env', `return ${expr.slice(4, -3)};`);
};

test('Kadam, Remoby, TrafficStars: расход отмечается загруженным и при непрочитанной карточке', () => {
  const bad = { campaign_id: 'kd1', ok: false, body: null, why: 'timeout of 20000ms exceeded' };
  assert.deepEqual(expression('27-collect-kadam.json', 'kd-finish')(bad, () => ({ first: () => ({ json: { tz_name: 'Etc/GMT-3' } }) })), ['kd1', false, '{}', 'Etc/GMT-3', 'timeout of 20000ms exceeded']);
  assert.deepEqual(expression('28-collect-remoby.json', 'rm-finish')(bad, null), ['kd1', false, '{}', 'UTC', 'timeout of 20000ms exceeded']);
  assert.deepEqual(expression('26-collect-trafficstars.json', 'ts-finish')(bad, null), ['kd1', false, '{}', 'timeout of 20000ms exceeded']);
  const good = { campaign_id: 'kd1', ok: true, body: { data: { status: 10 } }, why: '' };
  assert.deepEqual(expression('27-collect-kadam.json', 'kd-finish')(good, () => ({ first: () => ({ json: { tz_name: 'UTC' } }) })), ['kd1', true, '{"data":{"status":10}}', 'UTC', '']);
  for (const [file, id, loader] of [['27-collect-kadam.json', 'kd-finish', 'load_kd_campaign'], ['28-collect-remoby.json', 'rm-finish', 'load_rm_campaign'], ['26-collect-trafficstars.json', 'ts-finish', 'load_ts_campaign']]) {
    const q = node(workflow(file), id).parameters.query;
    assert.match(q, new RegExp(`CASE WHEN \\$2::boolean THEN opt\\.${loader}\\(`));
    assert.match(q, /CASE WHEN \$2::boolean THEN NULL ELSE opt\.notify\('warn'/);
    assert.ok(q.trim().endsWith('opt.mark_spend_loaded($1)'), 'отметка расхода вне условия');
  }
});

// ===== 40: перед записью коэффициент зоны читается из кабинета заново =====
const next = (wf, from, branch = 0) => ((wf.connections[from] || {}).main[branch] || []).map(c => c.node);
const truthy = (file, id) => {
  const expr = node(workflow(file), id).parameters.conditions.conditions[0].leftValue;
  assert.match(expr, /^=\{\{ (.*) \}\}$/);
  return new Function('$json', `return Boolean(${expr.slice(4, -3)});`);
};

test('40: расписание идёт сначала через перечитывание коэффициентов, в очередь — только после него', () => {
  const wf = workflow('40-apply.json');
  for (const trig of ['Каждые 10 минут', 'Запустить сейчас']) assert.deepEqual(next(wf, trig), ['Коэффициенты, ждущие отправки'], trig);
  assert.deepEqual(next(wf, 'Коэффициенты, ждущие отправки'), ['Есть коэффициент в очереди']);
  assert.deepEqual(next(wf, 'Есть коэффициент в очереди', 0), ['Коэффициент в кабинете']);
  assert.deepEqual(next(wf, 'Есть коэффициент в очереди', 1), ['Коэффициенты проверены']);
  assert.deepEqual(next(wf, 'Коэффициент в кабинете'), ['Обновить коэффициент']);
  assert.deepEqual(next(wf, 'Обновить коэффициент'), ['Коэффициенты проверены']);
  assert.deepEqual(next(wf, 'Коэффициенты проверены'), ['Ставки, ждущие отправки']);
  const toQueue = Object.entries(wf.connections).filter(([, v]) => JSON.stringify(v.main).includes('"Взять из очереди"')).map(([from]) => from).sort();
  assert.deepEqual(toQueue, ['Есть ставка в очереди', 'Обновить лимит']);
  // пустой ответ узла Postgres (alwaysOutputData) — это «нет решений», а не ошибка
  assert.equal(truthy('40-apply.json', 'zaApply0-coefif')({}), false);
  assert.equal(truthy('40-apply.json', 'zaApply0-coefif')({ campaign_id: '9801', unit_id: '1:a' }), true);
});

test('40: читаются решения YouTarget о коэффициенте зоны и загружаются через opt.load_zone_coeff', () => {
  const wf = workflow('40-apply.json');
  const q = node(wf, 'zaApply0-coefs').parameters.query;
  assert.match(q, /c\.network='youtarget'/);
  assert.match(q, /d\.action='weight'/);
  assert.match(q, /d\.status='queued'/);
  const get = node(wf, 'zaApply0-coefget').parameters;
  assert.equal(get.method, 'GET');
  assert.match(get.url, /\$env\.YOUTARGET_API_URL \}\}\/selective_coeffs\?campaign_id=\{\{ \$json\.campaign_id \}\}/);
  assert.match(get.url, /search_term=\{\{ \$json\.unit_id\.replace\(':', '%3A'\) \}\}$/);
  assert.equal(get.authentication, node(wf, 'zaApply0-bidget').parameters.authentication);
  assert.equal(get.genericAuthType, node(wf, 'zaApply0-bidget').parameters.genericAuthType);
  assert.equal(get.options.response.response.neverError, true);
  assert.equal(node(wf, 'zaApply0-coefget').onError, 'continueRegularOutput');
  assert.equal(node(wf, 'zaApply0-coefload').parameters.query, 'SELECT opt.load_zone_coeff($1, $2::jsonb)');
});

test('40: после перечитывания дальше идёт один элемент, сколько бы зон ни проверили', async () => {
  const r = await run(node(workflow('40-apply.json'), 'zaApply0-coefdone').parameters.jsCode, { items: [{ json: { load_zone_coeff: 1 } }, { json: { load_zone_coeff: 1 } }, { json: {} }] });
  assert.deepEqual(r.out, [{ json: {} }]);
});

test('40, TrafficStars: выражения параметров собирают аргументы запросов', () => {
  assert.deepEqual(expression('40-apply.json', 'zaApply0-coefload')({ items: [{ zone_id: '1:a', enabled: true, coeff: 80 }] }, () => ({ item: { json: { campaign_id: '9801' } } })),
    ['9801', '{"items":[{"zone_id":"1:a","enabled":true,"coeff":80}]}']);
  // пятый аргумент — refresh token, которым пользовались: по нему функция понимает, что её обогнали
  const used = () => ({ item: { json: { refresh_token: 'r1' } } });
  const save = (json, env = { TRAFFICSTARS_REFRESH_TOKEN: 'seed' }) => expression('26-collect-trafficstars.json', 'ts-save-tok')(json, used, env);
  assert.deepEqual(save({ access_token: 'a2', refresh_token: 'r2', expires_in: '3600' }), ['a2', 'r2', 3600, 'seed', 'r1']);
  assert.deepEqual(save({ access_token: 'a2', expires_in: null }), ['a2', '', 86400, 'seed', 'r1']);
  assert.deepEqual(save({ access_token: 'a2' }, {}), ['a2', '', 86400, '', 'r1']);
  assert.match(node(workflow('26-collect-trafficstars.json'), 'ts-save-tok').parameters.query, /opt\.save_net_token\('trafficstars', \$1, \$2, \$3::int, \$4, \$5\) AS access_token/);
    assert.match(node(workflow('26-collect-trafficstars.json'), 'ts-token-ready').parameters.jsCode, /\$input\.first\(\)\?\.json\?\.access_token/);
});

// ===== 26: флаги ограничений креативов =====
test('26: флаги читаются в конце, после отметки расхода; в TrafficStars только GET, кроме обновления токена', () => {
  const wf = workflow('26-collect-trafficstars.json');
  assert.deepEqual(next(wf, 'Загрузка завершена'), ['Кампании для флагов']);
  assert.deepEqual(next(wf, 'Кампании для флагов'), ['Флаги ограничений креативов']);
  assert.deepEqual(next(wf, 'Флаги ограничений креативов'), ['Записать флаги креативов']);
  assert.deepEqual(next(wf, 'Записать флаги креативов'), ['Почасовой расход'], 'после флагов — почасовой расход для суток МСК');
  assert.deepEqual(next(wf, 'Почасовой расход'), ['Записать часы и собрать сутки МСК']);
  assert.equal(wf.connections['Записать часы и собрать сутки МСК'], undefined, 'сборка суток МСК — последний узел');
  assert.equal(node(wf, 'ts-fl-camps').parameters.query, node(wf, 'ts-camps').parameters.query, 'те же кампании, что и у расхода');
  assert.equal(node(wf, 'ts-fl-save').parameters.query, 'SELECT opt.load_ts_banner_flags($1, $2::jsonb) AS banners');
  for (const n of wf.nodes) {
    if (n.type === 'n8n-nodes-base.httpRequest') {
      if (/auth\/token/.test(n.parameters.url)) assert.equal(n.parameters.method, 'POST', n.name + ': обновление токена');
      else assert.equal(n.parameters.method, 'GET', n.name);
    }
    // почасовой отчёт /v2/campaigns/statistics читается через POST, записи в сеть там нет
    if (n.parameters && n.parameters.jsCode && n.id !== 'ts-hours-read') assert.doesNotMatch(n.parameters.jsCode, /method:\s*'(POST|PUT|PATCH|DELETE)'/, n.name);
    if (n.id === 'ts-hours-read') { assert.match(n.parameters.jsCode, /\/v2\/campaigns\/statistics/); assert.doesNotMatch(n.parameters.jsCode, /method:\s*'(PUT|PATCH|DELETE)'/); }
  }
});

test('26: запрос флагов — GET /v2/banners кампании с токеном из узла «Актуальный токен»; ответ уходит в SQL как есть', async () => {
  const code = node(workflow('26-collect-trafficstars.json'), 'ts-fl-read').parameters.jsCode;
  assert.match(code, /const deadline = Date\.now\(\) \+ 230000/, 'бюджет времени узла');
  const camps = [{ json: { campaign_id: 'ts1723313', net_id: '1723313' } }, { json: { campaign_id: 'ts1723362', net_id: '1723362' } }];
  const body = { count: 1, page: 1, page_count: 1, page_size: 100, response: [{ id: 8800908, status: 'running', approved: 'approved', limitations_flags: [334, 47] }] };
  const s500 = { statusCode: 500, body: { detail: 'x' } };
  const token = { 'Актуальный токен': [{ json: { access_token: 'at-1' } }] };
  const r = await run(code, { items: camps, env: { TRAFFICSTARS_API_URL: 'http://ts.test/' }, nodes: token, http: [ok(body), s500, s500, s500] });
  // каждый вызов записывается, в том числе повторы: у второй кампании три попытки
  const u = id => 'http://ts.test/v2/banners?campaign_id=' + id + '&size=100';
  assert.deepEqual(r.calls.map(c => [c.method, c.url, c.headers.Authorization]),
    [['GET', u(1723313), 'Bearer at-1'], ['GET', u(1723362), 'Bearer at-1'], ['GET', u(1723362), 'Bearer at-1'], ['GET', u(1723362), 'Bearer at-1']]);
  assert.deepEqual(r.out.map(x => x.json), [
    { campaign_id: 'ts1723313', statusCode: 200, body, error: '' },
    { campaign_id: 'ts1723362', statusCode: 500, body: { detail: 'x' }, error: '' }]);
  assert.ok(r.waits.length >= r.calls.length && r.waits.every(w => w >= 300), 'пауза перед каждым запросом');
  // сетевая ошибка: три попытки, SQL получает текст ошибки и пустой ответ
  const e = Object.assign(new Error('timeout of 20000ms exceeded'), { code: 'ECONNABORTED' });
  const r2 = await run(code, { items: [camps[0]], env: {}, nodes: token, http: [e, e, e] });
  assert.equal(r2.calls.length, 3);
  assert.deepEqual(r2.out[0].json, { campaign_id: 'ts1723313', statusCode: null, body: null, error: '3 попытки: timeout of 20000ms exceeded' });
  const [a, b] = expression('26-collect-trafficstars.json', 'ts-fl-save')(r.out[0].json, null);
  assert.equal(a, 'ts1723313');
  assert.deepEqual(JSON.parse(b), r.out[0].json);
});

// ===== 26, 27, 28: список кампаний читается один раз за запуск =====
// Узел Postgres выполняет запрос на каждый входной элемент. Вход узла «Кампании» — строки узла «Записать расход»
// (строка на кампанию и день), поэтому без executeOnce запрос кампаний повторяется столько же раз и карточки
// читаются по числу этих строк: 29.12.2026 Kadam сделал 620 запросов карточек вместо пяти. executeOnce оставляет
// узлу первый элемент входа (n8n-core, handleExecuteOnce).
const POSTGRES = 'n8n-nodes-base.postgres';
const COLLECTORS = ['26-collect-trafficstars.json', '27-collect-kadam.json', '28-collect-remoby.json'];
const ITEM_EXPRESSION = /\$json|\$input|\$items|\$node|\$\[|\$\([^)]*\)\.item/;
// выражение, которое не читает элемент входа
const itemFree = n => !ITEM_EXPRESSION.test(JSON.stringify(n.parameters));
// узлы, чей выход идёт в узел name
const sources = (wf, name) => Object.entries(wf.connections)
  .filter(([, v]) => JSON.stringify(v.main).includes(`"${name}"`)).map(([from]) => wf.nodes.find(n => n.name === from));
const ONE_ROW_SOURCE = ['n8n-nodes-base.scheduleTrigger', 'n8n-nodes-base.manualTrigger', 'n8n-nodes-base.if'];
const ONE_ITEM_CODE = [['26-collect-trafficstars.json', 'ts-token-ready'], ['27-collect-kadam.json', 'kd-prof'], ['28-collect-remoby.json', 'rm-prof']];

test('26, 27, 28: список кампаний читается один раз за запуск (executeOnce)', () => {
  const lists = [['26-collect-trafficstars.json', ['ts-camps', 'ts-fl-camps']], ['27-collect-kadam.json', ['kd-camps']], ['28-collect-remoby.json', ['rm-camps']]];
  for (const [file, ids] of lists) {
    for (const id of ids) {
      const n = node(workflow(file), id);
      assert.equal(n.executeOnce, true, file + ' ' + n.name);
      assert.match(n.parameters.query, /FROM opt\.campaign_cfg WHERE network='\w+' AND mode <> 'off' ORDER BY 1$/, file + ' ' + n.name);
      assert.ok(itemFree(n), file + ' ' + n.name + ': запрос не зависит от элемента входа');
    }
  }
});

test('26, 27, 28: запрос Postgres без элемента входа не стоит после узла с несколькими строками', () => {
  for (const file of COLLECTORS) {
    const wf = workflow(file);
    for (const n of wf.nodes.filter(n => n.type === POSTGRES && n.executeOnce !== true && itemFree(n))) {
      for (const s of sources(wf, n.name)) {
        // «Настройки из .env» возвращает одну строку; узлы ONE_ITEM_CODE проверены тестом ниже
        const one = ONE_ROW_SOURCE.includes(s.type) || s.name === 'Настройки из .env' || ONE_ITEM_CODE.some(([f, id]) => f === file && id === s.id);
        assert.ok(one, `${file} «${n.name}»: запрос повторяется на каждую строку узла «${s.name}» — нужен executeOnce`);
      }
    }
  }
});

test('26, 27, 28: узлы токена и профиля отдают один элемент, сколько бы строк ни пришло', async () => {
  const items = [{ json: { access_token: 'a1', data: { id: 7, timezone: 3 }, balance: 12.5 } }, { json: {} }, { json: {} }];
  for (const [file, id] of ONE_ITEM_CODE) {
    const r = await run(node(workflow(file), id).parameters.jsCode, { items });
    assert.equal(r.out.length, 1, file + ' ' + id);
  }
});

// ===== Настройки исполнений =====
test('у всех воркфлоу есть обработчик ошибок и предел времени', () => {
  const dir = require('path').join(__dirname, '..', '..', 'n8n', 'workflows');
  const files = require('fs').readdirSync(dir).filter(f => f.endsWith('.json') && !f.startsWith('90-'));
  assert.ok(files.length >= 12, 'воркфлоу найдены: ' + files.length);
  for (const f of files) {
    const s = workflow(f).settings;
    assert.equal(s.errorWorkflow, 'zaErrors00000001', f);
    assert.equal(s.executionTimeout, 1500, f);
  }
});

test('ошибки исполнений хранятся, кроме TrafficStars: там в данных токены', () => {
  assert.equal(workflow('10-collect-binom.json').settings.saveDataErrorExecution, 'all');
  assert.equal(workflow('10-collect-binom.json').settings.saveManualExecutions, true);
  assert.equal(workflow('26-collect-trafficstars.json').settings.saveDataErrorExecution, 'none');
});

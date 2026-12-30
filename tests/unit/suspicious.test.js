'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const { classifyLead } = require('../../scripts/suspicious.js');

const workflow = name => require(`../../n8n/workflows/${name}`);
const node = (wf, id) => {
  const n = wf.nodes.find(x => x.id === id);
  assert.ok(n, `узел ${id} есть в воркфлоу`);
  return n;
};
async function run(jsCode, { items, env = {}, http = [] }) {
  const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
  const fn = new AsyncFunction('$input', '$env', '$', 'setTimeout', jsCode);
  const calls = [];
  const waits = [];
  const client = { helpers: { httpRequest: async opts => {
    calls.push(opts);
    const next = http.shift();
    if (next === undefined) throw new Error('лишний запрос: ' + opts.url);
    if (next instanceof Error) throw next;
    return next;
  } } };
  const out = await fn.call(client, { all: () => items, first: () => items[0] }, env, () => ({ all: () => items, first: () => items[0] }),
    (f, ms) => { waits.push(ms); return setTimeout(f, 0); });
  return { out, calls, waits };
}

test('Private Relay через Fastly: private_relay_vpn', () => {
  assert.deepEqual(classifyLead({ isp: 'Fastly, Inc.', organization: 'iCloud Private Relay' }), { is_suspicious: true, suspicious_reason: 'private_relay_vpn' });
});
test('Cloudflare и Akamai Technologies: private_relay_vpn', () => {
  assert.equal(classifyLead({ isp: 'Cloudflare, Inc.', organization: 'Cloudflare, Inc.' }).suspicious_reason, 'private_relay_vpn');
  assert.equal(classifyLead({ isp: 'Akamai Technologies, Inc.', organization: 'Akamai Technologies, Inc.' }).suspicious_reason, 'private_relay_vpn');
});
test('Brightbox / F & W Networks: hosting', () => {
  assert.deepEqual(classifyLead({ isp: 'F & W Networks Ltd', organization: 'Brightbox Systems Ltd' }), { is_suspicious: true, suspicious_reason: 'hosting' });
});
test('хостеры из списка фильтров и добавленные: hosting', () => {
  for (const org of ['Amazon Technologies Inc', 'Hetzner Online GmbH', 'DigitalOcean, LLC', 'DediPath', 'QuadraNet, Inc.', 'M247 Europe SRL', 'DataCamp Limited', 'OVH SAS', 'Akamai Connected Cloud']) {
    assert.equal(classifyLead({ isp: '', organization: org }).suspicious_reason, 'hosting', org);
  }
});
test('домашние и мобильные провайдеры чистые', () => {
  for (const [isp, org] of [['Bell Canada', 'Sympatico HSE'], ['Telstra Limited', 'Telstra Corporation'], ['Verizon Business', 'Verizon Business'], ['Shaw Communications', 'Shaw Communications Inc'], ['Boost Mobile', 'Boost Mobile']]) {
    assert.deepEqual(classifyLead({ isp, organization: org }), { is_suspicious: false, suspicious_reason: null }, isp);
  }
});
test('флаг датацентра Binom: binom_datacenter', () => {
  assert.equal(classifyLead({ isp: 'Some ISP', organization: 'Some Org' }, true).suspicious_reason, 'binom_datacenter');
  assert.equal(classifyLead({ isp: 'Some ISP', organization: 'Some Org' }, false).is_suspicious, false);
  assert.equal(classifyLead({ isp: 'Open Infra ISP', organization: 'Open Infra ISP Production International AB' }).suspicious_reason, 'binom_datacenter');
});
test('Private Relay важнее флага датацентра', () => {
  assert.equal(classifyLead({ isp: 'Fastly, Inc.', organization: 'iCloud Private Relay' }, true).suspicious_reason, 'private_relay_vpn');
});

test('узел 29: карточки читаются по одному разу, пометки и спот ставятся', async () => {
  const code = node(workflow('29-cpl-alert.json'), 'cpl-marks').parameters.jsCode;
  const r = await run(code, {
    items: [{ json: { pending: ['u1', 'u2', 'a2', 'bad'] } }],
    env: { BINOM_URL: 'https://binom.test/', BINOM_API_KEY: 'k' },
    http: [
      { id: 'u1', isp: 'Fastly, Inc.', organization: 'iCloud Private Relay', connection: 'Corporate', token_11: '5035232' },
      { id: 'u2', isp: 'F & W Networks Ltd', organization: 'Brightbox Systems Ltd', connection: 'Corporate', token_11: '20789' },
      { id: 'a2', isp: 'Charter Communications', organization: 'Spectrum', token_11: '3667706' },
      new Error('timeout'),
    ],
  });
  const m = r.out[0].json.marks;
  assert.deepEqual(m.map(x => [x.click_id, x.ok, x.suspicious_reason ?? null, x.spot_id ?? null]), [
    ['u1', true, 'private_relay_vpn', '5035232'],
    ['u2', true, 'hosting', '20789'],
    ['a2', true, null, '3667706'],
    ['bad', false, null, null],
  ]);
  assert.equal(r.out[0].json.failed, 1);
  assert.deepEqual(r.calls.map(c => c.url), ['u1', 'u2', 'a2', 'bad'].map(id => 'https://binom.test/public/api/v1/click/info/' + id));
  assert.ok(r.calls.every(c => c.headers['api-key'] === 'k'));
  assert.ok(r.waits.every(w => w >= 250), 'пауза между запросами');
});

test('узел 29: пустая очередь не делает запросов', async () => {
  const code = node(workflow('29-cpl-alert.json'), 'cpl-marks').parameters.jsCode;
  const r = await run(code, { items: [{ json: { pending: [] } }], env: {}, http: [] });
  assert.deepEqual(r.out[0].json.marks, []);
  assert.equal(r.calls.length, 0);
  const r2 = await run(code, { items: [{ json: { pending: '["x"]' } }], env: { BINOM_URL: 'https://binom.test' }, http: [{ isp: 'Bell Canada', organization: 'Bell', token_11: '1' }] });
  assert.equal(r2.out[0].json.marks[0].is_suspicious, false);
});

test('узел 29: классификатор в воркфлоу совпадает со scripts/suspicious.js', () => {
  const code = node(workflow('29-cpl-alert.json'), 'cpl-marks').parameters.jsCode;
  const src = require('node:fs').readFileSync(require('node:path').join(__dirname, '../../scripts/suspicious.js'), 'utf8');
  const pick = s => s.slice(s.indexOf('const PRIVATE_RELAY'), s.indexOf('function truthy')).replace(/\s+/g, ' ');
  assert.equal(pick(code), pick(src));
});

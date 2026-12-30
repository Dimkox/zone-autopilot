
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const wf = JSON.parse(fs.readFileSync(path.join(__dirname, '..', '..', 'n8n', 'workflows', '26-collect-trafficstars.json'), 'utf8'));
const code = wf.nodes.find(n => n.id === 'ts-hours-read').parameters.jsCode;

async function run(http) {
  const calls = [];
  const ctx = {
    helpers: { httpRequest: async o => { calls.push(o.body); return http(o.body); } },
  };
  const $ = name => ({ first: () => ({ json: { access_token: 'tok' } }) });
  const $env = { TRAFFICSTARS_CAMPAIGN_IDS: '1723362,1723363' };
  const fn = new (Object.getPrototypeOf(async function () {}).constructor)('$', '$env', code.replace(/const sleep = .*\n/, 'const sleep = async () => {};\n'));
  const out = await fn.call(ctx, $, $env);
  return { out, calls };
}

test('26: почасовой расход читается кусками не больше недели и склеивается', async () => {
  const { out, calls } = await run(b => ({ data: [{ name: b.date_from + 'T00:00:00Z', costs: 1, impressions: 1, clicks: 0 }] }));
  const hours = out[0].json.hours;
  assert.deepEqual(hours.map(h => [h.campaign_id, h.ok, h.body.data.length]), [['ts1723362', true, 5], ['ts1723363', true, 5]]);
  for (const b of calls) {
    const days = (Date.parse(b.date_to) - Date.parse(b.date_from)) / 86400000 + 1;
    assert.ok(days <= 7, 'кусок ' + b.date_from + '..' + b.date_to);
    assert.equal(b.group_by, 'hour');
  }
  // куски идут без пропусков
  const one = calls.slice(0, 5);
  for (let i = 1; i < one.length; i++) assert.equal(Date.parse(one[i].date_from) - Date.parse(one[i - 1].date_to), 86400000);
});

test('26: если кусок не прочитан, часы кампании не пишутся', async () => {
  const { out } = await run(() => { throw new Error('Request failed with status code 400'); });
  assert.deepEqual(out[0].json.hours.map(h => h.ok), [false, false]);
});

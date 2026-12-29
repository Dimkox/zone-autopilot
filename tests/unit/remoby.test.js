'use strict';
const { describe, it } = require('node:test');
const assert = require('node:assert/strict');
const rm = require('../../scripts/remoby');

describe('Remoby stats parser', () => {
  it('reads traffic unit rows and treats traffic unit 0 as empty zone', () => {
    const rows = rm.parseStats({ rows: [
      { placement_id: 5001, traffic_unit_id: 81000291, impressions: 5000, clicks: 120, cost: 6 },
      { placement_id: 0, traffic_unit_id: 0, impressions: 10, clicks: 1, cost: 0.05 },
    ], truncated: false });
    assert.deepEqual(rows[0], { traffic_unit_id: '81000291', placement_id: '5001', impressions: 5000, clicks: 120, spend: 6 });
    assert.equal(rows[1].traffic_unit_id, '');
  });

  it('rejects RFC 9457 problem responses', () => {
    assert.throws(() => rm.parseStats({ title: 'Unauthorized', status: 401, detail: 'bad key' }), /Remoby/);
  });

  it('builds a one-day stats request grouped by placement and traffic unit', () => {
    const b = rm.statsBody(19248528, '2026-12-28');
    assert.deepEqual(b.group_by, ['placement_id', 'traffic_unit_id']);
    assert.deepEqual(b.filters.campaign_id, { values: [19248528] });
    assert.equal(b.filters.date_from, '2026-12-28');
    assert.equal(b.filters.timezone_shift, 0);
  });

  it('lists excluded traffic units', () => {
    assert.deepEqual(rm.excludedTrafficUnits({ items: [{ traffic_unit_id: 1, status: 'excluded' }, { traffic_unit_id: 2, status: 'active', price: 0.1 }] }), ['1']);
  });
});

describe('Remoby campaign card', () => {
  it('reads the campaign from the list', () => {
    const c = rm.extractCampaignInfo({ items: [{ id: 19248528, name: 'US onclick', status: 'active', managed_type: 'self_service', pricing_model: 'cpm', price: 1.2, limit_daily_budget: 25, target_url: 'https://example.com' }] }, 19248528);
    assert.equal(c.is_running, true);
    assert.equal(c.bid, 1.2);
    assert.equal(c.day_limit, 25);
    assert.equal(c.pricing_model, 'cpm');
  });
  it('paused is not running', () => {
    assert.equal(rm.extractCampaignInfo({ items: [{ id: 5, status: 'paused' }] }, 5).is_running, false);
  });
  it('missing campaign is an error', () => {
    assert.throws(() => rm.extractCampaignInfo({ items: [] }, 5), /not in list/);
  });
});

describe('Remoby requests', () => {
  it('sends bearer auth and retries 429 after Retry-After', async () => {
    const calls = [];
    let n = 0;
    const fake = async (url, o) => {
      calls.push({ url, method: o.method, auth: o.headers.Authorization });
      n++;
      if (n === 1) return { status: 429, headers: { get: () => '1' }, json: async () => ({ title: 'Too Many Requests', status: 429 }) };
      return { status: 200, headers: { get: () => null }, json: async () => ({ rows: [], truncated: false }) };
    };
    const waits = [];
    const body = await rm.fetchStatsDay('https://api.remoby.com/v1/', 'rmb_sk_test', 7, '2026-12-28', 0, fake, async ms => { waits.push(ms); });
    assert.deepEqual(body.rows, []);
    assert.equal(calls.length, 2);
    assert.deepEqual(waits, [1000]);
    assert.ok(calls.every(c => c.url === 'https://api.remoby.com/v1/advertiser/stats' && c.method === 'POST' && c.auth === 'Bearer rmb_sk_test'));
  });

  it('refuses write requests', async () => {
    await assert.rejects(() => rm.remobyRequest('https://api.remoby.com/v1', 'k', 'PATCH', '/campaigns/1/traffic_units', { items: [] }), /only read/);
    await assert.rejects(() => rm.remobyRequest('https://api.remoby.com/v1', 'k', 'POST', '/campaigns/stop', { ids: [1] }), /only read/);
  });
});

describe('Remoby workflow and Binom join', () => {
  const fs = require('node:fs');
  const wf = JSON.parse(fs.readFileSync(__dirname + '/../../n8n/workflows/28-collect-remoby.json', 'utf8'));
  it('collector has no write calls to Remoby', () => {
    const code = wf.nodes.map(n => JSON.stringify(n.parameters)).join('\n');
    for (const bad of ['PATCH', 'PUT', 'DELETE', '/campaigns/start', '/campaigns/stop', 'excluded']) {
      if (bad === 'excluded') continue;
      assert.ok(!code.includes(bad), bad);
    }
    assert.ok(code.includes('/advertiser/stats'));
    assert.ok(code.includes('load_rm_spend'));
    assert.ok(code.includes('REMOBY_API_KEY'));
  });
  it('collector stays off without key or campaigns', () => {
    const iff = wf.nodes.find(n => n.name === 'Сеть включена');
    const s = JSON.stringify(iff);
    assert.ok(s.includes('REMOBY_API_KEY'));
    assert.ok(JSON.stringify(wf).includes("network='remoby'"));
  });
  it('every sync_config caller passes rm_campaign_ids', () => {
    let count = 0;
    for (const f of fs.readdirSync(__dirname + '/../../n8n/workflows')) {
      const s = fs.readFileSync(__dirname + '/../../n8n/workflows/' + f, 'utf8');
      if (s.includes('sync_config')) { count++; assert.ok(s.includes('rm_campaign_ids: $env.REMOBY_CAMPAIGN_IDS'), f); }
    }
    assert.equal(count, 7);
  });
  it('Binom collector groups Remoby campaigns by token_1 and maps campaign by token_6', () => {
    const b = fs.readFileSync(__dirname + '/../../n8n/workflows/10-collect-binom.json', 'utf8');
    assert.ok(b.includes("REMOBY_BINOM_ZONE_TOKEN || 'token_1'"));
    assert.ok(b.includes("REMOBY_BINOM_CAMPAIGN_TOKEN || 'token_6'"));
    assert.ok(b.includes("KADAM_BINOM_ZONE_TOKEN || 'token_1'"));
  });
});

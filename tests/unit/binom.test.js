'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const http = require('node:http');
const binom = require('../../scripts/binom');

test('parseCampaignMap parses binom:network pairs cleanly', () => {
  const { binomToNet, netToBinom } = binom.parseCampaignMap('1855:86690, 1900:re458518, badpair, :x');
  assert.equal(binomToNet.get('1855'), '86690');
  assert.equal(binomToNet.get('1900'), 're458518');
  assert.equal(binomToNet.size, 2);
  assert.deepEqual(netToBinom.get('86690'), ['1855']);
  assert.deepEqual(netToBinom.get('re458518'), ['1900']);
});

test('normalizeConversion maps Binom v2 conversion fields and campaign map fallback', () => {
  const cmap = binom.parseCampaignMap('1855:86690');
  const row = {
    id: 901,
    click_id: 'clk_abc123',
    campaign_id: 1855,
    status: 'REG',
    payout: '12.50',
    click_time: '2026-12-28 10:00:00',
    postback_time: '2026-12-28 10:05:00',
    t1: '101:202',
  };
  const out = binom.normalizeConversion(row, {
    zoneToken: 'token_1',
    campaignToken: 'token_2',
    campaignMap: cmap,
  });
  assert.deepEqual(out, {
    conversion_id: '901',
    sub_id: 'clk_abc123',
    status: 'reg',
    click_datetime: '2026-12-28 10:00:00',
    postback_datetime: '2026-12-28 10:05:00',
    revenue: '12.50',
    token_1: '101:202',
    token_2: '86690',
  });
});

test('normalizeConversion reads nested tokens object and defaults status to lead', () => {
  const out = binom.normalizeConversion(
    { clickid: 'c1', date: '2026-12-28 12:00:00', tokens: { token_1: 'zone42', token_2: 're458518' } },
    { zoneToken: 'token_1', campaignToken: 'token_2' }
  );
  assert.equal(out.sub_id, 'c1');
  assert.equal(out.status, 'lead');
  assert.equal(out.token_1, 'zone42');
  assert.equal(out.token_2, 're458518');
  assert.equal(out.conversion_id, 'c1:lead:2026-12-28 12:00:00');
});

test('normalizeVisitsReport maps lander_clicks, clicks, bots, and totals', () => {
  const cmap = binom.parseCampaignMap('1855:86690');
  const res = binom.normalizeVisitsReport([
    {
      binomCampaignId: '1855',
      body: {
        report: [
          { name: '111:222', clicks: '45', lander_clicks: '12', bots: '3' },
          { name: '333:444', clicks: '10', lander_clicks: '0', bots: '1' },
        ],
        totals: { total_count: '2', clicks: '55', lander_clicks: '12', bots: '4' },
      },
    },
  ], { zoneToken: 'token_1', campaignToken: 'token_2', campaignMap: cmap });

  assert.equal(res.total, 2);
  assert.deepEqual(res.rows, [
    { token_1: '111:222', token_2: '86690', clicks: 45, lp_clicks: 12, bots: 3 },
    { token_1: '333:444', token_2: '86690', clicks: 10, lp_clicks: 0, bots: 1 },
  ]);
});

test('HTTP client calls Binom v2 endpoints with api-key header and aggregates data', async () => {
  const seen = [];
  const srv = http.createServer((req, res) => {
    seen.push({ url: req.url, key: req.headers['api-key'] });
    res.setHeader('content-type', 'application/json');
    if (req.url.startsWith('/public/api/v1/info/campaign')) {
      return res.end(JSON.stringify([
        { id: 1855, name: 'camp-1', is_deleted: false },
        { id: 9999, name: 'deleted', is_deleted: true },
        { id: 'totals', total_count: 1 },
      ]));
    }
    if (req.url.startsWith('/public/api/v1/conversion/list')) {
      return res.end(JSON.stringify([
        { id: 1, click_id: 'sub1', campaign_id: 1855, status: 'lead', t1: '10:20', date: '2026-12-28 11:00:00', payout: 0 },
      ]));
    }
    if (req.url.startsWith('/public/api/v1/report/campaign')) {
      return res.end(JSON.stringify({
        report: [{ name: '10:20', clicks: '25', lander_clicks: '5', bots: '2' }],
        totals: { total_count: '1' },
      }));
    }
    res.statusCode = 404;
    res.end('{}');
  });
  await new Promise(r => srv.listen(0, '127.0.0.1', r));
  const base = `http://127.0.0.1:${srv.address().port}`;
  try {
    const camps = await binom.listCampaigns(base, 'test-key');
    assert.equal(camps.ok, true);
    assert.equal(camps.campaigns.length, 1);
    assert.equal(camps.campaigns[0].id, 1855);

    const cmap = binom.parseCampaignMap('1855:86690');
    const convs = await binom.fetchConversions(base, 'test-key', { from: '2026-12-01', to: '2026-12-29', campaignMap: cmap });
    assert.equal(convs.ok, true);
    assert.equal(convs.rows.length, 1);
    assert.equal(convs.rows[0].token_1, '10:20');
    assert.equal(convs.rows[0].token_2, '86690');

    const visits = await binom.fetchVisitsReport(base, 'test-key', { day: '2026-12-28', campaignMap: cmap });
    assert.equal(visits.ok, true);
    assert.equal(visits.report.total, 1);
    assert.deepEqual(visits.report.rows[0], { token_1: '10:20', token_2: '86690', clicks: 25, lp_clicks: 5, bots: 2 });

    assert.ok(seen.every(x => x.key === 'test-key'));
  } finally {
    await new Promise(r => srv.close(r));
  }
});

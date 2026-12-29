'use strict';
const { describe, it } = require('node:test');
const assert = require('node:assert/strict');
const kd = require('../../scripts/kadam');

describe('Kadam sites report parser', () => {
  const fixture = {
    success: true,
    data: {
      rows: [
        { macrosId: '212356', views: '5000', clicks: '120', CPC: '0.05', CPM: '1.2', spending: '6.00', isInBlackList: false },
        { macrosId: '212357', views: '800', clicks: '10', CPC: '0.04', spending: '0.40', isInBlackList: true },
        { macrosId: '', views: '10', clicks: '1', spending: '0.05' },
      ],
      isHasNextPage: false,
    },
  };

  it('parses wrapped data.rows and uses spending', () => {
    const rows = kd.parseSitesReport(fixture, 'CPC');
    assert.equal(rows.length, 3);
    assert.deepEqual(rows[0], { site_id: '212356', views: 5000, clicks: 120, spend: 6, blocked: false });
    assert.equal(rows[1].blocked, true);
    assert.equal(rows[2].site_id, '');
  });

  it('CPC without spending = clicks * CPC', () => {
    const rows = kd.parseSitesReport({ data: { rows: [{ macrosId: '1', views: '1000', clicks: '20', CPC: '$0.05', CPM: '1' }] } }, 'CPC');
    assert.equal(rows[0].spend, 1);
  });

  it('CPM without spending = views * CPM / 1000', () => {
    const rows = kd.parseSitesReport({ data: { rows: [{ macrosId: '2', views: '10000', clicks: '20', CPC: '0.5', CPM: '1.5' }] } }, 'CPM');
    assert.equal(rows[0].spend, 15);
  });

  it('spending wins over the model formula', () => {
    assert.equal(kd.siteSpend({ views: '10000', CPM: '1.5', spending: '2' }, 'CPM'), 2);
  });

  it('rejects error responses', () => {
    assert.throws(() => kd.parseSitesReport({ success: false, msg: ['bad'] }), /Kadam/);
  });
});

describe('Kadam campaign card', () => {
  it('reads format, payment model, bid, status, limit and url', () => {
    const c = kd.extractCampaignInfo({ data: { id: 123456, name: 'MediaDim-2001-kdm-push-us-mob', type: 30, cpType: 0, status: 10, dayMoneyLimit: 25, url: 'https://wowbox.space/click?key=x', bids: [{ bid: 0.05, countries: [1, 2] }, { bid: 0.03, countries: [3] }] } });
    assert.equal(c.id, '123456');
    assert.equal(c.format, 'Push');
    assert.equal(c.payment_model, 'CPC');
    assert.equal(c.bid, 0.05);
    assert.deepEqual(c.countries, [1, 2, 3]);
    assert.equal(c.is_running, true);
    assert.equal(c.day_limit, 25);
    assert.match(c.url, /wowbox\.space/);
  });

  it('paused status is not running, CPM model', () => {
    const c = kd.extractCampaignInfo({ data: { id: 1, cpType: 2, status: 0 } });
    assert.equal(c.is_running, false);
    assert.equal(c.payment_model, 'CPM');
  });
});

describe('Kadam timezone and paging', () => {
  it('maps account offset to a Postgres zone', () => {
    assert.equal(kd.tzName(0), 'UTC');
    assert.equal(kd.tzName(3), 'Etc/GMT-3');
    assert.equal(kd.tzName(-5), 'Etc/GMT+5');
  });

  it('joins all pages and sends only read requests', async () => {
    const calls = [];
    const fake = async (url, o) => {
      calls.push({ url, method: o.method, auth: o.headers.Authorization, body: JSON.parse(o.body) });
      const page = JSON.parse(o.body).page;
      return { status: 200, json: async () => ({ success: true, data: { rows: [{ macrosId: String(page) }], isHasNextPage: page < 3 } }) };
    };
    const r = await kd.fetchSitesDay('https://partners.kadam.net/api/v1/', 'k', 42, '2026-12-28', 0, fake);
    assert.equal(r.data.rows.length, 3);
    assert.equal(r.data.isHasNextPage, false);
    assert.equal(calls.length, 3);
    assert.ok(calls.every(c => c.url.endsWith('/stats/sites') && c.method === 'POST' && c.auth === 'Bearer k'));
    assert.deepEqual(calls[0].body.filters.campaignIds, [42]);
  });
});

describe('Kadam workflow and Binom join', () => {
  const fs = require('node:fs');
  const wf = JSON.parse(fs.readFileSync(__dirname + '/../../n8n/workflows/27-collect-kadam.json', 'utf8'));
  it('collector has no write calls to Kadam', () => {
    const text = JSON.stringify(wf);
    for (const bad of ['/bid', '/pause', '/activate', 'sites/block', 'sites/bids', 'PUT']) assert.ok(!text.includes(bad), bad);
    assert.ok(text.includes('/stats/sites'));
    assert.ok(text.includes('load_kd_spend'));
  });
  it('every sync_config caller passes kd_campaign_ids', () => {
    for (const f of fs.readdirSync(__dirname + '/../../n8n/workflows')) {
      const s = fs.readFileSync(__dirname + '/../../n8n/workflows/' + f, 'utf8');
      if (s.includes('sync_config')) assert.ok(s.includes('kd_campaign_ids: $env.KADAM_CAMPAIGN_IDS'), f);
    }
  });
  it('Binom collector groups Kadam campaigns by token_1 and maps campaign by token_3', () => {
    const b = fs.readFileSync(__dirname + '/../../n8n/workflows/10-collect-binom.json', 'utf8');
    assert.ok(b.includes("KADAM_BINOM_ZONE_TOKEN || 'token_1'"));
    assert.ok(b.includes("KADAM_BINOM_CAMPAIGN_TOKEN || 'token_3'"));
    assert.ok(b.includes('$json.zone_token'));
  });
});

describe('Kadam traffic type configuration', () => {
  const fs = require('node:fs');
  const root = __dirname + '/../../';
  it('every sync_config caller passes CAMPAIGN_TRAFFIC_TYPE', () => {
    let count = 0;
    for (const f of fs.readdirSync(root + 'n8n/workflows')) {
      const w = JSON.parse(fs.readFileSync(root + 'n8n/workflows/' + f, 'utf8'));
      for (const n of w.nodes || []) {
        if ((n.parameters?.query || '').includes('sync_config')) {
          const expr = n.parameters.options.queryReplacement;
          count++;
          assert.ok(expr.includes("campaign_traffic_type: $env.CAMPAIGN_TRAFFIC_TYPE || ''"), f);
          const body = expr.slice(expr.indexOf("{{") + 2, expr.lastIndexOf("}}")).trim();
          const run = new Function('$env', 'return (' + body + ');');
          const value = JSON.parse(run({ CAMPAIGN_TRAFFIC_TYPE: 'kd985197:preroll' })[0]);
          assert.equal(value.campaign_traffic_type, 'kd985197:preroll');
          assert.equal(JSON.parse(run({})[0]).campaign_traffic_type, '');
        }
      }
    }
    assert.equal(count, 7);
    assert.ok(fs.readFileSync(root + 'docker-compose.yml', 'utf8').includes(String.fromCharCode(36) + '{CAMPAIGN_TRAFFIC_TYPE:-}'));
  });
});

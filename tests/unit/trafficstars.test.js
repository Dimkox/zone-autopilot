'use strict';
const { describe, it } = require('node:test');
const assert = require('node:assert/strict');
const ts = require('../../scripts/trafficstars');
const binom = require('../../scripts/binom');

describe('TrafficStars by-spot report parser', () => {
  it('parses direct array response from /v1.1/advertiser/custom/report/by-spot', () => {
    const fixture = [
      {
        impressions: 24081,
        clicks: 2327,
        amount: 78.726406,
        ecpm: 3.269,
        spot_id: 4844373,
        spot_name: 'Erome.com Video pre-roll',
      },
      {
        impressions: 500,
        clicks: 10,
        amount: 0.5,
        ecpm: 1.0,
        spot_id: '',
        spot_name: '',
      },
    ];
    const rows = ts.parseBySpotReport(fixture);
    assert.equal(rows.length, 2);
    assert.deepEqual(rows[0], {
      spot_id: '4844373',
      spot_name: 'Erome.com Video pre-roll',
      impressions: 24081,
      clicks: 2327,
      amount: 78.726406,
      ecpm: 3.269,
    });
    assert.equal(rows[1].spot_id, '');
  });

  it('handles empty array and wrapped response object', () => {
    assert.deepEqual(ts.parseBySpotReport([]), []);
    assert.equal(ts.parseBySpotReport({ response: [{ spot_id: 101, impressions: 10, amount: 0.01 }] }).length, 1);
  });

  it('rejects malformed payload', () => {
    assert.throws(() => ts.parseBySpotReport({ error: 'bad' }), /unexpected by-spot payload/);
  });
});

describe('TrafficStars campaign card extractor', () => {
  it('extracts status, pricing, daily limit, and excluded spots', () => {
    const card = {
      id: 1723313,
      name: '1855-trs-preroll-us-mob-ios',
      status: 'unapproved',
      approved: 'pending',
      active: true,
      pricing_model: 'cpm',
      price: 1.006,
      ecpm: 1.006,
      max_daily: 50,
      exclude_spots: [4844373, '99999'],
    };
    const info = ts.extractCampaignInfo(card);
    assert.equal(info.id, '1723313');
    assert.equal(info.is_running, true);
    assert.equal(info.price, 1.006);
    assert.equal(info.max_daily, 50);
    assert.deepEqual(info.exclude_spots, ['4844373', '99999']);
  });

  it('marks paused campaign as not running', () => {
    const info = ts.extractCampaignInfo({ id: 1, active: false, status: 'paused', price: 1.2 });
    assert.equal(info.is_running, false);
  });
});

describe('TrafficStars token refresh & rotation', () => {
  it('refreshes access token and reports rotated refresh token', async () => {
    let seenUrl = '';
    let seenBody = '';
    const fakeFetch = async (url, opts) => {
      seenUrl = url;
      seenBody = opts.body;
      return {
        ok: true,
        status: 200,
        json: async () => ({
          access_token: 'acc-new',
          refresh_token: 'ref-rotated',
          expires_in: 86400,
        }),
      };
    };
    const res = await ts.refreshAccessToken('https://api.trafficstars.com/', 'ref-old', fakeFetch);
    assert.equal(seenUrl, 'https://api.trafficstars.com/v1/auth/token');
    assert.match(seenBody, /grant_type=refresh_token/);
    assert.match(seenBody, /refresh_token=ref-old/);
    assert.equal(res.access_token, 'acc-new');
    assert.equal(res.refresh_token, 'ref-rotated');
    assert.equal(res.expires_in, 86400);
    assert.equal(res.rotated, true);
  });
});

describe('Binom + TrafficStars campaign & spot_id mapping', () => {
  it('maps Binom campaign 1855 to ts1723313 and extracts token_11 spot_id', () => {
    const campaignMap = binom.parseCampaignMap('1855:ts1723313');
    assert.equal(campaignMap.binomToNet.get('1855'), 'ts1723313');
    const convMapped = binom.normalizeConversion(
      {
        id: 'c1',
        click_id: 'sub-1',
        campaign_id: 1855,
        status: 'lead',
        payout: 1.5,
        click_time: '2026-12-29 12:00:00',
        conversion_time: '2026-12-29 12:05:00',
        token_11: '4844373',
      },
      { zoneToken: 'token_11', campaignToken: 'token_6', campaignMap }
    );
    assert.equal(convMapped.token_6, 'ts1723313');
    assert.equal(convMapped.token_11, '4844373');

    const convRaw = binom.normalizeConversion(
      {
        id: 'c2',
        click_id: 'sub-2',
        campaign_id: 1855,
        status: 'lead',
        token_11: '4844373',
        token_6: '1723313',
      },
      { zoneToken: 'token_11', campaignToken: 'token_6', campaignMap }
    );
    assert.equal(convRaw.token_6, '1723313');
    assert.equal(convRaw.token_11, '4844373');
  });
});

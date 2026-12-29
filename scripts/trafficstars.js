// Адаптер TrafficStars API v1/v1.1. Только чтение.
'use strict';

const DEFAULT_API_URL = 'https://api.trafficstars.com';
const DEFAULT_TIMEOUT = 20000;

function parseBySpotReport(payload) {
  let rows;
  if (Array.isArray(payload)) rows = payload;
  else if (payload && typeof payload === 'object' && Array.isArray(payload.response)) rows = payload.response;
  else if (payload && typeof payload === 'object' && Array.isArray(payload.rows)) rows = payload.rows;
  else if (payload && typeof payload === 'object' && Array.isArray(payload.data)) rows = payload.data;
  else throw new Error('TrafficStars: unexpected by-spot payload');

  return rows.map(r => ({
    spot_id: String(r?.spot_id ?? '').trim(),
    spot_name: String(r?.spot_name ?? ''),
    impressions: Math.max(0, Number(r?.impressions ?? 0) || 0),
    clicks: Math.max(0, Number(r?.clicks ?? 0) || 0),
    amount: Math.max(0, Number(r?.amount ?? 0) || 0),
    ecpm: Number(r?.ecpm ?? 0) || 0,
  }));
}

function extractCampaignInfo(card) {
  if (!card || typeof card !== 'object') throw new Error('TrafficStars: empty campaign card');
  const active = Boolean(card.active);
  const status = String(card.status ?? '');
  return {
    id: String(card.id ?? ''),
    name: String(card.name ?? ''),
    status,
    approved: String(card.approved ?? ''),
    active,
    is_running: active && !['paused', 'disabled', 'rejected'].includes(status),
    pricing_model: String(card.pricing_model ?? ''),
    price: Number(card.price ?? card.ecpm ?? 0) || 0,
    max_daily: Number(card.max_daily ?? 0) || 0,
    exclude_spots: Array.isArray(card.exclude_spots) ? card.exclude_spots.map(s => String(s).trim()).filter(Boolean) : [],
  };
}

async function refreshAccessToken(apiUrl, refreshToken, fetchImpl = fetch) {
  const base = String(apiUrl || DEFAULT_API_URL).replace(/\/+$/, '');
  const body = new URLSearchParams({ grant_type: 'refresh_token', refresh_token: String(refreshToken || '') });
  const res = await fetchImpl(`${base}/v1/auth/token`, {
    method: 'POST',
    headers: { 'content-type': 'application/x-www-form-urlencoded' },
    body: body.toString(),
    signal: AbortSignal.timeout(DEFAULT_TIMEOUT),
  });
  let data = null;
  try { data = await res.json(); } catch {}
  if (!res.ok || !data?.access_token) {
    throw new Error(`TrafficStars auth failed (${res.status}): ${data?.error_description || data?.error || 'no access_token'}`);
  }
  return {
    access_token: data.access_token,
    refresh_token: data.refresh_token || refreshToken,
    expires_in: Number(data.expires_in) || 86400,
    rotated: Boolean(data.refresh_token && data.refresh_token !== refreshToken),
  };
}

module.exports = {
  DEFAULT_API_URL,
  parseBySpotReport,
  extractCampaignInfo,
  refreshAccessToken,
};

'use strict';
// Пометка «подозрительный лид». Регистрация или продажа не удаляется, только помечается.
// Причины:
//   private_relay_vpn — клик через iCloud Private Relay или VPN/CDN-выход Cloudflare, Fastly, Akamai;
//   hosting           — организация или ISP клика совпадает с хостером (список фильтров Binom плюс Brightbox, F & W Networks, DediPath);
//   binom_datacenter  — Binom сам пометил клик как датацентр.
// /click/info не отдаёт флаг датацентра. Поэтому флаг берём из журнала кликов (колонка is_datacenter),
// если журнал его отдаёт. Если не отдаёт, датацентр определяем по организациям, которые Binom
// в отчёте по группировке datacenter относит только к «Datacenter».

const PRIVATE_RELAY = [
  'icloud private relay', 'private relay', 'cloudflare', 'fastly',
];

// Хостеры: короткие основы названий, сравнение по вхождению, без учёта регистра.
const HOSTING = [
  'amazon web services', 'amazon data services', 'amazon technologies', 'amazon.com, inc',
  'google cloud', 'microsoft corporation', 'microsoft azure', 'microsoft corp',
  'digitalocean', 'digital ocean', 'hetzner', 'ovh', 'linode', 'akamai connected cloud',
  'choopa', 'vultr', 'constant company', 'contabo', 'leaseweb', 'm247', 'alibaba', 'aliyun', 'ali cloud', 'alicloud',
  'tencent cloud', 'tencentcloud', 'tencent idc', 'tencent computer system', 'shenzhen tencent', 'shen zhen tencent',
  'oracle cloud', 'oracle corporation', 'scaleway', 'online sas', 'ionos', 'hostinger', 'datacamp',
  'cdn77', 'psychz', 'quadranet', 'colocrossing', 'colo crossing', 'yandex.cloud', 'yandex cloud',
  'opera software', 'opera norway',
  'brightbox', 'f & w networks', 'f&w networks', 'dedipath',
];

// Организации, которые Binom относит к датацентрам, но которые не хостинг и не Private Relay.
// Мобильных операторов и домашних провайдеров здесь нет.
const DATACENTER_ORGS = [
  'open infra', 'virtualplatform', 'vp wan', 'telegram messenger',
];

const norm = s => String(s || '').toLowerCase().replace(/\s+/g, ' ').trim();

function isPrivateRelay(isp, org) {
  const a = norm(isp), b = norm(org);
  if (PRIVATE_RELAY.some(n => a.includes(n) || b.includes(n))) return true;
  // Akamai Technologies — выход Private Relay. Akamai Connected Cloud (Linode) — хостинг, его сюда не берём.
  const akamai = s => s.includes('akamai') && !s.includes('akamai connected cloud');
  return akamai(a) || akamai(b);
}

function hostingMatch(isp, org) {
  const a = norm(isp), b = norm(org);
  return HOSTING.find(n => a.includes(n) || b.includes(n)) || null;
}

function datacenterOrg(isp, org) {
  const a = norm(isp), b = norm(org);
  return DATACENTER_ORGS.some(n => a.includes(n) || b.includes(n));
}

// info — ответ /public/api/v1/click/info/{click_id}. dcFlag — true/false из журнала кликов или null, если неизвестен.
function classifyLead(info, dcFlag = null) {
  const isp = info && info.isp, org = info && info.organization;
  if (isPrivateRelay(isp, org)) return { is_suspicious: true, suspicious_reason: 'private_relay_vpn' };
  if (hostingMatch(isp, org)) return { is_suspicious: true, suspicious_reason: 'hosting' };
  if (dcFlag === true || (dcFlag == null && datacenterOrg(isp, org))) return { is_suspicious: true, suspicious_reason: 'binom_datacenter' };
  return { is_suspicious: false, suspicious_reason: null };
}

function truthy(v) {
  if (v === true || v === 1) return true;
  if (v === false || v === 0) return false;
  const s = norm(v);
  if (['yes', 'true', '1', 'datacenter', 'да'].includes(s)) return true;
  if (['no', 'false', '0', 'not datacenter', 'нет', ''].includes(s)) return false;
  return null;
}

module.exports = { classifyLead, isPrivateRelay, hostingMatch, truthy, HOSTING, PRIVATE_RELAY, DATACENTER_ORGS };

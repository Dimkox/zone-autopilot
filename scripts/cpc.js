'use strict';
// Оплата за клик (CPC): чистые проверки для preflight. Здесь нет ни сети, ни .env, поэтому их можно тестировать.
// Модель оплаты кампании приходит из карточки сети: ReachEffect — selling_type (0 = CPC, 1 = CPM, остальное = CPA),
// Kadam — cpType (0 = CPC, 2 = CPM, 4 = CPA Target). В .env модель не задаётся.

const payModel = (network, card) => ({
  reacheffect: { 0: 'CPC', 1: 'CPM' },
  kadam: { 0: 'CPC', 2: 'CPM' },
})[network][String(card[network === 'reacheffect' ? 'selling_type' : 'cpType'])] || 'CPA';

// Ставка и потолок .env для модели оплаты кампании. Для CPC это *_BASE_CPC и *_MAX_CPC. Пустая ставка CPC откатывается
// к ставке сети из CPM-переменных; пустой потолок CPC значит, что потолка нет (из CPM он не подставляется: там другие единицы)
const PREFIX = { reacheffect: 'REACHEFFECT', kadam: 'KADAM' };
const num = v => (v === undefined || String(v).trim() === '' ? undefined : Number(v));
function bidSettings(env, network, model) {
  const p = PREFIX[network], cpc = model === 'CPC';
  const capName = cpc ? p + '_MAX_CPC' : p + '_MAX_CPM';
  let baseName = cpc ? p + '_BASE_CPC' : p + '_BASE_CPM';
  let base = num(env[baseName]);
  if (base === undefined) { baseName = p + '_BASE_CPM'; base = num(env[baseName]); }
  if (base === undefined) { baseName = 'BASE_CPM'; base = num(env[baseName]); }
  return { base, baseName, cap: num(env[capName]), capName };
}

// Проверки ставки кампании с оплатой за клик. Возвращает [уровень, текст]: НЕТ мешает запуску, ! — предупреждение, ок — справка.
// label — что именно ведёт автопилот («ставку за клик», «ставки площадок»); min — минимум ставки сети, если сеть его отдала
function bidChecks({ id, bid, settings, min, mode, daily, label }) {
  const out = [], { base, baseName, cap, capName } = settings;
  const r = +bid / +base;
  if (!(r >= 0.2 && r <= 5)) out.push(['НЕТ', `кампания ${id}: ставка ${bid} не похожа на ${baseName}=${base}. Впишите в .env ставку в долларах за клик`]);
  if (cap === undefined) out.push(['!', `кампания ${id}: ${capName} не задан. Без потолка ${label} не меняю`]);
  else if (!(cap >= +bid)) out.push(['НЕТ', `кампания ${id}: ${capName}=${cap} ниже нынешней ставки ${bid}. Поднимите потолок или оставьте его пустым`]);
  else if (mode !== 'auto') out.push(['ок', `${label} меняю только в режиме auto, сейчас ${mode}: решение будет только в отчёте`]);
  else if (!(daily > 0)) out.push(['!', `кампания ${id}: ${capName} задан, но дневного лимита в кабинете нет. Без него ${label} вверх не двигаю`]);
  else out.push(['ок', `${label} веду сам до ${cap}, дневной лимит ${daily}`]);
  if (min !== undefined && min !== null && !Number.isNaN(min)) {
    out.push(min > +bid ? ['!', `кампания ${id}: минимальная ставка сети ${min} выше нынешней ставки ${bid}`] : ['ок', `кампания ${id}: минимальная ставка сети ${min}`]);
  }
  return out;
}

module.exports = { payModel, bidSettings, bidChecks, num };

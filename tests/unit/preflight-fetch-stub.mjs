// Подставная сеть для scripts/preflight.js в тестах: ответы приходят из PREFLIGHT_STUB ({ "адрес": { status, body } }).
// Адрес совпадает целиком или до знака вопроса (параметры запроса не важны). Подключается флагом node --import.
// Адреса без заглушки дают ошибку сети: preflight печатает «НЕТ», тест её видит.
const stub = JSON.parse(process.env.PREFLIGHT_STUB || '{}');
globalThis.fetch = async (url, o = {}) => {
  const keys = Object.keys(stub).filter(k => String(url) === k || String(url).startsWith(k + '?')).sort((a, b) => b.length - a.length);
  if (!keys.length) throw new Error('нет заглушки для ' + url);
  return { status: stub[keys[0]].status ?? 200, json: async () => stub[keys[0]].body };
};

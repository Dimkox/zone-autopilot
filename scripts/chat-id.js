// Показывает номера чатов, где служебного бота запустили или куда его добавили. Токен не выводит.
const E = process.env;
(async () => {
  if (!E.TELEGRAM_BOT_TOKEN) { console.log('TELEGRAM_BOT_TOKEN в .env пуст'); process.exit(1); }
  let d, err; for (let i = 0; i < 3 && !d; i++) try { d = await (await fetch(`${E.TELEGRAM_API_URL}/bot${E.TELEGRAM_BOT_TOKEN}/getUpdates`, { signal: AbortSignal.timeout(20000) })).json(); } catch (e) { err = e.cause?.code || e.name; }
  if (!d) { console.log(`Telegram недоступен с этого сервера (${err}), 3 попытки. Повторите позже`); process.exit(1); }
  if (!d.ok) { console.log('Telegram ответил ошибкой:', d.description); process.exit(1); }
  const chats = new Map(); for (const u of d.result) { const c = (u.message || u.my_chat_member || u.channel_post)?.chat; if (c) chats.set(c.id, c.title || c.first_name || c.username || ''); }
  if (!chats.size) { console.log('Пусто: напишите боту любое сообщение и повторите'); process.exit(1); }
  for (const [id, name] of chats) console.log(`TELEGRAM_CHAT_ID=${id}   (${name})`);
})();

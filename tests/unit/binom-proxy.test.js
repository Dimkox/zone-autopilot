'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const http = require('node:http');
const net = require('node:net');
const binom = require('../../scripts/binom');

test('BINOM_PROXY routes Binom requests through proxy and fails closed', async () => {
  const previous = process.env.BINOM_PROXY;
  const seen = [];
  const proxy = http.createServer((req, res) => {
    seen.push({ url: req.url, key: req.headers['api-key'] });
    res.setHeader('content-type', 'application/json');
    res.end(JSON.stringify([{ id: 1855 }]));
  });
  await new Promise(r => proxy.listen(0, '127.0.0.1', r));
  try {
    process.env.BINOM_PROXY = 'http://127.0.0.1:' + proxy.address().port;
    const result = await binom.listCampaigns('http://tracker.invalid', 'test-key');
    assert.equal(result.ok, true);
    assert.deepEqual(seen, [{ url: 'http://tracker.invalid/public/api/v1/info/campaign', key: 'test-key' }]);

    let direct = 0;
    const origin = http.createServer((req, res) => { direct++; res.end('[]'); });
    await new Promise(r => origin.listen(0, '127.0.0.1', r));
    try {
      process.env.BINOM_PROXY = '';
      const base = 'http://127.0.0.1:' + origin.address().port;
      assert.equal((await binom.listCampaigns(base, 'test-key')).ok, true);
      assert.equal(direct, 1);

      proxy.removeAllListeners('request');
      proxy.on('request', (req, res) => { req.socket.destroy(); });
      process.env.BINOM_PROXY = 'http://127.0.0.1:' + proxy.address().port;
      await assert.rejects(binom.listCampaigns(base, 'test-key'));
      assert.equal(direct, 1);

      process.env.BINOM_PROXY = 'socks5://127.0.0.1:1080';
      await assert.rejects(binom.listCampaigns(base, 'test-key'), /BINOM_PROXY/);
      assert.equal(direct, 1);
    } finally {
      await new Promise(r => origin.close(r));
    }
  } finally {
    if (previous === undefined) delete process.env.BINOM_PROXY;
    else process.env.BINOM_PROXY = previous;
    proxy.closeAllConnections();
    await new Promise(r => proxy.close(r));
  }
});

test('BINOM_PROXY uses HTTPS CONNECT and honors timeout', async () => {
  const seen = [];
  const sockets = new Set();
  const proxy = net.createServer(s => {
    sockets.add(s);
    s.on('data', d => seen.push(d.toString()));
  });
  await new Promise(r => proxy.listen(0, '127.0.0.1', r));
  try {
    await assert.rejects(binom.binomRequest('https://tracker.invalid', 'test-key', '/info/campaign', {}, {
      proxy: 'http://127.0.0.1:' + proxy.address().port,
      timeoutMs: 100,
    }), { name: 'TimeoutError' });
    assert.match(seen.join(''), /^CONNECT tracker\.invalid:443 HTTP\/1\.1/);
    assert.equal(seen.join('').includes('test-key'), false);
  } finally {
    for (const s of sockets) s.destroy();
    await new Promise(r => proxy.close(r));
  }
});

test('n8n Binom requests use BINOM_PROXY while other workflows do not', () => {
  const fs = require('node:fs');
  const path = require('node:path');
  const dir = path.join(__dirname, '../../n8n/workflows');
  for (const name of fs.readdirSync(dir).filter(n => n.endsWith('.json'))) {
    const raw = fs.readFileSync(path.join(dir, name), 'utf8');
    if (name === '10-collect-binom.json') {
      const nodes = JSON.parse(raw).nodes.filter(n => n.type === 'n8n-nodes-base.httpRequest');
      assert.deepEqual(nodes.map(n => n.name).sort(), ['Журнал конверсий Binom', 'Зона лида', 'Отчёт по зонам Binom', 'Список кампаний Binom']);
      for (const n of nodes) assert.match(n.parameters.options.proxy, /BINOM_PROXY/);
    } else {
      assert.equal(raw.includes('BINOM_PROXY'), false, name);
    }
  }
});

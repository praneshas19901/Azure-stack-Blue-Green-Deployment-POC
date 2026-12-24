'use strict';

const test = require('node:test');
const assert = require('node:assert');
const http = require('node:http');
const net = require('node:net');
const { Cache } = require('../cache');
const { createHandler, guardStatus } = require('../handler');

const listen = (server) => new Promise((resolve) => {
  server.listen(0, '127.0.0.1', () => resolve(server.address().port));
});

// Redis stand-in for GET and SETEX. It sends each reply one byte at a time, so
// characters of more than one byte arrive in pieces.
function fakeRedis(password) {
  const store = new Map();
  return net.createServer((socket) => {
    let open = !password;
    socket.setNoDelay(true);
    socket.on('error', () => {});
    socket.on('data', async (data) => {
      let parts = data.toString('utf8').split('\r\n');
      if (parts[2] === 'AUTH') {
        open = parts[4] === password;
        socket.write(open ? '+OK\r\n' : '-WRONGPASS invalid password\r\n');
        parts = parts.slice(5);
        if (parts.length < 4) return;
      }
      let reply = '+OK\r\n';
      if (!open) {
        reply = '-NOAUTH Authentication required.\r\n';
      } else if (parts[2] === 'GET') {
        const value = store.get(parts[4]);
        reply = value === undefined ? '$-1\r\n' : `$${Buffer.byteLength(value)}\r\n${value}\r\n`;
      } else {
        store.set(parts[4], parts[8]);
      }
      for (const byte of Buffer.from(reply)) {
        socket.write(Buffer.from([byte]));
        await new Promise(setImmediate);
      }
    });
  });
}

async function serve(t, handler) {
  const server = http.createServer(handler);
  const port = await listen(server);
  t.after(() => server.close());
  return (path) => fetch(`http://127.0.0.1:${port}${path}`, { redirect: 'manual' });
}

const offline = { enabled: false, getOrSet: async (k, ttl, load) => ({ value: await load(), cache: 'BYPASS' }), describe: () => ({}) };

test('the cache returns text with multi-byte characters', async (t) => {
  const redis = fakeRedis();
  const cache = new Cache({ host: '127.0.0.1', port: await listen(redis), tls: false });
  t.after(() => { cache.enabled = false; cache._reset(); redis.close(); });
  cache.connect();
  await new Promise((resolve) => { cache.socket.once('connect', resolve); });

  const load = async () => ({ name: 'José ₹500 नमस्ते' });
  assert.equal((await cache.getOrSet('k', 60, load)).cache, 'MISS');
  const second = await cache.getOrSet('k', 60, load);
  assert.equal(second.cache, 'HIT');
  assert.deepEqual(second.value, await load());
  assert.equal(cache.stats.errors, 0);
});

test('the cache signs in with its password', async (t) => {
  const redis = fakeRedis('right');
  const port = await listen(redis);
  const open = (password) => {
    const cache = new Cache({ host: '127.0.0.1', port, tls: false, password });
    t.after(() => { cache.enabled = false; cache._reset(); });
    return cache.connect();
  };
  t.after(() => redis.close());

  const good = open('right');
  assert.equal((await good.getOrSet('a', 60, async () => 1)).cache, 'MISS');
  assert.equal((await good.getOrSet('a', 60, async () => 2)).cache, 'HIT');
  assert.deepEqual(await open('wrong').getOrSet('a', 60, async () => 3), { value: 3, cache: 'BYPASS' });
});

test('an unreachable cache is a BYPASS, not an error', async () => {
  const cache = new Cache({ host: '127.0.0.1', port: 1, tls: false });
  assert.deepEqual(await cache.getOrSet('k', 60, async () => 1), { value: 1, cache: 'BYPASS' });
});

test('/health shows color and version', async (t) => {
  const get = await serve(t, createHandler({ color: 'green', version: 'abc123', cache: offline, db: {} }));
  assert.deepEqual(await (await get('/health')).json(), { status: 'ok', color: 'green', version: 'abc123' });
});

test('pages are not stored by the CDN, and an unknown page is a 404', async (t) => {
  const get = await serve(t, createHandler({ cache: offline, db: {} }));
  const home = await get('/');
  assert.equal(home.status, 200);
  assert.equal(home.headers.get('cache-control'), 'no-store');
  assert.equal((await get('/nope')).status, 404);
});

test('a database error redirects to the error page', async (t) => {
  t.mock.method(console, 'error', () => {});
  const db = { host: 'x', info: async () => { throw new Error('down'); } };
  const res = await (await serve(t, createHandler({ cache: offline, db })))('/api/info');
  assert.equal(res.status, 302);
  assert.equal(res.headers.get('location'), '/error?code=500');
});

test('only 200, 401 and 404 pass the status rule', async (t) => {
  const get = await serve(t, (req, res) => {
    guardStatus('/x', res);
    res.writeHead(Number(req.url.slice(1)));
    res.write('part');
    res.end('body');
  });
  for (const code of [200, 401, 404]) {
    assert.equal((await get(`/${code}`)).status, code);
  }
  for (const code of [201, 301, 400, 403, 405, 429, 500, 503]) {
    const res = await get(`/${code}`);
    assert.equal(res.status, 302);
    assert.equal(res.headers.get('location'), `/error?code=${code}`);
    assert.equal(await res.text(), '');
  }
});

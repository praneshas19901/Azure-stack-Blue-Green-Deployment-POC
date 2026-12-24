'use strict';

const http = require('http');
const { createHandler } = require('./handler');
const { createCache } = require('./cache');
const { createDatabase } = require('./db');

const PORT = Number(process.env.PORT || 3000);

// The cache connects in the background and reconnects by itself. The website
// works without it.
const cache = createCache();
cache.connect();

// The database connects on the first query.
const db = createDatabase();

const server = http.createServer(createHandler({ cache, db }));

// Long, so the proxies in front close an idle connection first. If Node closes
// it, a proxy can send a request into it and return a 502.
server.keepAliveTimeout = 250000;
server.headersTimeout = 251000;

server.listen(PORT, '0.0.0.0', () => {
  console.log(`listening on ${PORT} as color=${process.env.COLOR || 'blue'} version=${process.env.APP_VERSION || 'dev'}`);
  if (cache.enabled) {
    console.log(`cache ${process.env.REDIS_TLS === 'true' ? 'tls' : 'tcp'}://${cache.host}:${cache.port}`);
  }
});

const shutdown = () => {
  server.close(async () => {
    await db.close().catch(() => {});
    process.exit(0);
  });
};
process.on('SIGTERM', shutdown);
process.on('SIGINT', shutdown);

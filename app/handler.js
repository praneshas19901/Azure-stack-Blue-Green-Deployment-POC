'use strict';

// Request handler for the website.
//
// Status rule: 200, 404 and 401 are sent to the user unchanged. Any other
// status is a redirect to the custom error page at /error.
//
// The maintenance page is NOT part of this rule. It is a manual switch at the
// gateway level (see scripts/maintenance.sh).
const fs = require('fs');
const path = require('path');
const os = require('os');
const { createCache } = require('./cache');
const { createDatabase } = require('./db');

const ALLOWED_STATUS = new Set([200, 404, 401]);
const ERROR_PATH = '/error';

// Paths that keep their real status code. The health checks of the gateway and of
// Front Door read /health, so a failure must stay a failure.
const STATUS_BYPASS = new Set(['/health']);

const ERROR_PAGE = fs.readFileSync(path.join(__dirname, 'error.html'), 'utf8');

// Wrap res.writeHead on this response. A status that is not allowed turns into
// a 302 to the error page, and the body is dropped.
function guardStatus(url, res) {
  if (STATUS_BYPASS.has(url) || url === ERROR_PATH) {
    return res;
  }

  const writeHead = res.writeHead.bind(res);
  const write = res.write.bind(res);
  const end = res.end.bind(res);
  let redirecting = false;

  res.writeHead = function (statusCode, ...rest) {
    if (ALLOWED_STATUS.has(statusCode)) {
      return writeHead(statusCode, ...rest);
    }
    redirecting = true;
    return writeHead(302, {
      location: `${ERROR_PATH}?code=${statusCode}`,
      'cache-control': 'no-store',
    });
  };

  res.write = function (...args) {
    return redirecting ? true : write(...args);
  };

  res.end = function (...args) {
    return redirecting ? end() : end(...args);
  };

  return res;
}

function page({ color, version, hostname, dbHost, siteName }) {
  return `<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>${siteName}</title>
  <style>
    :root { color-scheme: dark; }
    body { margin: 0; font-family: system-ui, sans-serif; background: #0b1220; color: #e6edf7; }
    main { max-width: 42rem; margin: 12vh auto; padding: 0 1.5rem; }
    h1 { font-size: 1.9rem; margin: 0 0 1rem; }
    p { line-height: 1.6; color: #a9b8d0; }
    dl { display: grid; grid-template-columns: 9rem 1fr; gap: .5rem 1rem; margin-top: 2rem; }
    dt { color: #7d8fa9; }
    dd { margin: 0; font-variant-numeric: tabular-nums; }
    .dot { display: inline-block; width: .6rem; height: .6rem; border-radius: 50%;
           background: ${color === 'green' ? '#34d399' : '#60a5fa'}; margin-right: .4rem; }
  </style>
</head>
<body>
  <main>
    <h1><span class="dot"></span>Node.js on Azure</h1>
    <p>This page is served from one of two regions. The load balancer sends
       traffic to the live color only.</p>
    <dl>
      <dt>Color</dt><dd>${color}</dd>
      <dt>Version</dt><dd>${version}</dd>
      <dt>Task</dt><dd>${hostname}</dd>
      <dt>Database</dt><dd>${dbHost}</dd>
    </dl>
  </main>
</body>
</html>`;
}

function createHandler(options = {}) {
  const color = options.color || process.env.COLOR || 'blue';
  const version = options.version || process.env.APP_VERSION || 'dev';
  const siteName = options.siteName || process.env.SITE_NAME || 'Node.js on Azure';
  const hostname = options.hostname || os.hostname();
  const region = process.env.REGION || null;
  const cacheTtl = Number(options.cacheTtl || process.env.CACHE_TTL_SECONDS || 30);
  const cache = options.cache || createCache();
  const db = options.db || createDatabase();
  const dbHost = db.host || 'not-configured';

  async function route(req, res) {
    const url = (req.url || '/').split('?')[0];
    guardStatus(url, res);

    if (url === '/health') {
      res.writeHead(200, { 'content-type': 'application/json', 'cache-control': 'no-store' });
      res.end(JSON.stringify({ status: 'ok', color, version }));
      return;
    }

    // Cached read: the PostgreSQL query runs only on a cache miss. The X-Cache
    // header shows HIT, MISS or BYPASS. A database error becomes a 500, so the
    // user gets the error page.
    if (url === '/api/info') {
      const result = await cache.getOrSet(`info:${color}:${version}`, cacheTtl, async () => ({
        color,
        version,
        region,
        database: await db.info(),
      }));

      res.writeHead(200, {
        'content-type': 'application/json',
        'cache-control': 'no-store',
        'x-cache': result.cache,
      });
      res.end(JSON.stringify({ ...result.value, hostname, cache: result.cache }));
      return;
    }

    if (url === '/api/cache') {
      res.writeHead(200, { 'content-type': 'application/json', 'cache-control': 'no-store' });
      res.end(JSON.stringify(cache.describe()));
      return;
    }

    if (url === '/error') {
      res.writeHead(200, { 'content-type': 'text/html; charset=utf-8', 'cache-control': 'no-store' });
      res.end(ERROR_PAGE);
      return;
    }

    if (url === '/' || url === '/index.html') {
      // The page shows the live color, so Front Door must not keep it after a
      // switch or while the maintenance page is on.
      res.writeHead(200, { 'content-type': 'text/html; charset=utf-8', 'cache-control': 'no-store' });
      res.end(page({ color, version, hostname, dbHost, siteName }));
      return;
    }

    res.writeHead(404, { 'content-type': 'application/json', 'cache-control': 'no-store' });
    res.end(JSON.stringify({ error: 'not found' }));
  }

  return async function handler(req, res) {
    try {
      await route(req, res);
    } catch (err) {
      console.error('request failed', err);
      if (!res.headersSent) {
        res.writeHead(500, { 'content-type': 'application/json' });
      }
      res.end(JSON.stringify({ error: 'internal error' }));
    }
  };
}

module.exports = { createHandler, guardStatus, ALLOWED_STATUS, ERROR_PATH };

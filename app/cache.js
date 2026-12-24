'use strict';

// Small Redis client (RESP protocol). No dependency, so the image stays small.
//
// The cache is optional and must never stop the website:
//   - empty REDIS_HOST, or a socket error, sends every call to the loader
//   - a cache timeout is 1 second, then the loader runs
//   - the socket reconnects with backoff
const net = require('net');
const tls = require('tls');

const DEFAULT_TIMEOUT_MS = 1000;
const MIN_RECONNECT_MS = 500;
const MAX_RECONNECT_MS = 30000;
const CRLF = Buffer.from('\r\n');
const EMPTY = Buffer.alloc(0);

function encode(args) {
  let out = `*${args.length}\r\n`;
  for (const arg of args) {
    const value = String(arg);
    out += `$${Buffer.byteLength(value)}\r\n${value}\r\n`;
  }
  return out;
}

class Cache {
  constructor(options = {}) {
    this.host = options.host !== undefined ? options.host : process.env.REDIS_HOST || '';
    this.port = Number(options.port || process.env.REDIS_PORT || 6379);
    this.useTls = (options.tls !== undefined ? options.tls : process.env.REDIS_TLS === 'true');
    this.verifyTls = process.env.REDIS_TLS_VERIFY !== 'false';
    this.password = options.password !== undefined ? options.password : process.env.REDIS_PASSWORD || '';
    this.keyPrefix = options.keyPrefix || process.env.REDIS_KEY_PREFIX || 'webapp:';
    this.timeoutMs = Number(options.timeoutMs || process.env.REDIS_TIMEOUT_MS || DEFAULT_TIMEOUT_MS);
    this.reconnectDelay = MIN_RECONNECT_MS;

    this.enabled = Boolean(this.host);
    this.socket = null;
    // Raw bytes. Redis gives lengths in bytes, and one character can be more
    // than one byte, so the text is decoded only when a reply is complete.
    this.buffer = EMPTY;
    this.pending = [];
    this.reconnectTimer = null;
    this.stats = { hits: 0, misses: 0, bypass: 0, errors: 0, sets: 0 };
  }

  connect() {
    if (!this.enabled || this.socket) {
      return this;
    }

    const socket = this.useTls
      ? tls.connect({
        host: this.host,
        port: this.port,
        servername: this.host,
        rejectUnauthorized: this.verifyTls,
      })
      : net.connect({ host: this.host, port: this.port });

    socket.setNoDelay(true);
    socket.on('connect', () => {
      this.reconnectDelay = MIN_RECONNECT_MS;
    });
    socket.on('data', (chunk) => this._onData(chunk));
    socket.on('error', () => this._reset());
    socket.on('close', () => this._reset());

    this.socket = socket;

    // Must be the first command of every connection. A wrong password drops the
    // connection, and the reads go to the loader.
    if (this.password) {
      this.command(['AUTH', this.password]).catch(() => this._reset());
    }
    return this;
  }

  _reset() {
    for (const entry of this.pending) {
      clearTimeout(entry.timer);
      entry.reject(new Error('cache unavailable'));
    }
    this.pending = [];
    this.buffer = EMPTY;

    if (this.socket) {
      this.socket.removeAllListeners();
      this.socket.destroy();
      this.socket = null;
    }

    if (this.enabled && !this.reconnectTimer) {
      this.reconnectTimer = setTimeout(() => {
        this.reconnectTimer = null;
        this.connect();
      }, this.reconnectDelay);
      if (this.reconnectTimer.unref) {
        this.reconnectTimer.unref();
      }
      this.reconnectDelay = Math.min(this.reconnectDelay * 2, MAX_RECONNECT_MS);
    }
  }

  _onData(chunk) {
    this.buffer = Buffer.concat([this.buffer, chunk]);

    while (this.pending.length) {
      const reply = this._parse();
      if (!reply) {
        return;
      }
      this.buffer = this.buffer.subarray(reply.consumed);
      const entry = this.pending.shift();
      clearTimeout(entry.timer);
      if (reply.error) {
        this.stats.errors += 1;
        entry.reject(new Error(reply.error));
      } else {
        entry.resolve(reply.value);
      }
    }
  }

  _parse() {
    const end = this.buffer.indexOf(CRLF);
    if (end < 0) {
      return null;
    }

    const line = this.buffer.toString('utf8', 0, end);
    const type = line[0];
    const rest = line.slice(1);

    if (type === '+') {
      return { value: rest, consumed: end + 2 };
    }
    if (type === '-') {
      return { error: rest, consumed: end + 2 };
    }
    if (type === ':') {
      return { value: Number(rest), consumed: end + 2 };
    }
    if (type === '$') {
      const length = Number(rest);
      if (length < 0) {
        return { value: null, consumed: end + 2 };
      }
      const start = end + 2;
      if (this.buffer.length < start + length + 2) {
        return null;
      }
      return { value: this.buffer.toString('utf8', start, start + length), consumed: start + length + 2 };
    }

    // The stream is out of step. Drop the connection and every waiting call.
    this._reset();
    return null;
  }

  command(args) {
    return new Promise((resolve, reject) => {
      if (!this.socket || this.socket.destroyed) {
        reject(new Error('cache not connected'));
        return;
      }

      const entry = { resolve, reject, timer: null };
      entry.timer = setTimeout(() => this._reset(), this.timeoutMs);
      if (entry.timer.unref) {
        entry.timer.unref();
      }

      this.pending.push(entry);
      this.socket.write(encode(args));
    });
  }

  async get(key) {
    const reply = await this.command(['GET', key]);
    return typeof reply === 'string' ? reply : null;
  }

  async set(key, value, ttlSeconds) {
    const ttl = Number(ttlSeconds) > 0 ? Number(ttlSeconds) : 0;
    const reply = ttl > 0
      ? await this.command(['SETEX', key, ttl, value])
      : await this.command(['SET', key, value]);
    if (reply === 'OK') {
      this.stats.sets += 1;
      return true;
    }
    return false;
  }

  // Cached read. loader() runs on a miss or when the cache is unavailable.
  // The result has cache = HIT, MISS or BYPASS.
  async getOrSet(key, ttlSeconds, loader) {
    const fullKey = `${this.keyPrefix}${key}`;

    if (!this.enabled) {
      this.stats.bypass += 1;
      return { value: await loader(), cache: 'BYPASS' };
    }

    let available = true;
    try {
      const hit = await this.get(fullKey);
      if (hit !== null) {
        this.stats.hits += 1;
        return { value: JSON.parse(hit), cache: 'HIT' };
      }
    } catch {
      this.stats.errors += 1;
      available = false;
    }

    const value = await loader();
    if (!available) {
      this.stats.bypass += 1;
      return { value, cache: 'BYPASS' };
    }
    this.stats.misses += 1;

    try {
      await this.set(fullKey, JSON.stringify(value), ttlSeconds);
    } catch {
      this.stats.errors += 1;
    }

    return { value, cache: 'MISS' };
  }

  describe() {
    return {
      enabled: this.enabled,
      connected: Boolean(this.socket && !this.socket.destroyed),
      host: this.host || null,
      port: this.enabled ? this.port : null,
      tls: this.useTls,
      ...this.stats,
    };
  }
}

function createCache(options = {}) {
  return new Cache(options);
}

module.exports = { Cache, createCache };

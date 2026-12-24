'use strict';

// PostgreSQL access. Reads use the server of the local region. Writes use the
// writer name, which Azure moves after a promotion.
const { Pool } = require('pg');

// The servers have certificates of public authorities that Node.js knows.
function sslOptions() {
  return process.env.DB_SSL === 'false' ? false : { rejectUnauthorized: true };
}

class Database {
  constructor(options = {}) {
    this.readerHost = options.readerHost || process.env.DB_READER_HOST || '';
    this.writerHost = options.writerHost || process.env.DB_WRITER_HOST || this.readerHost;
    this.host = this.readerHost;
    this.pools = new Map();
  }

  _pool(host) {
    if (!host) {
      throw new Error('database is not configured');
    }
    if (!this.pools.has(host)) {
      const pool = new Pool({
        host,
        port: Number(process.env.DB_PORT || 5432),
        database: process.env.DB_NAME || 'appdb',
        user: process.env.DB_USER,
        password: process.env.DB_PASSWORD,
        ssl: sslOptions(),
        max: 5,
        connectionTimeoutMillis: 3000,
        query_timeout: 5000,
        idleTimeoutMillis: 30000,
      });
      // An idle connection breaks during a failover. The pool replaces it.
      // Without this listener the process would stop.
      pool.on('error', (err) => console.error('database connection lost', err.message));
      this.pools.set(host, pool);
    }
    return this.pools.get(host);
  }

  read(text, params) {
    return this._pool(this.readerHost).query(text, params);
  }

  write(text, params) {
    return this._pool(this.writerHost).query(text, params);
  }

  async info() {
    if (!this.host) {
      return { host: 'not-configured' };
    }
    const { rows } = await this.read('SELECT current_database() AS name, now() AS time');
    return { host: this.host, name: rows[0].name, time: rows[0].time };
  }

  async close() {
    await Promise.all([...this.pools.values()].map((pool) => pool.end()));
    this.pools.clear();
  }
}

function createDatabase(options = {}) {
  return new Database(options);
}

module.exports = { Database, createDatabase };

FROM node:24-alpine

# The pipeline sets the version. /health shows it, and the smoke tests check it.
ARG APP_VERSION=dev

ENV NODE_ENV=production \
    PORT=3000 \
    APP_VERSION=${APP_VERSION}

WORKDIR /app

COPY package.json package-lock.json ./
RUN npm ci --omit=dev && npm cache clean --force

COPY server.js handler.js cache.js db.js error.html ./

# Run as the non-root user that ships with the Node image.
USER node

EXPOSE 3000

HEALTHCHECK --interval=15s --timeout=5s --start-period=15s --retries=3 \
  CMD wget -q -O - http://127.0.0.1:3000/health || exit 1

CMD ["node", "server.js"]

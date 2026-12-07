# syntax=docker/dockerfile:1.7
ARG NODE_IMAGE=node:22.23.5-alpine
ARG ALPINE_MIRROR=dl-cdn.alpinelinux.org
ARG NPM_REGISTRY=https://registry.npmjs.org/
ARG APP_VERSION=unknown

FROM ${NODE_IMAGE} AS base
ARG ALPINE_MIRROR
WORKDIR /app

# Use the official Alpine mirror by default. A repository variable/build arg can
# override it for environments that require a regional mirror.
RUN if [ "$ALPINE_MIRROR" != "dl-cdn.alpinelinux.org" ]; then \
      sed -i "s|dl-cdn.alpinelinux.org|${ALPINE_MIRROR}|g" /etc/apk/repositories; \
    fi

# Runtime npm is rebuilt here. The npm bundled with the Node image ships
# vulnerable transitive packages (tar, glob, minimatch, brace-expansion, ...).
# npm 12.2.3 clears most of them; the rest are replaced with their fixed
# releases. npm's call sites use the tar 7 stream API, so tar 8 is wrapped by
# the compatibility facade in docker/npm/tar.
FROM ${NODE_IMAGE} AS npm-hardened
ARG NPM_REGISTRY

COPY docker/npm/tar /tmp/tar-facade
RUN --mount=type=cache,target=/root/.npm \
    set -eux; \
    npm install -g npm@12.2.3 --no-audit --no-fund --registry="${NPM_REGISTRY}"; \
    NM=/usr/local/lib/node_modules/npm/node_modules; \
    mkdir -p /tmp/stage && cd /tmp/stage; \
    printf '{"name":"npm-hardened","private":true,"dependencies":{"glob":"14.0.8","minimatch":"11.0.10","tar":"8.1.4"}}\n' > package.json; \
    npm install --ignore-scripts --no-audit --no-fund --registry="${NPM_REGISTRY}"; \
    mv node_modules/tar /tmp/tar8; \
    rm -rf node_modules/.package-lock.json node_modules/.bin; \
    rm -rf "$NM/tar"; \
    mkdir -p "$NM/tar/node_modules"; \
    mv /tmp/tar8 "$NM/tar/node_modules/tar8"; \
    cp /tmp/tar-facade/index.js /tmp/tar-facade/package.json "$NM/tar/"; \
    cp -a node_modules/. "$NM/"; \
    rm -rf /tmp/stage /tmp/tar-facade

# Gate: the CLI still works, and no bundled package is below its fixed version.
RUN set -eux; \
    npm --version; \
    node -e ' \
      const fs = require("fs"), path = require("path"); \
      const NM = "/usr/local/lib/node_modules/npm/node_modules"; \
      const min = { "cross-spawn": "7.1.1", "brace-expansion": "5.0.12", "pacote": "21.5.1", \
        "sigstore": "4.1.1", "@sigstore/core": "3.2.1", "tar": "8.0.2", "glob": "14.0.6", \
        "minimatch": "11.0.8", "picomatch": "4.0.4", "postcss-selector-parser": "7.1.6", \
        "ip-address": "10.7.4" }; \
      const gte = (a, b) => { const x = a.split(".").map(Number), y = b.split(".").map(Number); \
        for (let i = 0; i < 3; i++) if (x[i] !== y[i]) return x[i] > y[i]; return true }; \
      const bad = []; \
      (function walk (d) { for (const e of fs.readdirSync(d, { withFileTypes: true })) { \
        const p = path.join(d, e.name); \
        if (e.isDirectory()) { walk(p); continue } \
        if (e.name !== "package.json") continue; \
        let j; try { j = JSON.parse(fs.readFileSync(p, "utf8")) } catch { continue } \
        if (j.name in min && !gte(j.version, min[j.name])) bad.push(j.name + "@" + j.version + " " + p) \
      } })(NM); \
      if (bad.length) { console.error("vulnerable npm bundles:\n" + bad.join("\n")); process.exit(1) } \
      console.log("npm bundle versions ok")'; \
    mkdir -p /tmp/smoke && cd /tmp/smoke && npm init -y >/dev/null; \
    npm install --no-save --ignore-scripts --no-audit --no-fund is-odd; \
    npm ls --depth=0; \
    npm pack is-odd; \
    npm diff --diff=is-odd@3.0.1 --diff=is-odd@3.0.0 >/dev/null; \
    npm help-search install >/dev/null; \
    mkdir -p /tmp/smoke/local && cd /tmp/smoke/local; \
    printf '{"name":"gate-local","version":"1.0.0"}\n' > package.json; \
    echo x > file.txt; \
    npm pack . >/dev/null; \
    test -s gate-local-1.0.0.tgz; \
    rm -rf /tmp/smoke

FROM base AS builder
ARG NPM_REGISTRY

RUN apk add --no-cache python3 make g++ linux-headers

COPY package.json ./
RUN --mount=type=cache,target=/root/.npm \
    npm install \
      --registry="${NPM_REGISTRY}" \
      --fetch-retries=5 \
      --fetch-retry-factor=2 \
      --fetch-retry-mintimeout=10000 \
      --fetch-retry-maxtimeout=120000 \
      --fetch-timeout=300000

COPY . ./
ENV NEXT_TELEMETRY_DISABLED=1
RUN npm run build

# https://github.com/decolua/9router/issues/5245
# wreq-js and playwright-core are lazy runtime dependencies (loaded by
# lazyRuntime.js via createRequire). Next standalone tracing does not include
# them, so OpenCode Free fails with HTTP 502 ("resolve is undefined").
# Install them (with their native bindings/transitive deps) in an isolated dir
# so the runner stage can copy them into /app/node_modules.
RUN --mount=type=cache,target=/root/.npm \
    mkdir -p /opt/lazy-runtime && cd /opt/lazy-runtime && \
    npm init -y >/dev/null && \
    npm install --no-save \
      --registry="${NPM_REGISTRY}" \
      --fetch-retries=5 \
      --fetch-retry-factor=2 \
      --fetch-retry-mintimeout=10000 \
      --fetch-retry-maxtimeout=120000 \
      --fetch-timeout=300000 \
      wreq-js playwright-core

FROM ${NODE_IMAGE} AS runner
ARG ALPINE_MIRROR
ARG APP_VERSION
WORKDIR /app

# Replace the stock npm (its bundled deps carry the CVEs) with the hardened
# copy. The directory is removed first so no stale bundled package survives.
RUN rm -rf /usr/local/lib/node_modules/npm
COPY --from=npm-hardened /usr/local/lib/node_modules/npm /usr/local/lib/node_modules/npm

RUN if [ "$ALPINE_MIRROR" != "dl-cdn.alpinelinux.org" ]; then \
      sed -i "s|dl-cdn.alpinelinux.org|${ALPINE_MIRROR}|g" /etc/apk/repositories; \
    fi

LABEL org.opencontainers.image.title="9router" \
      org.opencontainers.image.version="${APP_VERSION}"

ENV NODE_ENV=production
ENV PORT=20128
ENV HOSTNAME=0.0.0.0
ENV NEXT_TELEMETRY_DISABLED=1
ENV DATA_DIR=/app/data

COPY --from=builder /app/public ./public
COPY --from=builder /app/.next/static ./.next/static
COPY --from=builder /app/.next/standalone ./
COPY --from=builder /app/custom-server.js ./custom-server.js
COPY --from=builder /app/open-sse ./open-sse
# Next file tracing can omit sibling files; MITM runs server.js as a separate process.
COPY --from=builder /app/src/mitm ./src/mitm
# Standalone node_modules may omit deps only required by the MITM child process.
COPY --from=builder /app/node_modules/node-forge ./node_modules/node-forge
# Ensure `next` is available at runtime in case tracing did not include it.
COPY --from=builder /app/node_modules/next ./node_modules/next
# sql.js loads dist/sql-wasm.wasm by path at runtime; tracing only follows JS imports,
# so the last-resort DB driver would abort with ENOENT on the missing binary.
COPY --from=builder /app/node_modules/sql.js ./node_modules/sql.js
# node-machine-id is createRequire-loaded at runtime; tracing omits it.
COPY --from=builder /app/node_modules/node-machine-id ./node_modules/node-machine-id
# wreq-js + playwright-core (and deps) are lazy-loaded at runtime and omitted by
# tracing. See https://github.com/decolua/9router/issues/5245
COPY --from=builder /opt/lazy-runtime/node_modules/. ./node_modules/

RUN mkdir -p /app/data && chown -R node:node /app && \
  mkdir -p /app/data-home && chown node:node /app/data-home && \
  ln -sf /app/data-home /root/.9router 2>/dev/null || true

# Avoid a full distribution upgrade in the runtime image. It makes builds less
# reproducible and is unrelated to installing the runtime entrypoint helper.
RUN apk add --no-cache su-exec ffmpeg && \
  printf '#!/bin/sh\nchown -R node:node /app/data /app/data-home 2>/dev/null\nexec su-exec node "$@"\n' > /entrypoint.sh && \
  chmod +x /entrypoint.sh

EXPOSE 20128

ENTRYPOINT ["/entrypoint.sh"]
CMD ["node", "custom-server.js"]

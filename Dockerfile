# syntax=docker/dockerfile:1

# LearnHarness web server in a container.
# Build natively on the target architecture (arm64 dev box): do not pin
# --platform, so npm ci installs the matching native optional deps
# (canvas, resvg, sherpa-onnx-linux-arm64) for node:26-bookworm-slim.

ARG NODE_VERSION=26

# ── Build: the same commands as CI and docs/development.md ──────────────────
FROM node:${NODE_VERSION}-bookworm-slim AS build
WORKDIR /src
ENV NEXT_TELEMETRY_DISABLED=1 \
	# Electron is a devDependency for the desktop shell. The server build
	# never launches it, so skip its binary download.
	ELECTRON_SKIP_BINARY_DOWNLOAD=1

COPY package.json package-lock.json ./
RUN --mount=type=cache,target=/root/.npm npm ci

COPY . .
RUN --mount=type=cache,target=/root/.npm npm run plugins:setup
# Offline provider-runtime gate runs against the freshly traced standalone
# BEFORE build-server.mjs curates it (the order used by desktop:dist in
# package.json). build-server.mjs completes the standalone payload and
# refuses one that contains learning data or credentials. Sherpa dictation
# assets are kept: no stripping here, and the guard in build-server.mjs is
# left untouched.
RUN npm run build && node scripts/smoke-provider-runtime.mjs && node scripts/build-server.mjs

# ── Runtime: standalone server only, plus Chromium/python for plugins ───────
FROM node:${NODE_VERSION}-bookworm-slim AS runtime

# python3: coding-questions ships as an upstream core plugin and runs
# learner submissions/tests through a python3 program; the skills' reader
# scripts also call python3. fonts: Chromium/demo rendering.
RUN apt-get update \
	&& apt-get install -y --no-install-recommends ca-certificates chromium python3 fonts-dejavu-core fonts-liberation \
	&& rm -rf /var/lib/apt/lists/*

ENV NODE_ENV=production \
	NEXT_TELEMETRY_DISABLED=1 \
	# Listen on the container's interfaces; nothing is published on the
	# host (compose.yaml): reachability is via the tunnel sidecar only.
	HOSTNAME=0.0.0.0 \
	PORT=3000 \
	LH_DATA_DIR=/var/lib/learnharness/data \
	LH_AUTH_FILE=/var/lib/learnharness/auth.json \
	CHROME_PATH=/usr/bin/chromium \
	# Chromium needs writable config and cache directories, including when
	# the root filesystem is read-only (compose.yaml).
	XDG_CONFIG_HOME=/tmp/.config \
	XDG_CACHE_HOME=/tmp/.cache

WORKDIR /app
COPY --from=build --chown=node:node /src/.next/standalone ./

# Created with the runtime user's ownership so new volumes inherit it.
RUN install -d -o node -g node -m 0700 /var/lib/learnharness

USER node
VOLUME ["/var/lib/learnharness"]
EXPOSE 3000

HEALTHCHECK --interval=30s --timeout=5s --start-period=30s --retries=3 \
	CMD ["node", "-e", "fetch('http://127.0.0.1:' + (process.env.PORT || 3000) + '/api/search').then((r) => process.exit(r.ok ? 0 : 1), () => process.exit(1))"]

CMD ["node", "server.js"]

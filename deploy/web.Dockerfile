# syntax=docker/dockerfile:1.7
# Multi-stage build for the Argus React/Vite web app.
#
# This image renders runtime configuration into `/config.js` at
# container start (see `deploy/web.entrypoint.sh`), so a single image
# can be retargeted across environments by setting `ARGUS_API_URL` /
# `ARGUS_WS_URL` env vars on the container — no rebuild required.
#
# The build-time `VITE_API_URL` / `VITE_WS_URL` args are still
# supported as a fallback for users who want a fully self-contained
# image with no entrypoint behaviour. The runtime values win when both
# are present (see `apps/web/src/lib/host.ts`).

# ── Stage 1: install deps ─────────────────────────────────────────────
FROM node:24-alpine AS deps
# Install pnpm via npm (not corepack) with a BuildKit cache on npm's
# download cache so cold rebuilds reuse the pnpm tarball instead of
# refetching it. corepack's content-addressed cache can't be preserved
# by cache mounts, which is why we use npm here.
RUN --mount=type=cache,id=npm,target=/root/.npm \
    npm install -g pnpm@10.33.0
WORKDIR /repo

COPY pnpm-lock.yaml pnpm-workspace.yaml package.json turbo.json tsconfig.base.json ./
COPY apps/server/package.json ./apps/server/
COPY apps/web/package.json ./apps/web/
COPY packages/shared-types/package.json ./packages/shared-types/
COPY patches ./patches

RUN --mount=type=cache,id=pnpm,target=/root/.local/share/pnpm/store \
    pnpm install --frozen-lockfile

# ── Stage 2: build the SPA ────────────────────────────────────────────
FROM deps AS builder
COPY packages/shared-types ./packages/shared-types
COPY apps/web ./apps/web

# Build args are passed through Vite's `import.meta.env.VITE_*`. Empty
# strings are the default and the recommended setting — leave the
# bundle untouched and let the entrypoint inject runtime config.
ARG VITE_API_URL=""
ARG VITE_WS_URL=""
ENV VITE_API_URL=$VITE_API_URL
ENV VITE_WS_URL=$VITE_WS_URL

RUN pnpm --filter @argus/shared-types build \
 && pnpm --filter @argus/web build

# ── Stage 3: nginx static-serve ───────────────────────────────────────
FROM nginx:alpine AS runtime
COPY deploy/web.nginx.conf /etc/nginx/conf.d/default.conf
COPY --from=builder /repo/apps/web/dist /usr/share/nginx/html

# nginx:alpine's stock entrypoint sources every executable script under
# /docker-entrypoint.d/ before exec'ing nginx, which is the cleanest
# hook point. Numeric prefix orders us after the official 15-/20-/30-
# scripts (resolver env, env templating, worker tuning) so we don't
# fight them.
#
# The stock 10-listen-on-ipv6-by-default.sh is removed. It only ever
# patches `listen [::]:80` into the PACKAGED default.conf, which we
# overwrite above, so for us it is a guaranteed no-op — yet it still
# runs `apk manifest nginx` to checksum the file before concluding
# that, and a real deployment has been seen stalling at this script
# on container start. Dropping it removes the stall without changing
# what nginx binds (IPv4 :80 only, as before). If IPv6 listening is
# ever needed, add `listen [::]:80;` to web.nginx.conf directly
# rather than reinstating this script.
COPY deploy/web.entrypoint.sh /docker-entrypoint.d/40-argus-runtime-config.sh
RUN chmod +x /docker-entrypoint.d/40-argus-runtime-config.sh \
 && rm -f /docker-entrypoint.d/10-listen-on-ipv6-by-default.sh

# The nginx:alpine base can lag Alpine's security fixes: in Oct 2026 it
# still carried brotli-libs 1.2.0 and curl 8.22 after Alpine v3.24 had
# fixed both. This moves only Alpine's own packages. nginx and its
# modules come from nginx.org, whose repo the base doesn't keep, and
# /etc/apk/world pins them to exact versions. Keep this last in the
# stage: BuildKit reuses a cached RUN layer while its inputs are
# unchanged, so here it reruns whenever the SPA changes, where right
# after FROM it would stay cached for as long as the base digest held.
RUN apk upgrade --no-cache

EXPOSE 80

ARG NODE_RUNTIME_IMAGE=ghcr.io/hivemagnus/hive-node-runtime:26.15.0-1@sha256:c552e2e4c18ebaffe176d2baf6e1fc8165b8e327161f5595949b374f764b10c5
# Hive Registry: the per-installation install catalog and lookup API.
# Build with services/hive-registry as the context. Runs under any non-root UID the
# release manifest selects, with a read-only root filesystem; only /data is written.
FROM node:26.15.0-bookworm-slim@sha256:4a5807762790d6e489c993634938788d597859e636be4c5219f4f3690119ba2f AS builder
WORKDIR /build
COPY package.json package-lock.json tsconfig.json ./
COPY src ./src
RUN npm ci --ignore-scripts --no-audit --no-fund \
 && npx tsc -p tsconfig.json \
 && rm -f dist/*.test.js \
 && npm prune --omit=dev --ignore-scripts --no-audit --no-fund

FROM ${NODE_RUNTIME_IMAGE}
USER root
ENV NODE_ENV=production
WORKDIR /app
COPY --from=builder --chmod=0644 /build/package.json /app/package.json
COPY --from=builder /build/node_modules /app/node_modules
COPY --from=builder /build/dist /app/dist
RUN mkdir -p /data && chown 1000:1000 /data
USER 1000:1000
VOLUME ["/data"]
HEALTHCHECK --interval=5s --timeout=4s --start-period=5s --retries=24 CMD ["node", "/app/dist/cli.js", "health"]
CMD ["node", "--disable-warning=ExperimentalWarning", "/app/dist/server.js"]

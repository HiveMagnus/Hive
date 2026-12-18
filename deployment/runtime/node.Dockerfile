# Shared glibc runtime: patched distribution packages and no npm build tooling.
# Keep apk metadata for independent inventory and vulnerability scanning.
FROM node:26.15.1-bookworm-slim@sha256:7aca44a7e957ff8170d0ea1fcfdc4c5828cd31927abd829007d4e5b668ad207e AS node
FROM cgr.dev/chainguard/wolfi-base@sha256:bfabb3bc945076de490603cd5bd0592c5cc1ae32b5f98450816754a08bd0ab3b
# The distribution package can lag a Node security release. Copy only the official
# binary, retaining the hardened glibc userspace and no package-manager tooling.
# OpenSSL 4.0.4-r0 fixes CVE-2026-107494 and CVE-2026-124709; the explicit versions fail the build if it is missing.
RUN apk add --no-cache openssl libssl3 libcrypto3 'openssl-4.0>=4.0.4-r0' 'openssl-4.0-libssl>=4.0.4-r0' 'openssl-4.0-libcrypto>=4.0.4-r0' flock bash gzip ca-certificates libstdc++ libatomic && addgroup -g 1000 node && adduser -D -u 1000 -G node node
COPY --from=node /usr/local/bin/node /usr/local/bin/node
COPY --from=node /usr/local/LICENSE /usr/share/licenses/node/LICENSE
RUN test "$(node --version)" = v26.15.1
# Scanner feeds do not identify SQLite embedded in Node; execute it explicitly.
RUN node -e "const {DatabaseSync}=require('node:sqlite');const db=new DatabaseSync(':memory:');const v=db.prepare('select sqlite_version() v').get().v.split('.').map(Number);if(v[0]<3||(v[0]===3&&v[1]<54))throw Error('Unpatched embedded SQLite');db.close()"
ENV NODE_ENV=production
USER 1000:1000
ENTRYPOINT []
CMD ["node"]

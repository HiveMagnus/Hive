# Reuse the official glibc Redis binaries and modules at the same Redis version.
# The suite runs as its configured non-root owner with the existing /data mount.
ARG REDIS_IMAGE=redis:8.2.12-bookworm@sha256:b5f8ef9acac81e0c2fde20f83f69e9c7dc6491f9a8e21c1f7e2cad20605edfa3
FROM ${REDIS_IMAGE} AS upstream
FROM ghcr.io/hivemagnus/wolfi-base@sha256:08fde33c72c0d405d41a7176291e445d12572ce9adc8fe494aa0be6e92f826a5
# The official binaries use the OpenSSL 3 ABI. Require the patched Wolfi packages.
RUN apk upgrade --no-cache \
  && apk add --no-cache bash ca-certificates libstdc++ libatomic \
    'glibc-2.44>=2.44-r38' \
    'openssl-3.6-libssl>=3.6.5-r7' 'openssl-3.6-libcrypto>=3.6.5-r7' \
  && mkdir -p /data && chown 999:999 /data
COPY --from=upstream /usr/local/bin/redis-* /usr/local/bin/
COPY --from=upstream /usr/local/bin/docker-entrypoint.sh /usr/local/bin/
COPY --from=upstream /usr/local/lib/redis/modules/ /usr/local/lib/redis/modules/
ADD --chmod=0644 --checksum=sha256:4a0e416b9537688f30dfe69ddaceb2ca64d96b7df02a0a6760d376890ddc4e40 https://raw.githubusercontent.com/redis/redis/8.2.12/LICENSE.txt /usr/share/licenses/hive-redis/LICENSE.txt
ADD --chmod=0644 --checksum=sha256:aa6a56234e5ca27f09010693d1c31ca83988d7a0dc80fb253603e052d1d7f0d1 https://raw.githubusercontent.com/redis/redis/8.2.12/REDISCONTRIBUTIONS.txt /usr/share/licenses/hive-redis/REDISCONTRIBUTIONS.txt
USER 999:999
WORKDIR /data
VOLUME /data
EXPOSE 6379
ENTRYPOINT ["docker-entrypoint.sh"]
CMD ["redis-server"]

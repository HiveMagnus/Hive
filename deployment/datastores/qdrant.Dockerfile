# syntax=docker/dockerfile:1@sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183
# Only configuration and the standalone recovery entrypoint come from upstream.
ARG QDRANT_IMAGE=qdrant/qdrant:v1.18.3@sha256:0bd98fa7977f1e75694779359ca4e212822e5a71334e28421182f72f209d5286
FROM ${QDRANT_IMAGE} AS upstream
FROM rust:1.100.0-bookworm@sha256:75d26c23c24cc6ea1cdabf0714a6bff8fd7bf3248716043fd7ae86dac7f41b94 AS compiler
RUN rm -f /etc/apt/sources.list.d/debian.sources && \
    echo 'deb [check-valid-until=no] https://snapshot.debian.org/archive/debian/20261212T000000Z/ bookworm main' >/etc/apt/sources.list && \
    apt-get -o Acquire::Retries=4 update && apt-get install -y --no-install-recommends \
    clang lld cmake protobuf-compiler libprotobuf-dev python3 libunwind-dev liblzma-dev patch && rustup component add rustfmt
RUN set -eu; case "$(uname -m)" in \
    aarch64) sum=3a84e9242f1309e519e7eeb941e08c7857ca62ce663913c222a73481120461a5 ;; \
    x86_64) sum=6de0005fc0d414551da45d679bca258565d521ff8ee51c9da10ceed6b957a033 ;; \
    *) exit 1 ;; esac; \
    curl -fsSL --retry 4 -o /tmp/tool.tar.xz "https://github.com/rust-secure-code/cargo-auditable/releases/download/v0.7.8/cargo-auditable-$(uname -m)-unknown-linux-musl.tar.xz"; \
    echo "$sum  /tmp/tool.tar.xz" | sha256sum -c -; \
    tar -xJf /tmp/tool.tar.xz --strip-components=1 -C /usr/local/bin --wildcards '*/cargo-auditable'
WORKDIR /work/src
ENV GIT_COMMIT_ID=db8fa43fcb6aedec1e739487e17a99731b74590a CARGO_NET_GIT_FETCH_WITH_CLI=true
ADD --checksum=sha256:4e70d444d65c33818d0d7bb50f4e9b8747a4e99f6745974a920181d34451b552 https://codeload.github.com/qdrant/qdrant/tar.gz/db8fa43fcb6aedec1e739487e17a99731b74590a /tmp/source.tar.gz
COPY qdrant/security.patch /tmp/
RUN tar xf /tmp/source.tar.gz --strip-components=1 && patch --batch --fuzz=0 -p1 </tmp/security.patch && \
    echo '7f5a6ad51344baef8ea84304b6ca2df7389541a129c5a41cb413475a71cb5218  Cargo.lock' | sha256sum -c - && \
    cargo fetch --locked --target "$(uname -m)-unknown-linux-gnu"
COPY qdrant/build.rs ./
ARG CARGO_BUILD_JOBS=3
ENV CARGO_PROFILE_RELEASE_LTO=false CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16 SOURCE_DATE_EPOCH=0 RUSTFLAGS="-C link-arg=-fuse-ld=lld"
RUN --network=none set -eu; target="$(uname -m)-unknown-linux-gnu"; \
    if [ "$(uname -m)" = aarch64 ]; then export JEMALLOC_SYS_WITH_LG_PAGE=16; fi; \
    cargo auditable build --frozen --release --features stacktrace --bin qdrant --target "$target"; \
    cp "target/$target/release/qdrant" /qdrant-bin; \
    test "$(/qdrant-bin --hive-build-info)" = 'zstd=10600 cluster=disabled'
FROM cgr.dev/chainguard/wolfi-base@sha256:b7787f1d3f29dcfb48730372d3515391ac3b218723201a765c94949922676099
# OpenSSL 4.0.4-r0 fixes CVE-2026-107494 and CVE-2026-124709; the explicit versions fail the build if it is missing.
RUN apk add --no-cache glibc-2.44=2.44-r35 glibc-2.44-locale-posix=2.44-r35 ld-linux-2.44=2.44-r35 libcrypt1-2.44=2.44-r35 \
    libunwind bash ca-certificates tzdata 'openssl-4.0-libssl>=4.0.4-r0' 'openssl-4.0-libcrypto>=4.0.4-r0'
COPY --from=compiler /qdrant-bin /qdrant/qdrant
COPY --from=upstream /qdrant/config /qdrant/config
COPY --from=upstream /qdrant/entrypoint.sh /qdrant/entrypoint.sh
WORKDIR /qdrant
ENV TZ=Etc/UTC RUN_MODE=production
EXPOSE 6333 6334
CMD ["./entrypoint.sh"]

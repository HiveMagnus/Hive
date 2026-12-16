FROM --platform=$BUILDPLATFORM mirror.gcr.io/library/rust:1.97.1-bookworm@sha256:0e2bcaef56d041a486784e54104a81aebe0da44bd03019bd70bc0401e42e4a97
RUN rustup target add aarch64-unknown-linux-gnu
RUN dpkg --add-architecture arm64 && \
    sed -i -e 's|http://deb.debian.org/debian-security|https://snapshot.debian.org/archive/debian-security/20261215T000000Z/|' -e 's|http://deb.debian.org/debian|https://snapshot.debian.org/archive/debian/20261215T000000Z/|' /etc/apt/sources.list.d/debian.sources && \
    apt-get -o Acquire::Check-Valid-Until=false -o APT::Update::Error-Mode=any update && \
    apt-get -y --no-install-recommends install gcc-aarch64-linux-gnu libc6-dev-arm64-cross libssl-dev:arm64

WORKDIR /src
# Replace the outdated bundled C library while keeping the Rust bindings and build flags.
RUN mkdir /sqlite-sys && \
    curl -fsSL --retry 3 https://static.crates.io/crates/libsqlite3-sys/libsqlite3-sys-0.30.1.crate -o /tmp/sqlite.crate && \
    echo "2e99fb7a497b1e3339bc746195567ed8d3e24945ecd636e3619d20b9de9e9149  /tmp/sqlite.crate" | sha256sum --check && \
    tar -xzf /tmp/sqlite.crate --strip-components=1 -C /sqlite-sys && \
    curl -fsSL --retry 3 https://sqlite.org/2026/sqlite-amalgamation-3550000.zip -o /tmp/sqlite.zip && \
    echo "c3408626159420e3096ff78825648787eb92e3e1250ecbae1ea096cfeb1fd782  /tmp/sqlite.zip" | sha256sum --check && \
    python3 -m zipfile -e /tmp/sqlite.zip /tmp && \
    cp /tmp/sqlite-amalgamation-3550000/sqlite3* /sqlite-sys/sqlite3/
ARG VERSION
COPY sources.lock patches/ /inputs/
RUN set -eu; \
    set -- $(awk -v v="$VERSION" '$1==v' /inputs/sources.lock); \
    test "$#" -eq 4; \
    curl --fail --location --retry 3 "https://codeload.github.com/prisma/prisma-engines/tar.gz/$2" -o /tmp/engine.tar.gz; \
    echo "$3  /tmp/engine.tar.gz" | sha256sum --check; \
    tar -xzf /tmp/engine.tar.gz --strip-components=1; \
    if [ "$VERSION" = 6.19.3 ]; then \
        curl --fail --location --retry 3 https://codeload.github.com/prisma/cuid-rust/tar.gz/dc68c4f47a3dbcd511f605135ac7c948775a3ab9 -o /tmp/cuid.tar.gz; \
        echo 'ee0c0f0a235bfd09e3fc42407ef0966759a7ef869dc2df01c8a57b54edd1afc5  /tmp/cuid.tar.gz' | sha256sum --check; \
        mkdir /cuid; tar -xzf /tmp/cuid.tar.gz --strip-components=1 -C /cuid; \
        sed -i '/^base36 = "0.0.1"$/d' /cuid/crates/cuid1/Cargo.toml; \
    fi; \
    patch --batch --fuzz=0 -p1 < "/inputs/$VERSION.patch"; \
    echo "$4  Cargo.lock" | sha256sum --check; \
    echo "$2" > /revision

ENV RUSTUP_TOOLCHAIN=1.97.1 CARGO_BUILD_JOBS=4 CARGO_PROFILE_RELEASE_LTO=off \
    CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16 CARGO_PROFILE_RELEASE_STRIP=symbols \
    LIBZ_SYS_STATIC=1 CARGO_INCREMENTAL=0 CARGO_NET_RETRY=5 \
    CARGO_TARGET_AARCH64_UNKNOWN_LINUX_GNU_LINKER=aarch64-linux-gnu-gcc \
    CC_aarch64_unknown_linux_gnu=aarch64-linux-gnu-gcc \
    AR_aarch64_unknown_linux_gnu=aarch64-linux-gnu-ar \
    PKG_CONFIG_ALLOW_CROSS=1 \
    PKG_CONFIG_LIBDIR_aarch64_unknown_linux_gnu=/usr/lib/aarch64-linux-gnu/pkgconfig:/usr/share/pkgconfig \
    PKG_CONFIG_SYSROOT_DIR_aarch64_unknown_linux_gnu=/

RUN cargo fetch --locked --target x86_64-unknown-linux-gnu --target aarch64-unknown-linux-gnu
RUN curl -fsSL --retry 3 https://github.com/rust-secure-code/cargo-auditable/releases/download/v0.7.8/cargo-auditable-x86_64-unknown-linux-musl.tar.xz -o /tmp/auditable.tar.xz && \
    echo "6de0005fc0d414551da45d679bca258565d521ff8ee51c9da10ceed6b957a033  /tmp/auditable.tar.xz" | sha256sum --check && \
    tar -xJf /tmp/auditable.tar.xz --strip-components=1 -C /usr/local/bin cargo-auditable-x86_64-unknown-linux-musl/cargo-auditable
ARG TARGETARCH
COPY compile.sh /compile.sh
RUN --network=none bash /compile.sh
COPY verify.py /verify.py
RUN --network=none python3 /verify.py

FROM scratch
COPY --from=0 /engines /engines

# Prisma engines for Hive

This installer stage is specific to Hive's PostgreSQL clients on glibc Linux with OpenSSL 3. It is not a general Prisma distribution. It includes `/engines/schema-engine` for all supported versions and `/engines/libquery_engine.so.node` for Prisma 6. The manifest identifies the upstream Prisma engines commit expected by each npm package, architecture, patched Cargo lock, native library versions, binary hashes and the dependencies embedded by cargo-auditable. Keep the npm version aligned with the installer. The reported upstream commit is an ABI compatibility identifier. The binaries are Hive builds with the changes below.

## Changes and checks

* `sources.lock` holds the Prisma version, upstream engines commit, codeload SHA-256 and final Cargo.lock SHA-256. Each patch applies without fuzzy matching. Use the same commit as the corresponding `@prisma/engines-version` package.
* Disable unused MongoDB Zstandard compression and SRV DNS resolution. Remove the Windows-only custom resolver from these Linux builds. The active dependency graph and each binary must be free of Zstandard, hickory and failure.
* Use upstream postgres-protocol 0.6.12 for bounded SCRAM iterations. Keep Prisma's fork of tokio-postgres for PgBouncer support. Update the OpenSSL bindings, rustls-webpki and serde_json. The CLI and Node module must dynamically link OpenSSL 3. The consuming image remains responsible for its OpenSSL libraries.
* In 6.19.3 use the locked cuid source without its unused base36 dependency, removing the transitive failure crate. Update metrics to 0.23.1 for Rust 1.97 compatibility.
* Use the upstream libsqlite3-sys 0.30.1 bindings and feature flags with the [SQLite 3.55.0 amalgamation](https://sqlite.org/2026/sqlite-amalgamation-3550000.zip). Verify its embedded version in each ELF. The old Rust binding number alone cannot identify the native C library. Pin libz-sys 1.1.33 with zlib 1.4 on both architectures.
* Namespace the local Prisma workspace package as prisma-engine-telemetry and retain the telemetry import alias. This distinguishes it from an unrelated crates.io package with the same original name and version. No registry dependency has been renamed. No scanner exclusions apply.
* Compile with the pinned AMD64 Rust toolchain, targeting x86_64 and aarch64. The signed Debian snapshot supplies the cross linker and headers. Only dependency and source retrieval use the network. The final image contains only the verified artifact directory.

## Verification and promotion

From this directory with an AMD64 Buildx builder, Python 3.11+ in a disposable venv, Docker, jq and Node.js 24, run

```sh
python3 -m pip install --require-hashes --only-binary=:all: -r requirements.txt
python3 check.py
version=7.10.1
docker buildx build --platform linux/amd64,linux/arm64 --build-arg VERSION="$version" \
  --build-arg SOURCE_DATE_EPOCH=1700000000 --provenance=false --sbom=false \
  --output type=local,dest=out .
bash scan.sh out reports
bash smoke.sh "$version" amd64 out/linux_amd64/engines
```

The workflow runs native AMD64 and ARM64 checks, including PostgreSQL SCRAM authentication with a disposable database and a create, connect and drop cycle. Inspect the Trivy and OSV reports, including unscored entries. Trivy must recognize every ELF and scans unfixed findings. OSV checks the embedded package identities against crates.io, including git forks, and rejects high or critical ratings or CVSS of at least 7. Unscored entries still require human review. These checks supplement product migration, runtime and release tests.

Pull requests and empty manual dispatches are read-only. For an authorized release, run the workflow from main with both inputs empty. Compare the hashes, native smoke checks, source pins and scanner results with private tests. Only after authorization, manually supply the successful main run ID and its inventory SHA-256 within 24 hours. Promotion packages those exact files without recompiling. It refuses a changed recipe and never replaces an existing tag. It checks each published image against the original files, including on retries. Keep installer references pinned to the reviewed multi-platform digest, with tags of the form `X.Y.Z-1`. For a rebuild, use new tags and never overwrite a previous tag. Roll back the product as a unit to its prior reviewed image. Do not substitute a different Prisma version in place.

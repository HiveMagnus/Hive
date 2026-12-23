# Standalone Qdrant security build

Hive uses a single local store. The 1.18.3-5 recipe retains the 1.18.3 storage
code, RocksDB and recovery entrypoint.

The pinned source patch updates the zstd-sys closure to 2.2.0+zstd.1.6.0.
The HTTP, XML and compression dependencies also needed security updates.
Newer object_store, Actix multipart/files and Pyroscope with matching jemalloc
bindings let those consumers resolve compatible versions. Keep these changes
under review when refreshing the patch. The standalone guard refuses cluster
configuration and bootstrap options before opening storage. The distributed
branch is compiled with a constant false condition to exclude internal gRPC
(GHSA-frc7-44gm-99qq and GHSA-3gph-6c29-p29v). Never use this build for a cluster.

## Upstream review on 2026-12-23

[Qdrant 1.21.0](https://github.com/qdrant/qdrant/releases/tag/v1.21.0) includes
[the Zstandard update](https://github.com/qdrant/qdrant/pull/11841). Its
[Cargo.lock](https://github.com/qdrant/qdrant/blob/v1.21.0/Cargo.lock) now selects
the same zstd-sys 2.2.0+zstd.1.6.0 as Hive's patched build. The published upstream
advisory list and update timestamps are unchanged. The release notes also list
security fixes for snapshot handling, query validation and internal indexing.
Review those separately for backports when maintaining the 1.18 branch.

Keep the current image pin. The [upstream upgrade guide](https://qdrant.tech/documentation/upgrades/)
requires even standalone stores to pass through the latest patches of 1.19 and
1.20 in order. Collections created on 1.21 can only roll back to 1.20.2 or
later. Rehearse restoring a pre-upgrade backup to return to 1.18.3 before
adopting a staged migration.

## Build verification

From the checkout root, repeat on each native Linux architecture.

```sh
base=$(jq -r '.images[]|select(.image=="hive-qdrant").buildArgs.QDRANT_IMAGE' deployment/images.json)
docker build --build-arg QDRANT_IMAGE="$base" -f deployment/datastores/qdrant.Dockerfile -t local/qdrant:check deployment/datastores
docker run --rm --network none local/qdrant:check ./qdrant --hive-build-info
python3 scripts/release/check-qdrant.py local/qdrant:check "$(dpkg --print-architecture)" /tmp/qdrant-inventory.json
```

The build checks the source archive, patched lock and compiler tools, fetches locked
sources, then compiles offline. The embedded Cargo inventory may conservatively
include optional crates. Independent ELF checks compare the native version
function with the reviewed compiler output. A toolchain change requires review.
The Wolfi runtime takes current signed package updates, so retain the exact
published image digest and provenance. Do not assume byte-identical images across
repository refreshes. Re-run both native builds, full scans, storage reopen,
snapshot recovery and rollback before changing the suite datastore profile.

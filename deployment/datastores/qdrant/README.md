# Standalone Qdrant security build

Hive uses a single local store. The 1.18.3-5 recipe retains the 1.18.3 storage
code, RocksDB and recovery entrypoint. [Upstream #11841](https://github.com/qdrant/qdrant/pull/11841)
updated Zstandard on the development branch. The 1.20.4 lock still selects
1.5.7 and a move to 1.20 requires an intermediate 1.19 upgrade.

The pinned source patch updates the zstd-sys closure to 2.2.0+zstd.1.6.0.
The HTTP, XML and compression dependencies also needed security updates.
Newer object_store, Actix multipart/files and Pyroscope with matching jemalloc
bindings let those consumers resolve compatible versions. Keep these changes
under review when refreshing the patch. The standalone guard refuses cluster
configuration and bootstrap options before opening storage. The distributed
branch is compiled with a constant false condition to exclude internal gRPC
(GHSA-frc7-44gm-99qq and GHSA-3gph-6c29-p29v). Never use this build for a cluster.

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

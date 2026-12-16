#!/usr/bin/env bash
set -euo pipefail
case "$TARGETARCH" in
  amd64) target=x86_64-unknown-linux-gnu ;;
  arm64) target=aarch64-unknown-linux-gnu ;;
  *) exit 1 ;;
esac
GIT_HASH=$(cat /revision)
export GIT_HASH
flags=(--frozen --target "$target" -p schema-engine-cli)
if [[ "$VERSION" == 6.19.3 ]]; then flags+=(-p query-engine-node-api); fi
cargo tree "${flags[@]}" --edges normal --prefix none --format '{p}' | sort -u > /tree
cargo auditable build --release "${flags[@]}"
mkdir /engines
cp "target/$target/release/schema-engine" /engines/
if [[ "$VERSION" == 6.19.3 ]]; then
  cp "target/$target/release/libquery_engine.so" /engines/libquery_engine.so.node
fi

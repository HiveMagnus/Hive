#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
cd /srv/hive-round-trip/source
output=/srv/hive-round-trip/run
case "$1" in
  split-fresh)
    npm ci --prefix scripts/ci/split --ignore-scripts
    ln -s "$PWD/scripts/ci/split/node_modules" scripts/suite/node_modules
    scripts/ci/split/node_modules/.bin/playwright install chromium
    exec node scripts/suite/split-fresh.mjs "$output" "$3" "$HIVE_SPLIT_ADDRESS" ;;
  skew)
    exec node scripts/suite/skew.mjs "$output" "$3" "$HIVE_SPLIT_ADDRESS" "$2" ;;
  join-leave|fanout-3|ops-unreachable)
    exec node "scripts/suite/$1.mjs" "$output" "$3" "$HIVE_SPLIT_ADDRESS" ;;
  agent-upgrade)
    exec bash scripts/suite/release-upgrade-roundtrip.sh --kind agents --from "$2" --to "$3" --output "$output" ;;
  *) exit 2 ;;
esac

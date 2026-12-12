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
  join-leave|fanout-3|ops-unreachable|skew)
    exec node "scripts/suite/$1.mjs" "$output" "$3" "$HIVE_SPLIT_ADDRESS" ;;
  agent-upgrade)
    exec bash scripts/suite/release-upgrade-roundtrip.sh --kind agents --from "$2" --to "$3" --output "$output" ;;
  bridge-core|bridge-full|bridge-rollback)
    profile=core
    export HIVE_SPLIT_PROMOTION=finish
    if [[ $1 == bridge-full ]]; then profile=full; fi
    if [[ $1 == bridge-rollback ]]; then export HIVE_SPLIT_PROMOTION=rollback; fi
    exec bash scripts/suite/release-upgrade-roundtrip.sh --profile "$profile" --from "$4" --to "$3" --output "$output" ;;
  *) exit 2 ;;
esac

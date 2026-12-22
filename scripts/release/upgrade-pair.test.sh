#!/usr/bin/env bash
# upgrade-pair.sh: the release pair of the upgrade round trip, in a synthetic tree.
set -Eeuo pipefail
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
temporary=$(mktemp -d)
trap 'rm -rf -- "$temporary"' EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
git -C "$temporary" init -q; git -C "$temporary" -c user.email=ci@example.com -c user.name=ci commit -q --allow-empty -m start
mkdir "$temporary/releases"
for release in 3.12.7 3.12.8 3.12.9 3.12.10 3.13.0 3.14.0 3.14.1; do printf '{}\n' > "$temporary/releases/$release.json"; printf '{}\n' > "$temporary/releases/$release.inputs.json"; done
for release in 3.12.7 3.12.8 3.12.9 3.12.10 3.13.0 3.14.0; do git -C "$temporary" tag "v$release"; done
pair() { HIVE_PAIR_ROOT=$temporary bash "$ROOT/scripts/release/upgrade-pair.sh" "$@"; }
# The newest tagged release and the one before it; 3.14.1 is signed but not tagged yet.
[[ $(pair) == '3.13.0 3.14.0' ]] || fail "Default pair: $(pair)"
# The release being published: the one before it, in version order (3.12.10 after 3.12.9).
[[ $(pair --to v3.13.0) == '3.12.10 3.13.0' ]] || fail "Pair into 3.13.0: $(pair --to v3.13.0)"
[[ $(pair --to 3.12.10) == '3.12.9 3.12.10' ]] || fail 'Numeric order'
# A never-published release is skipped as FROM.
[[ $(pair --to 3.12.9) == '3.12.7 3.12.9' ]] || fail 'An unpublished release was used'
# A release the newest manifest withdraws is skipped too.
git -C "$temporary" tag v3.14.1
printf '{"withdrawn":[{"version":"3.14.0","action":"refuse","reason":"test"}]}\n' > "$temporary/releases/3.14.1.json"
[[ $(pair) == '3.13.0 3.14.1' ]] || fail "A withdrawn release was used: $(pair)"
[[ $(pair --from 3.12.9 --to 3.14.1) == '3.12.9 3.14.1' ]] || fail 'An explicit pair was changed'
# Refusals: an untagged or unsigned release, a FROM that is not older, bad input.
printf '{}\n' > "$temporary/releases/3.15.0.json"
if pair --to 3.15.0 2>/dev/null; then fail 'An untagged release was accepted'; fi
if pair --to 9.9.9 2>/dev/null; then fail 'An unsigned release was accepted'; fi
if pair --from 3.14.1 --to 3.13.0 2>/dev/null; then fail 'A FROM newer than TO was accepted'; fi
if pair --to 'latest' 2>/dev/null; then fail 'An invalid version was accepted'; fi
for release in 4.0.0 4.0.1 4.0.2; do
  jq -c '{kind:"ops", upgrade:{minSuiteFrom:"3.13.0"}, withdrawn}' \
    "$temporary/releases/3.14.1.json" > "$temporary/releases/$release.json"
done
git -C "$temporary" tag v4.0.0
[[ $(pair) == '3.13.0 3.14.1' ]] || fail 'The unpublished split became the default target'
if pair --to 4.0.0 2>/dev/null; then fail "An Ops release without a prior Ops release accepted a Suite source"; fi
git -C "$temporary" tag v4.0.1
if pair --to 4.0.1 2>/dev/null; then fail "An Ops release without a prior Ops release accepted a Suite source"; fi
git -C "$temporary" tag v4.0.2
[[ $(pair) == '4.0.1 4.0.2' ]] || fail 'A same-kind upgrade did not select its predecessor'
if pair --from 3.13.0 --to 4.0.2 2>/dev/null; then fail "Explicit Suite to Ops upgrade was accepted"; fi
for release in 4.0.9 4.0.10 4.0.11; do
  cp "$temporary/releases/4.0.2.json" "$temporary/releases/$release.json"
  git -C "$temporary" tag "v$release"
done
[[ $(pair) == '4.0.9 4.0.11' ]] || fail 'The unpublished 4.0.10 became the upgrade baseline'
cp "$temporary/releases/4.0.2.json" "$temporary/releases/4.1.0.json"
git -C "$temporary" tag v4.1.0
[[ $(pair --to v4.1.0) == '4.0.11 4.1.0' ]] || fail 'A minor release lost its preceding patch'
for args in "migrate-split plan" "install --agent-adoption obsolete.json"; do
  if bash "$ROOT/hive.sh" $args --release latest >"$temporary/retired" 2>&1; then fail "Retired migration accepted"; fi
  grep -q "Suite 3 migration is retired" "$temporary/retired" || fail "Expected refusal before release lookup"
done
printf 'Passed: the round-trip pair is the newest tagged, published, unwithdrawn release and its predecessor, or exactly the named release.\n'

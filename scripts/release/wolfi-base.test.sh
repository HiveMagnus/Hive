#!/usr/bin/env bash
# scripts/release/wolfi-base.sh: the Dockerfile check on this repository and on synthetic trees, and
# the copy and the verification against stand-in curl and docker commands.
set -Eeuo pipefail
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
script=$ROOT/scripts/release/wolfi-base.sh
temporary=$(mktemp -d)
trap 'rm -rf -- "$temporary"' EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

bash "$script" check >/dev/null || fail 'A Dockerfile in this repository does not build on the Wolfi base copy'
[[ -n "$(bash "$script" pins)" ]] || fail 'No Dockerfile here pins the Wolfi base copy'
bash "$script" pins | grep -qvE '^sha256:[a-f0-9]{64}$' && fail 'pins printed something other than digests'

a=sha256:$(printf 'a%.0s' {1..64}) b=sha256:$(printf 'b%.0s' {1..64})
tree() { rm -rf "$temporary/tree"; mkdir -p "$temporary/tree/deployment"; git -C "$temporary/tree" init -q; }
add() { mkdir -p "$(dirname "$temporary/tree/$1")"; cat > "$temporary/tree/$1"; git -C "$temporary/tree" add -- "$1"; }
checked() { HIVE_WOLFI_ROOT=$temporary/tree bash "$script" "$@" 2> "$temporary/err"; }

tree
printf '# Built from cgr.dev/chainguard/wolfi-base until December 2026.\nFROM ghcr.io/hivemagnus/wolfi-base@%s AS build\nFROM ghcr.io/hivemagnus/wolfi-base@%s\n' "$a" "$b" | add deployment/one.Dockerfile
printf 'FROM ghcr.io/hivemagnus/wolfi-base@%s\nCOPY --from=ghcr.io/hivemagnus/wolfi-base@%s /etc/os-release /\n' "$a" "$a" | add services/two/Dockerfile
checked check >/dev/null || fail "A tree on the copy failed the check: $(cat "$temporary/err")"
[[ "$(checked pins)" == "$a"$'\n'"$b" ]] || fail 'pins did not list each pinned digest once'

printf 'FROM cgr.dev/chainguard/wolfi-base@%s\n' "$a" | add deployment/three.Dockerfile
if checked check; then fail 'A Dockerfile that pulls from cgr.dev passed'; fi
grep -qF 'deployment/three.Dockerfile:1: pulls from cgr.dev' "$temporary/err" || fail 'The cgr.dev pull was not named'
grep -qF 'one.Dockerfile:1' "$temporary/err" && fail 'A comment was taken for a pull'

tree
printf 'FROM ghcr.io/hivemagnus/wolfi-base:latest\n' | add Dockerfile
if checked check; then fail 'A Wolfi base without a digest passed'; fi
grep -qF 'Dockerfile:1: use the Wolfi base as ghcr.io/hivemagnus/wolfi-base@sha256:DIGEST' "$temporary/err" || fail 'The unpinned base was not named'

tree
printf 'ARG BASE=ghcr.io/hivemagnus/wolfi-base@%s\nFROM ${BASE}\n' "$a" | add deployment/four.Dockerfile
printf '{"images":[{"buildArgs":{"BASE":"cgr.dev/chainguard/wolfi-base@%s"}}]}\n' "$b" | add deployment/images.json
if checked check; then fail 'A cgr.dev build argument passed'; fi
grep -qF 'deployment/images.json: a build argument pulls from cgr.dev' "$temporary/err" || fail 'The cgr.dev build argument was not named'

# Stand-ins: curl serves synthetic indexes per registry, docker records its calls and keeps tags.
mkdir -p "$temporary/bin" "$temporary/tags"
cat > "$temporary/bin/curl" <<'MOCK'
#!/usr/bin/env bash
output= url=
while (($#)); do
  case "$1" in -o) output=$2; shift 2 ;; -H|--retry|--retry-max-time|--connect-timeout|--max-time) shift 2 ;; -*) shift ;; *) url=$1; shift ;; esac
done
case "$url" in
  */token\?scope=repository:*:pull\&service=*) printf '{"token":"synthetic"}' ;;
  https://ghcr.io/v2/hivemagnus/wolfi-base/manifests/*) cp -- "$MOCK_COPY_INDEX" "$output" 2>/dev/null || exit 22 ;;
  https://cgr.dev/v2/chainguard/wolfi-base/manifests/*) cp -- "$MOCK_UPSTREAM_INDEX" "$output" 2>/dev/null || exit 22 ;;
  *) exit 22 ;;
esac
MOCK
cat > "$temporary/bin/docker" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$MOCK_CALLS"
if [[ "$1" == pull ]]; then
  [[ -n "${DOCKER_CONFIG:-}" && -d "$DOCKER_CONFIG" && -z "$(ls -A "$DOCKER_CONFIG")" ]] || exit 1
  printf 'credentials=none %s\n' "${*: -3}" >> "$MOCK_CALLS"; exit 0
fi
[[ "$1 $2" == 'image rm' ]] && exit 0
[[ "$1 $2" == 'buildx imagetools' ]] || exit 2
case "$3" in
  inspect)
    file=$MOCK_TAGS/${4//[\/:]/_}
    [[ -f "$file" ]] || { printf 'ERROR: %s: not found\n' "$4" >&2; exit 1; }
    printf '"%s"\n' "$(cat "$file")" ;;
  create)
    [[ "$4" == --tag ]] || exit 2
    printf '%s' "${6##*@}" > "$MOCK_TAGS/${5//[\/:]/_}" ;;
esac
MOCK
chmod +x "$temporary/bin/curl" "$temporary/bin/docker"
export MOCK_CALLS=$temporary/calls MOCK_TAGS=$temporary/tags
mocked() { PATH="$temporary/bin:$PATH" bash "$script" "$@" 2> "$temporary/err"; }
index() {
  jq -cn --argjson platforms "$1" '{schemaVersion: 2, mediaType: "application/vnd.oci.image.index.v1+json",
    manifests: [$platforms[] | {mediaType: "application/vnd.oci.image.manifest.v1+json", digest: ("sha256:" + ("0" * 64)), size: 1, platform: {os: "linux", architecture: .}}]}'
}
index '["amd64","arm64"]' > "$temporary/both.json"
index '["amd64"]' > "$temporary/amd64.json"
index '["arm64","amd64"]' > "$temporary/other.json"
both=sha256:$(sha256sum < "$temporary/both.json" | cut -d ' ' -f 1)
amd64=sha256:$(sha256sum < "$temporary/amd64.json" | cut -d ' ' -f 1)

export MOCK_COPY_INDEX=$temporary/both.json MOCK_UPSTREAM_INDEX=$temporary/both.json
: > "$MOCK_CALLS"
mocked verify "$both" > "$temporary/out" || fail "A faithful copy failed verification: $(cat "$temporary/err")"
grep -qF "ghcr.io/hivemagnus/wolfi-base@$both is the index of cgr.dev/chainguard/wolfi-base@$both" "$temporary/out" || fail 'The verification result is unclear'
[[ "$(grep -c '^credentials=none --platform linux/' "$MOCK_CALLS")" == 2 ]] || fail 'Both platforms were not pulled without credentials'
[[ "$(grep -c "^image rm ghcr.io/hivemagnus/wolfi-base@$both$" "$MOCK_CALLS")" == 2 ]] || fail 'A pulled platform was kept before the next pull'
[[ "$(mocked upstream-latest)" == "$both" ]] || fail 'upstream-latest did not print the digest of the index upstream serves'

if mocked verify "$b"; then fail 'A copy that serves bytes of another digest passed'; fi
grep -qF 'serves bytes of another digest' "$temporary/err" || fail 'The digest mismatch was not named'
if MOCK_UPSTREAM_INDEX=$temporary/missing.json mocked verify "$both"; then fail 'A digest upstream does not serve passed'; fi
grep -qF 'cgr.dev/chainguard/wolfi-base does not serve' "$temporary/err" || fail 'The missing upstream digest was not named'
if MOCK_UPSTREAM_INDEX=$temporary/other.json mocked verify "$both"; then fail 'A copy that differs from upstream passed'; fi
grep -qF "differs from cgr.dev/chainguard/wolfi-base@$both" "$temporary/err" || fail 'The upstream mismatch was not named'
if MOCK_COPY_INDEX=$temporary/amd64.json MOCK_UPSTREAM_INDEX=$temporary/amd64.json mocked verify "$amd64"; then fail 'A single-architecture index passed'; fi
grep -qF 'not an index of linux/amd64 and linux/arm64' "$temporary/err" || fail 'The missing architecture was not named'
if MOCK_COPY_INDEX=$temporary/missing.json mocked verify "$both"; then fail 'A copy that cannot be read without credentials passed'; fi
grep -qF 'cannot be read without credentials' "$temporary/err" || fail 'The private or missing copy was not named'

: > "$MOCK_CALLS"
[[ "$(mocked copy "$both")" == copied ]] || fail "A missing digest was not copied: $(cat "$temporary/err")"
grep -qxF "buildx imagetools create --tag ghcr.io/hivemagnus/wolfi-base:digest-${both:7:16} cgr.dev/chainguard/wolfi-base@$both" "$MOCK_CALLS" || fail 'The copy did not come from the upstream digest'
[[ "$(mocked copy "$both")" == present ]] || fail 'A digest the copy has was copied again'
[[ "$(grep -c 'imagetools create' "$MOCK_CALLS")" == 1 ]] || fail 'An existing copy was rewritten'
[[ ! -f "$MOCK_TAGS/ghcr.io_hivemagnus_wolfi-base_latest" ]] || fail 'latest moved without --latest'
[[ "$(mocked copy "$both" --latest)" == present ]] || fail 'Moving latest failed'
grep -qxF "buildx imagetools create --tag ghcr.io/hivemagnus/wolfi-base:latest ghcr.io/hivemagnus/wolfi-base@$both" "$MOCK_CALLS" || fail 'latest did not move to the copied digest'
printf '%s' "$a" > "$MOCK_TAGS/ghcr.io_hivemagnus_wolfi-base_digest-${b:7:16}"
if mocked copy "$b"; then fail 'A digest tag naming another digest passed'; fi
grep -qF "digest-${b:7:16} is $a, not $b" "$temporary/err" || fail 'The conflicting tag was not named'
if mocked copy sha256:abc; then fail 'A malformed digest was accepted'; fi
printf 'Passed: the Wolfi base copy keeps the upstream digest and every Dockerfile builds on it.\n'

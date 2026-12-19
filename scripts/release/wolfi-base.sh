#!/usr/bin/env bash
# The Wolfi base copy. Hive's images (and the product images that build on Wolfi directly) build on
# ghcr.io/hivemagnus/wolfi-base, an unchanged copy of Chainguard's cgr.dev/chainguard/wolfi-base:
# the copy serves the upstream multi-architecture index byte for byte, so its digest is the
# upstream digest. A build never pulls anonymously from cgr.dev, whose rate limit can fail it.
# .github/workflows/wolfi-base.yml runs this; see docs/RELEASING.md#the-wolfi-base-copy.
#
#   wolfi-base.sh check            every Dockerfile here builds on the copy, pinned by digest
#   wolfi-base.sh pins             the digests those Dockerfiles pin, one per line
#   wolfi-base.sh upstream-latest  the digest that upstream's latest tag names now
#   wolfi-base.sh copy DIGEST [--latest]
#                                  copies upstream DIGEST to the copy as digest-<first 16 hex>
#                                  unless it is there; --latest also moves the copy's latest tag
#                                  to it. Prints copied or present. Needs docker login ghcr.io.
#   wolfi-base.sh verify DIGEST    without credentials: the copy and upstream serve the same index
#                                  for DIGEST, with linux/amd64 and linux/arm64, and both platforms
#                                  pull from the copy (each pulled image is removed again)
set -Eeuo pipefail

root=${HIVE_WOLFI_ROOT:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)}
UPSTREAM=cgr.dev/chainguard/wolfi-base
COPY=ghcr.io/hivemagnus/wolfi-base
INDEX_TYPES='application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json'
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

die() { printf '%s\n' "$*" >&2; exit 1; }
digest_arg() { [[ ${1:-} =~ ^sha256:[a-f0-9]{64}$ ]] || die "Expected a digest sha256:<64 hex>, got '${1:-}'"; }
# The tracked Dockerfiles, NUL-separated.
dockerfiles() { git -C "$root" ls-files -z -- '*Dockerfile' '*.Dockerfile' '*Containerfile'; }
# Lines that are not comments, as FILE:LINE:TEXT.
instructions() {
  local file number line
  while IFS= read -r -d '' file; do
    number=0
    while IFS= read -r line || [[ -n "$line" ]]; do
      number=$((number + 1))
      [[ "$line" =~ ^[[:space:]]*(#|$) ]] || printf '%s:%s:%s\n' "$file" "$number" "$line"
    done < "$root/$file"
  done < <(dockerfiles)
}

check() {
  local status=0 file number line
  while IFS=: read -r file number line; do
    if [[ "$line" == *cgr.dev/* ]]; then
      printf '%s:%s: pulls from cgr.dev; build on %s@sha256:DIGEST (the same digest)\n' "$file" "$number" "$COPY" >&2; status=1
    elif [[ "$line" == *wolfi-base* && ! "$line" =~ (^|[[:space:]=])ghcr\.io/hivemagnus/wolfi-base@sha256:[a-f0-9]{64}([[:space:]]|$) ]]; then
      printf '%s:%s: use the Wolfi base as %s@sha256:DIGEST\n' "$file" "$number" "$COPY" >&2; status=1
    fi
  done < <(instructions)
  if [[ -f "$root/deployment/images.json" ]] && jq -e '[.. | strings | select(contains("cgr.dev/"))] | length > 0' "$root/deployment/images.json" >/dev/null; then
    printf 'deployment/images.json: a build argument pulls from cgr.dev\n' >&2; status=1
  fi
  ((status == 0)) || die 'Build on the Wolfi base copy, not on cgr.dev (docs/RELEASING.md#the-wolfi-base-copy).'
  printf 'Every Dockerfile builds on %s, pinned by digest.\n' "$COPY"
}

pins() { instructions | grep -oE 'ghcr\.io/hivemagnus/wolfi-base@sha256:[a-f0-9]{64}' | sed 's|^.*@||' | sort -u || true; }

# fetch REPOSITORY REFERENCE FILE: the index bytes, without credentials. Retries rate limits and
# server errors (curl honours Retry-After).
fetch() {
  local host=${1%%/*} repository=${1#*/} token
  local -a retry=(--retry 6 --retry-max-time 300 --connect-timeout 20 --max-time 60)
  token=$(curl -fsS "${retry[@]}" "https://$host/token?scope=repository:$repository:pull&service=$host" | jq -er '.token // .access_token') || return 1
  curl -fsS "${retry[@]}" -H "Authorization: Bearer $token" -H "Accept: $INDEX_TYPES" -o "$3" "https://$host/v2/$repository/manifests/$2"
}
digest_of() { printf 'sha256:%s' "$(sha256sum < "$1" | cut -d ' ' -f 1)"; }
# An index of both Linux platforms Hive builds for.
both_platforms() {
  jq -e '(.mediaType == "application/vnd.oci.image.index.v1+json" or .mediaType == "application/vnd.docker.distribution.manifest.list.v2+json")
    and ([.manifests[].platform | select(.os == "linux") | .architecture] | index("amd64") != null and index("arm64") != null)' "$1" >/dev/null
}

upstream_latest() {
  fetch "$UPSTREAM" latest "$work/latest.json" || die "Could not read $UPSTREAM:latest"
  both_platforms "$work/latest.json" || die "$UPSTREAM:latest is not an index of linux/amd64 and linux/arm64"
  digest_of "$work/latest.json"; printf '\n'
}

# The digest a tag of the copy names, or nothing when it cannot be read: before the first copy GHCR
# refuses the package (403) instead of answering not found. Copying again is harmless, because the
# tag names its digest, and copy() requires the tag to name the digest afterwards.
tagged() {
  local output
  output=$(docker buildx imagetools inspect "$1" --format '{{json .Manifest.Digest}}' 2>/dev/null) || return 0
  output=${output//\"/}; [[ "$output" =~ ^sha256:[a-f0-9]{64}$ ]] || die "Unexpected answer for $1: $output"
  printf '%s' "$output"
}

copy() {
  local digest=$1 latest=${2:-} tag existing status=present attempt
  digest_arg "$digest"; [[ -z "$latest" || "$latest" == --latest ]] || die "Unknown option $latest"
  tag="$COPY:digest-${digest:7:16}"
  existing=$(tagged "$tag")
  if [[ -z "$existing" ]]; then
    # A single index copied without annotations keeps its bytes, so the copy has the same digest.
    for attempt in 1 2 3; do
      docker buildx imagetools create --tag "$tag" "$UPSTREAM@$digest" >&2 && break
      ((attempt < 3)) || die "Could not copy $UPSTREAM@$digest"
      sleep $((attempt * 30))
    done
    existing=$(tagged "$tag") status=copied
  fi
  [[ "$existing" == "$digest" ]] || die "$tag is ${existing:-missing}, not $digest"
  if [[ -n "$latest" ]]; then
    [[ "$(tagged "$COPY:latest")" == "$digest" ]] || docker buildx imagetools create --tag "$COPY:latest" "$COPY@$digest" >&2
    [[ "$(tagged "$COPY:latest")" == "$digest" ]] || die "$COPY:latest did not move to $digest"
  fi
  printf '%s\n' "$status"
}

verify() {
  local digest=$1 platform
  digest_arg "$digest"
  fetch "$COPY" "$digest" "$work/copy.json" || die "$COPY@$digest cannot be read without credentials"
  [[ "$(digest_of "$work/copy.json")" == "$digest" ]] || die "$COPY@$digest serves bytes of another digest"
  both_platforms "$work/copy.json" || die "$COPY@$digest is not an index of linux/amd64 and linux/arm64"
  fetch "$UPSTREAM" "$digest" "$work/upstream.json" || die "$UPSTREAM does not serve $digest: copy only upstream digests"
  [[ "$(digest_of "$work/upstream.json")" == "$digest" ]] && cmp -s "$work/copy.json" "$work/upstream.json" \
    || die "$COPY@$digest differs from $UPSTREAM@$digest"
  mkdir -p "$work/docker"
  # One platform at a time: with the containerd image store, some Docker versions refuse a second
  # platform for a reference they hold ("cannot overwrite digest"), so drop each after its pull.
  for platform in linux/amd64 linux/arm64; do
    DOCKER_CONFIG="$work/docker" docker pull --quiet --platform "$platform" "$COPY@$digest" >/dev/null \
      || die "$COPY@$digest ($platform) does not pull without credentials"
    docker image rm "$COPY@$digest" >/dev/null 2>&1 || true
  done
  printf '%s@%s is the index of %s@%s (linux/amd64, linux/arm64) and pulls without credentials\n' "$COPY" "$digest" "$UPSTREAM" "$digest"
}

case "${1:-}" in
  check) check ;;
  pins) pins ;;
  upstream-latest) upstream_latest ;;
  copy) shift; copy "$@" ;;
  verify) shift; verify "${1:-}" ;;
  *) die 'Usage: wolfi-base.sh check | pins | upstream-latest | copy DIGEST [--latest] | verify DIGEST' ;;
esac

#!/usr/bin/env bash
# Verifies a signed suite release offline, the way an installer will see it:
#   - the detached signature verifies against trust/publisher.pub
#   - releases/VERSION.json is exactly the reviewed contracts with its pinned digests,
#     and pins the controller in this checkout (scripts/release/build-suite-manifest.mjs --check)
#   - the controller's own hive_manifest checks accept it for core and full installations
#     (hive.sh plan, which never contacts a host)
#   - when the manifest pins a reviewed-extension list (components.magnus.reviewedExtensions):
#     releases/VERSION.reviewed-extensions.json has exactly the pinned SHA-256 and version, and its
#     detached signature (.sig) verifies against the same publisher key
#   - a release of two kinds (suite 4, "kind" in the manifest): the Agents manifest
#     releases/agents/VERSION.json is signed and rebuilt in the same way, and pins the same
#     controller, link and upgrade floor as the Ops manifest. The controller's hive_manifest checks
#     accept the Ops core profile and the Agents core and full profiles with hive.sh plan, each
#     for a generated installation file of its kind.
# Usage: scripts/release/check-suite-release.sh VERSION [--registry]
#   --registry also checks that every pinned image digest resolves in its registry, and that every
#   reviewed extension's integrity is the one the npm registry publishes for that version.
#   It also checks the optional Codex Memory archive against its reviewed SHA-256 when present.
set -Eeuo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
lab_args=()
if [[ ${3:-} == --lab-images ]]; then
  [[ ${2:-} == --registry && -n ${HIVE_RELEASE_MANIFEST:-} && -n ${HIVE_RELEASE_TRUST:-} ]] || exit 2
  lab_args=(--lab-images "${4:?missing lab image map}" --lab-id "${5:?missing lab ID}")
fi
version=${1:?usage: check-suite-release.sh VERSION [--registry]}
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo 'An exact X.Y.Z version is required' >&2; exit 1; }
# Tests may point at a temporary release with HIVE_RELEASE_MANIFEST, HIVE_RELEASE_INPUTS and HIVE_RELEASE_TRUST.
manifest=${HIVE_RELEASE_MANIFEST:-$root/releases/$version.json} trust=${HIVE_RELEASE_TRUST:-$root/trust/publisher.pub}
signature="$manifest.sig" inputs=${HIVE_RELEASE_INPUTS:-$root/releases/$version.inputs.json}
for file in "$manifest" "$signature" "$trust"; do [[ -f "$file" ]] || { echo "Missing $file" >&2; exit 1; }; done
openssl pkeyutl -verify -pubin -inkey "$trust" -rawin -in "$manifest" -sigfile "$signature" >/dev/null || { echo 'Signature verification failed' >&2; exit 1; }
echo "signature: verified with $(basename -- "$trust")"
kind=$(jq -r '.kind // empty' "$manifest")
manifests=("$manifest")
if [[ -n "$kind" ]]; then
  [[ "$kind" == ops ]] || { echo "$manifest is of kind $kind; the release is checked from its Ops manifest" >&2; exit 1; }
  agents="$(dirname -- "$manifest")/agents/$(basename -- "$manifest")"
  for file in "$agents" "$agents.sig"; do [[ -f "$file" ]] || { echo "Missing $file" >&2; exit 1; }; done
  openssl pkeyutl -verify -pubin -inkey "$trust" -rawin -in "$agents" -sigfile "$agents.sig" >/dev/null || { echo 'Agents manifest signature verification failed' >&2; exit 1; }
  jq -e --slurpfile ops "$manifest" '.kind=="agents" and .version==$ops[0].version and .controllerSHA256==$ops[0].controllerSHA256 and .link==$ops[0].link and .upgrade==$ops[0].upgrade' "$agents" >/dev/null ||
    { echo 'The Agents manifest differs from the Ops manifest in version, controller, link or upgrade' >&2; exit 1; }
  echo "agents manifest: signature verified, same controller, link and upgrade as ops"
  manifests+=("$agents")
elif [[ -e "$(dirname -- "$manifest")/agents/$(basename -- "$manifest")" ]]; then
  echo "$(dirname -- "$manifest")/agents/$(basename -- "$manifest") exists, but $manifest has no kind" >&2; exit 1
fi
node "$root/scripts/release/build-suite-manifest.mjs" --version "$version" --check --inputs "$inputs" --output "$manifest" "${lab_args[@]}"
list="${manifest%.json}.reviewed-extensions.json"
if jq -e '.components.magnus.reviewedExtensions!=null' "$manifest" >/dev/null; then
  for file in "$list" "$list.sig"; do [[ -f "$file" ]] || { echo "Missing $file" >&2; exit 1; }; done
  [[ $(sha256sum "$list" | cut -d' ' -f1) == $(jq -r .components.magnus.reviewedExtensions.sha256 "$manifest") ]] || { echo 'The reviewed-extension list differs from the SHA-256 the manifest pins' >&2; exit 1; }
  jq -e --slurpfile manifest "$manifest" '.version==$manifest[0].components.magnus.reviewedExtensions.version' "$list" >/dev/null || { echo 'The reviewed-extension list version differs from the manifest' >&2; exit 1; }
  openssl pkeyutl -verify -pubin -inkey "$trust" -rawin -in "$list" -sigfile "$list.sig" >/dev/null || { echo 'Reviewed-extension list signature verification failed' >&2; exit 1; }
  echo "reviewed extensions: list $(jq -r .version "$list") ($(jq '.entries|length' "$list") entries) signed and pinned"
elif [[ -e "$list" || -e "$list.sig" ]]; then
  echo "$list is not pinned by the manifest" >&2; exit 1
fi

temporary=$(mktemp -d)
trap 'rm -rf -- "$temporary"' EXIT
# The generated installation file of one profile of a manifest, of the manifest's kind.
installation() { # MANIFEST PROFILE
  jq --arg version "$target" --arg profile "$2" --slurpfile release "$1" '
    .release=$version | .profile=$profile |
    (if $release[0].kind==null then . else .kind=$release[0].kind | .tenant="example" end) |
    (if $release[0].kind=="ops" and .bootstrap then .bootstrap.opsLinkCaFile="/opt/hive/config/ops-ca.pem" else . end) |
    (if $release[0].kind=="agents" then .ops={url:"https://ops.example.com",installation:"example-ops",linkProtocol:$release[0].link.protocol} else . end) |
    .components=(($release[0].profiles[$profile]) as $names | $names | map(. as $name | {key:$name, value:({host:"control"} +
      (if $release[0].components[$name].kind=="static-ui" then {}
       elif $release[0].components[$name].kind=="datastore" then {configDirectory:("/opt/hive/config/"+$name)}
       else {envFile:("/opt/hive/config/"+$name+".env"),configDirectory:("/opt/hive/config/"+$name)} end))}) | from_entries)
  ' "$root/examples/installation.json"
}
target=$version
if (( ${#lab_args[@]} )); then target="$version-$5"; fi
profiles=(core full)
[[ -z "$kind" ]] || profiles=(core) # the Ops full profile is the same list
for profile in "${profiles[@]}"; do
  installation "$manifest" "$profile" > "$temporary/$profile.json"
  "$root/hive.sh" plan --config "$temporary/$profile.json" --release "$target" --manifest "$manifest" --signature "$signature" --trust-key "$trust" --non-interactive > "$temporary/$profile.plan"
  jq -e --arg version "$target" '.release==$version and (.planDigest|test("^[a-f0-9]{64}$"))' "$temporary/$profile.plan" >/dev/null
  echo "hive_manifest: ${kind:+$kind }$profile profile accepted ($(jq '.components|length' "$temporary/$profile.plan") components)"
done
if [[ -n "$kind" ]]; then
  for profile in core full; do
    installation "$agents" "$profile" > "$temporary/agents-$profile.json"
    "$root/hive.sh" plan --config "$temporary/agents-$profile.json" --release "$target" --manifest "$agents" --signature "$agents.sig" --trust-key "$trust" --non-interactive > "$temporary/agents-$profile.plan" &&
      jq -e --arg version "$target" --slurpfile manifest "$agents" '
        .release==$version and .kind=="agents" and (.components|has("hive-registry")|not) and
        (.planDigest|test("^[a-f0-9]{64}$")) and .controllerSourceSHA256==$manifest[0].controllerSHA256
      ' "$temporary/agents-$profile.plan" >/dev/null ||
      { echo "The controller refused the Agents manifest for the $profile profile" >&2; exit 1; }
    echo "hive_manifest: agents $profile profile accepted ($(jq '.components|length' "$temporary/agents-$profile.plan") components)"
  done
fi

if [[ "${2:-}" == --registry ]]; then
  node "$root/scripts/release/build-suite-manifest.mjs" --version "$version" --check --resolve-tags --inputs "$inputs" --output "$manifest" "${lab_args[@]}"
  buildx=(docker buildx); docker buildx version >/dev/null 2>&1 || buildx=("${DOCKER_BUILDX:-/usr/libexec/docker/cli-plugins/docker-buildx}")
  while IFS= read -r image; do
    "${buildx[@]}" imagetools inspect "$image" --format '{{json .Manifest.Digest}}' >/dev/null || { echo "Not resolvable: $image" >&2; exit 1; }
    echo "registry: $image"
  done < <(jq -rs '[.[].components[]|.image,(.initialization.image // empty)]|unique[]' "${manifests[@]}")
  if [[ -f "$list" ]]; then
    while IFS=$'\t' read -r name package_version integrity; do
      published=$(npm view --registry=https://registry.npmjs.org/ "$name@$package_version" dist.integrity 2>/dev/null) || { echo "Not on the npm registry: $name@$package_version" >&2; exit 1; }
      [[ "$published" == "$integrity" ]] || { echo "$name@$package_version: the npm registry integrity differs from the reviewed-extension list" >&2; exit 1; }
      echo "npm: $name@$package_version"
    done < <(jq -r '.entries[]|[.name,.version,.integrity]|@tsv' "$list")
  fi
fi
echo "Release $version: all checks passed"

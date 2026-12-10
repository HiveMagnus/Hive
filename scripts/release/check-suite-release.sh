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
#     accept the Ops core profile (hive.sh plan) and the Agents core and full profiles, each
#     for a generated installation file of its kind. The Agents profiles call hive_validate and
#     hive_manifest directly: the controller does not plan or install an Agent server yet.
# Usage: scripts/release/check-suite-release.sh VERSION [--registry]
#   --registry also checks that every pinned image digest resolves in its registry, and that every
#   reviewed extension's integrity is the one the npm registry publishes for that version.
set -Eeuo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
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
node "$root/scripts/release/build-suite-manifest.mjs" --version "$version" --check --inputs "$inputs" --output "$manifest"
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
  jq --arg version "$version" --arg profile "$2" --slurpfile release "$1" '
    .release=$version | .profile=$profile |
    (if $release[0].kind==null then . else .kind=$release[0].kind | .tenant="example" end) |
    (if $release[0].kind=="agents" then .ops={url:"https://ops.example.com",installation:"example-ops",linkProtocol:$release[0].link.protocol} else . end) |
    .components=(($release[0].profiles[$profile]) as $names | $names | map(. as $name | {key:$name, value:({host:"control"} +
      (if $release[0].components[$name].kind=="static-ui" then {}
       elif $release[0].components[$name].kind=="datastore" then {configDirectory:("/opt/hive/config/"+$name)}
       else {envFile:("/opt/hive/config/"+$name+".env"),configDirectory:("/opt/hive/config/"+$name)} end))}) | from_entries)
  ' "$root/examples/installation.json"
}
profiles=(core full)
[[ -z "$kind" ]] || profiles=(core) # the Ops full profile is the same list
for profile in "${profiles[@]}"; do
  installation "$manifest" "$profile" > "$temporary/$profile.json"
  "$root/hive.sh" plan --config "$temporary/$profile.json" --release "$version" --manifest "$manifest" --signature "$signature" --trust-key "$trust" --non-interactive > "$temporary/$profile.plan"
  jq -e --arg version "$version" '.release==$version and (.planDigest|test("^[a-f0-9]{64}$"))' "$temporary/$profile.plan" >/dev/null
  echo "hive_manifest: ${kind:+$kind }$profile profile accepted ($(jq '.components|length' "$temporary/$profile.plan") components)"
done
# The Agents manifest: hive.sh plan refuses an installation without a Hive Registry, which an Agent
# server does not run, so the controller's two checks are called directly. hive_validate takes the
# generated Agent server installation file and hive_manifest the signed manifest with it: the
# signature, every component's contract, the kind, the selection and the controller digest.
if [[ -n "$kind" ]]; then
  for profile in core full; do
    installation "$agents" "$profile" > "$temporary/agents-$profile.json"
    ( export HIVE_ROOT=$root HIVE_VERSION=$version HIVE_MANIFEST=$agents HIVE_SIGNATURE=$agents.sig HIVE_TRUST_KEY=$trust HIVE_CONFIG=$temporary/agents-$profile.json HIVE_OPERATION=plan
      # shellcheck source=scripts/suite/controller.sh
      source "$root/scripts/suite/controller.sh"
      # Load the same adapter and Skills validators used by hive.sh plan.
      # shellcheck source=scripts/suite/adapters.sh
      source "$root/scripts/suite/adapters.sh"
      # shellcheck source=scripts/suite/skills-integration.sh
      source "$root/scripts/suite/skills-integration.sh"
      hive_validate; hive_manifest
      [[ "$HIVE_PLAN_DIGEST" =~ ^[a-f0-9]{64}$ && "$HIVE_CONTROLLER_DIGEST" == "$(jq -r .controllerSHA256 "$agents")" ]] ) ||
      { echo "The controller refused the Agents manifest for the $profile profile" >&2; exit 1; }
    echo "hive_manifest: agents $profile profile accepted ($(jq '.components|length' "$temporary/agents-$profile.json") components)"
  done
fi

if [[ "${2:-}" == --registry ]]; then
  node "$root/scripts/release/build-suite-manifest.mjs" --version "$version" --check --resolve-tags --inputs "$inputs" --output "$manifest"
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

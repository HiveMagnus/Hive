#!/usr/bin/env bash
# The signed manifests of one suite release, for the release and re-scan workflows and the image
# scan. A suite 3 release has one manifest, releases/X.Y.Z.json. A release of two kinds (suite 4,
# "kind" in the manifest) has the Ops manifest there and the Agents manifest in
# releases/agents/X.Y.Z.json. Every command takes the release's manifest (the Ops manifest of a
# release of two kinds) and answers for the whole release; for a suite 3 release the answers are
# those of the one manifest. Signatures are checked by check-suite-release.sh, not here.
# Usage: scripts/release/release-manifests.sh COMMAND MANIFEST [ARGUMENT]
#   list MANIFEST             the manifest paths, one per line, the given one first
#   image MANIFEST PRODUCT    the image a product of the release inputs is pinned to ("null" when
#                             no manifest has it); hivexui-agents is the Agents console and
#                             chat-migrator is ChatterMost's initialization image
#   notes MANIFEST            the release notes lines about the controller, the reviewed-extension
#                             list and the component table (Markdown)
#   assets MANIFEST DIRECTORY the files to attach to the GitHub release, one per line. Asset names
#                             are file names, so the Agents manifest and its signature are copied
#                             into DIRECTORY as agents-X.Y.Z.json and agents-X.Y.Z.json.sig
set -Eeuo pipefail
usage='usage: release-manifests.sh list|image|notes|assets MANIFEST [PRODUCT|DIRECTORY]'
command=${1:?$usage} manifest=${2:?$usage}
[[ -f "$manifest" ]] || { echo "Missing $manifest" >&2; exit 1; }
agents="$(dirname -- "$manifest")/agents/$(basename -- "$manifest")"
kind=$(jq -r 'if has("kind") then .kind|tostring else "" end' "$manifest")
manifests=("$manifest")
case "$kind" in
  '') [[ ! -e "$agents" ]] || { echo "$agents exists, but $manifest has no kind" >&2; exit 1; };;
  ops)
    [[ -f "$agents" ]] || { echo "Missing $agents" >&2; exit 1; }
    jq -e --slurpfile ops "$manifest" '.kind=="agents" and .version==$ops[0].version' "$agents" >/dev/null || { echo "$agents is not the Agents manifest of $manifest" >&2; exit 1; }
    jq -e --slurpfile ops "$manifest" '
      .agentPackage==$ops[0].components.magnus.agentPackage and
      .reviewedExtensions==$ops[0].components.magnus.reviewedExtensions
    ' "$agents" >/dev/null || { echo 'The Agents manifest differs from the Ops native agent pins' >&2; exit 1; }
    shared_mismatch=$(jq -r --slurpfile ops "$manifest" '
      $ops[0].components as $shared | .components | to_entries[] |
      select($shared[.key]!=null and
        (if .key=="hivexui" then ($shared[.key]|del(.image))!=(.value|del(.image)) else $shared[.key]!=.value end)) | .key
    ' "$agents")
    [[ -z "$shared_mismatch" ]] || { printf 'Shared components differ between the Ops and Agents manifests:\n%s\n' "$shared_mismatch" >&2; exit 1; }
    manifests+=("$agents");;
  *) echo "$manifest is of kind $kind; a release is read from its Ops manifest" >&2; exit 1;;
esac
case "$command" in
  list) printf '%s\n' "${manifests[@]}";;
  image)
    product=${3:?$usage}
    jq -rs --arg name "$product" '(.[1].components // {}) as $agents | (.[0].components // {}) as $ops |
      if $name=="hivexui-agents" then $agents.hivexui.image
      elif $name=="chat-migrator" then ($agents.chattermost // $ops.chattermost).initialization.image
      else ($ops[$name] // $agents[$name]).image end' "${manifests[@]}";;
  notes)
    printf -- '- Controller source SHA-256: `%s`\n' "$(jq -r .controllerSHA256 "$manifest")"
    jq -rs '(map(.components)|add).magnus.reviewedExtensions // empty|"- Signed reviewed-extension list: version \(.version), SHA-256 `\(.sha256)` (attached with its signature)"' "${manifests[@]}"
    if [[ -z "$kind" ]]; then
      printf '\n| Component | Version | Image |\n|---|---|---|\n'
      jq -r '.components|to_entries[]|"| \(.key) | \(.value.version) | `\(.value.image)` |"' "$manifest"
      jq -r '.components.chattermost.initialization.image // empty|"| chattermost-migrator | | `\(.)` |"' "$manifest"
    else
      name=$(basename -- "$manifest")
      printf -- '- Two signed manifests: the Ops manifest `%s` and the Agents manifest, attached as `agents-%s` (`releases/agents/%s` in the tagged tree), each with its signature\n' "$name" "$name" "$name"
      printf '\n| Component | Server | Version | Image |\n|---|---|---|---|\n'
      jq -rs '[.[]|.kind as $kind|.components|to_entries[]|{name:.key,kind:$kind,version:.value.version,image:.value.image,migrator:(.value.initialization.image // null)}]|
        group_by(.name,.image)[]|(map(.kind)|join(", ")) as $kinds|.[0]|
        "| \(.name) | \($kinds) | \(.version) | `\(.image)` |", (select(.migrator!=null)|"| \(.name)-migrator | \($kinds) | | `\(.migrator)` |")' "${manifests[@]}"
    fi;;
  assets)
    directory=${3:?$usage}
    [[ -d "$directory" ]] || { echo "Missing directory $directory" >&2; exit 1; }
    for file in "${manifests[@]}"; do [[ -f "$file.sig" ]] || { echo "Missing $file.sig" >&2; exit 1; }; done
    printf '%s\n' "$manifest" "$manifest.sig"
    if [[ "$kind" == ops ]]; then
      copy="$directory/agents-$(basename -- "$manifest")"
      cp -- "$agents" "$copy"; cp -- "$agents.sig" "$copy.sig"
      printf '%s\n' "$copy" "$copy.sig"
    fi
    # The signed reviewed-extension list, when the release pins one: standalone Magnus nodes
    # install these two assets with magnus-agent reviewed-extensions install (docs/RELEASING.md).
    if jq -es '(map(.components)|add).magnus.reviewedExtensions!=null' "${manifests[@]}" >/dev/null; then
      list="${manifest%.json}.reviewed-extensions.json"
      for file in "$list" "$list.sig"; do [[ -f "$file" ]] || { echo "Missing $file" >&2; exit 1; }; done
      printf '%s\n' "$list" "$list.sig"
    fi;;
  *) echo "$usage" >&2; exit 2;;
esac

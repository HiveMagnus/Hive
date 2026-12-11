#!/usr/bin/env bash
# Run only the existing coordinator, against the exact installed Ops release.
set -Eeuo pipefail
read -r input
refuse() { printf 'Hive linked native backup: %s\n' "$*" >&2; exit 1; }
directory=$(jq -er .directory <<< "$input")
[[ "$directory" == "$(realpath -e -- "$directory")" && -d "$directory" ]] || refuse 'The Ops installation directory is missing or unsafe'
for file in installation.json receipt.json compose.json; do
  [[ -f "$directory/$file" && ! -L "$directory/$file" ]] || refuse 'The Ops installation receipt or Compose file is missing'
done
if ! jq -e --slurpfile installed "$directory/installation.json" --slurpfile release "$directory/receipt.json" '
  .kind=="ops" and .hasMagnus and .hasConsole and
  $installed[0].installation==.installation and $installed[0].host==.host and
  $release[0].version==.version and $release[0].digest==.digest
' <<< "$input" >/dev/null; then refuse 'The installed Ops release or ownership differs from its signed plan'; fi
compose=(docker --host unix:///var/run/docker.sock compose -f "$directory/compose.json")
running=$("${compose[@]}" ps -q magnus) || refuse 'Could not inspect the Ops Magnus container'
[[ "$running" =~ ^[a-f0-9]{12,64}$ ]] || refuse 'The Ops Magnus container must be running'
image=$(jq -er '.nativeFenceImage | select(test("^[a-zA-Z0-9./:_-]+@sha256:[a-f0-9]{64}$"))' <<< "$input")
active=$(docker --host unix:///var/run/docker.sock inspect -f '{{.Config.Image}}' "$running") || refuse 'Could not inspect the running Ops Magnus image'
[[ "$active" == "$image" ]] || refuse 'The running Ops Magnus image differs from the signed release'
if ! jq -e '.nativeFence!=null' <<< "$input" >/dev/null; then exit 0; fi
code=$(jq -er .nativeBackupTool <<< "$input" | base64 -d) || refuse 'The native backup coordinator is unavailable'
jq -ce .nativeFence <<< "$input" |
  docker --host unix:///var/run/docker.sock exec -i "$running" \
    node --input-type=module -e "$code" -- --hive-native-backup

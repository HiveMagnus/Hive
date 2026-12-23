#!/usr/bin/env bash
# Fixture only. Review the sole input that changed between the two signed
# releases before requesting a new 4.0.20 recovery plan. Never edit a pin.
set -Eeuo pipefail
umask 077
output=$1
installation=$2
archive=$3
version=$4
[[ "$version" == 4.1.0 || "$version" == 4.1.1 ]]
[[ "$installation" =~ ^agents-[a-f0-9]{10}$ && "$archive" =~ ^pre-upgrade-[0-9]{14}-[a-f0-9]{8}$ ]]
directory="$output/$installation"
cd "$directory"
HIVE_CONFIG="$directory.json"
old="$output/previous/controller"
new="$output/controller"
backup="backups/$archive/state.tar.gz"
oldplan=$(jq -er 'select(.verified and .release.version=="4.0.20") | .release.plan' "backups/$archive/receipt.json")
newplan=$(jq -er --arg version "$version" 'select(.version==$version) | .plan' receipt.json)
[[ "$oldplan" =~ ^[a-f0-9]{64}$ && "$newplan" =~ ^[a-f0-9]{64}$ && "$oldplan" != "$newplan" ]]
template() (
  HIVE_ROOT=$1
  source "$HIVE_ROOT/scripts/suite/controller.sh"
  hive_ingress_template
)
before=$(template "$old")
after=$(template "$new")
file="$directory/config/ingress/Caddyfile"
cmp "$file.previous" <(base64 -d <<< "$before")
cmp "$file" <(base64 -d <<< "$after")
cmp "$file" <(sudo -n tar -xOzf "$backup" config/ingress/Caddyfile)
[[ "$(sha256sum < "$file" | cut -d' ' -f1)" == "$(jq -er --arg path "$file" '.files[$path]' config/.initializer/receipt.json)" ]]

source "$new/scripts/suite/input-artifacts-host.sh"
newpin=$(jq -er .sha256 "deployment-inputs.$newplan.json")
oldpin=$(jq -er .sha256 "deployment-inputs.$oldplan.json")
[[ "$(deployment_inputs_digest compose.json)" == "$newpin" ]]
# Recompute the archived definition once against the live inputs and once
# with only the previous template substituted by the signed rehearsal tool.
scratch=$(mktemp)
trap 'rm -f -- "$scratch"' EXIT
sudo -n tar -xOzf "$backup" compose.json > "$scratch"
direct=$(deployment_inputs_digest "$scratch")
[[ "$direct" != "$oldpin" ]]
input=$(jq -nc --arg installation "$installation" --arg template "$before" '
  {installation:$installation,kind:"agents",operation:"rehearse",placements:{ingress:{}},
   console:{host:"control"},host:"control",ingressTemplate:$template}')
[[ "$(deployment_inputs_digest "$scratch")" == "$oldpin" ]]
echo 'Verified the only changed Agent deployment input is the signed ingress template'

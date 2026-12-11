#!/usr/bin/env bash
# Read the reviewed TLS pair on the proposed Agent host into the private rehearsal transport.
set -Eeuo pipefail
set +x +v
read -r input
certificate=$(jq -er '.bootstrap.certificateFile' <<< "$input")
private_key=$(jq -er '.bootstrap.privateKeyFile' <<< "$input")
for path in "$certificate" "$private_key"; do
  [[ -f "$path" && -r "$path" && "$path" == "$(realpath -e -- "$path")" &&
     $(stat -c %s "$path") -le 65536 ]] || { printf 'Hive: The Agent TLS pair must use readable regular files\n' >&2; exit 1; }
done
(( (8#$(stat -c %a "$private_key") & 077)==0 )) || { printf 'Hive: The Agent private key must be owner-only\n' >&2; exit 1; }
jq -nce --rawfile certificate "$certificate" --rawfile privateKey "$private_key" '{$certificate,$privateKey}'

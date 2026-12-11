#!/usr/bin/env bash
# Read-only preflight for the first, co-located split of an installed bridge.
set -Eeuo pipefail
read -r input
refuse() { printf 'Hive split preflight: %s\n' "$*" >&2; exit 1; }
canonical_file() {
  [[ -f "$1" && -r "$1" && "$1" == "$(realpath -e -- "$1")" ]]
}

# A file bind exposes the inode inside the container without its host parent directories.
bind_readable_by() {
  local path=$1 user=$2 attributes mode uid gid mask
  attributes=$(stat -c '%a %u %g' -- "$path") || return 1
  read -r mode uid gid <<< "$attributes"
  if [[ "${user%%:*}" == "$uid" ]]; then mask=0400
  elif [[ "${user#*:}" == "$gid" ]]; then mask=0040
  else mask=0004
  fi
  (( (8#$mode & mask) != 0 ))
}

certificate_pair() {
  local origin=$1 certificate=$2 key=$3 host option=-verify_hostname pub key_pub
  host=${origin#https://}; host=${host%%:*}
  if [[ "$host" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then option=-verify_ip; fi
  canonical_file "$certificate" && canonical_file "$key" || refuse 'A console certificate or key is missing, unreadable or reached through a symlink'
  (( (8#$(stat -c %a "$key") & 077)==0 )) || refuse 'The console private key must be owner-only'
  openssl verify -partial_chain -trusted "$certificate" "$option" "$host" "$certificate" >/dev/null 2>&1 ||
    refuse 'A console certificate is invalid for its configured origin'
  openssl x509 -in "$certificate" -noout -checkend 86400 >/dev/null 2>&1 || refuse 'A console certificate expires within one day'
  pub=$(openssl x509 -in "$certificate" -pubkey -noout | openssl pkey -pubin -outform DER | sha256sum) ||
    refuse 'Could not read the console certificate public key'
  key_pub=$(openssl pkey -in "$key" -passin pass: -pubout -outform DER 2>/dev/null | sha256sum) ||
    refuse 'Could not read the console private key'
  [[ "$pub" == "$key_pub" ]] || refuse 'The console certificate and private key do not match'
}

for tool in jq docker ss openssl realpath sha256sum stat df find; do
  command -v "$tool" >/dev/null || refuse "Required tool missing on the bridge host: $tool"
done
bridge=$(jq -er .directory <<< "$input")
target=$(jq -er .splitPreflight.directory <<< "$input")
[[ -d "$bridge" && "$bridge" == "$(realpath -e -- "$bridge")" ]] || refuse 'The bridge directory must be canonical'
[[ "$target" == "$(realpath -m -- "$target")" ]] || refuse 'The Agent directory must be canonical'
if [[ -e "$target" ]]; then
  [[ -d "$target" && -r "$target" && -w "$target" && -x "$target" ]] || refuse 'Provide a writable Agent directory'
  entry=$(find "$target" -mindepth 1 -maxdepth 1 -print -quit) || refuse 'Could not inspect the Agent directory'
  [[ -z "$entry" ]] || refuse 'The proposed Agent directory already contains files'
fi
parent=$target
while [[ ! -d "$parent" && "$parent" != / ]]; do parent=$(dirname -- "$parent"); done
[[ -w "$parent" && -x "$parent" ]] || refuse 'Prepare an empty writable Agent directory on the bridge host'
available=$(df -Pm -- "$parent" | awk 'NR==2 {print $4}') || refuse 'Could not measure free space for the Agent directory'
minimum=$(jq -er .splitPreflight.minimumFreeMiB <<< "$input")
[[ "$available" =~ ^[0-9]+$ ]] && (( available >= minimum )) || refuse 'The Agent directory has less than the configured minimum free space'

for file in installation.json receipt.json compose.json; do
  canonical_file "$bridge/$file" || refuse 'The bridge ownership, release receipt and active Compose definition must be present'
done
source_bridge=$(jq -ce --slurpfile owner "$bridge/installation.json" --slurpfile release "$bridge/receipt.json" \
  --slurpfile compose "$bridge/compose.json" '
  $owner[0] as $owner | $release[0] as $release |
  select($owner.schema==1 and $owner.installation==.installation and $owner.host==.host and
    ($owner.uuid|type=="string" and length>0) and $release.version==.version and $release.digest==.digest and
    ($release.plan|type=="string" and test("^[a-f0-9]{64}$")) and ($compose[0].services|keys)==(.placements|keys)) |
  {installationUUID:$owner.uuid,manifestDigest:$release.digest,installedPlanDigest:$release.plan}
' <<< "$input") || refuse 'The active bridge ownership, release or service set differs from the signed plan'
if [[ -e "$bridge/transaction.json" || -L "$bridge/transaction.json" ]]; then
  canonical_file "$bridge/transaction.json" && jq -e '.phase|IN("complete","aborted")' "$bridge/transaction.json" >/dev/null ||
    refuse 'The bridge has another transaction requiring completion or recovery'
fi
expected_ports=$(jq -ce '
  .console as $console |
  [{target:8443,published:($console.httpsPort|tostring)}, ($console.nativeListeners[]? | {target:.port,published:(.port|tostring)})] |
  map(. + {host_ip:$console.bindAddress,protocol:"tcp"}) | sort_by(.target,.published)
' <<< "$input")
jq -e --argjson expected "$expected_ports" '
  (.services.ingress.ports | map({target,published:(.published|tostring),host_ip,protocol}) | sort_by(.target,.published))==$expected
' "$bridge/compose.json" >/dev/null || refuse 'The installed bridge Compose listeners differ from the retained listener configuration'

ingress=$(jq -er '.placements.ingress.configDirectory' <<< "$input")
ops_cert="$ingress/console.crt"
certificate_pair "$(jq -er .origin <<< "$input")" "$ops_cert" "$ingress/console.key"
certificate_pair "$(jq -er .splitPreflight.origin <<< "$input")" \
  "$(jq -er .splitPreflight.certificate <<< "$input")" "$(jq -er .splitPreflight.privateKey <<< "$input")"
ops_ca=$(jq -er .splitPreflight.opsCA <<< "$input")
configured_ca=$(jq -er .splitPreflight.configuredOpsCA <<< "$input")
for ca in "$ops_ca" "$configured_ca"; do
  canonical_file "$ca" && (( $(stat -c %s "$ca") <= 49152 )) || refuse 'The Ops CA must be a bounded regular file'
done
agent_anchor=$(openssl x509 -in "$ops_ca" -outform PEM 2>/dev/null) || refuse 'Invalid Agent pin for the Ops CA'
ops_anchor=$(openssl x509 -in "$configured_ca" -outform PEM 2>/dev/null) || refuse 'Invalid Ops link CA'
[[ "$agent_anchor" == "$ops_anchor" ]] || refuse 'The Agent pin and the Ops link CA differ'
openssl verify -partial_chain -trusted <(printf '%s\n' "$ops_anchor") -untrusted "$ops_cert" "$ops_cert" >/dev/null 2>&1 ||
  refuse 'The current Ops certificate does not chain to the configured link CA'
ingress_user=$(jq -er '.splitPreflight.ingressUser | select(type=="string" and test("^[1-9][0-9]*:[1-9][0-9]*$"))' <<< "$input") ||
  refuse 'The signed Agent ingress needs a numeric non-root UID:GID'
bind_readable_by "$ops_ca" "$ingress_user" ||
  refuse "The public certificate in Agent ops.caFile must be readable by the signed ingress UID:GID ($ingress_user)"

docker_host=(docker --host unix:///var/run/docker.sock)
"${docker_host[@]}" info >/dev/null || refuse 'Local Docker is not reachable on the bridge host'
bridge_ingress=$("${docker_host[@]}" compose -f "$bridge/compose.json" ps -q ingress) || refuse 'Could not inspect the bridge ingress'
[[ "$bridge_ingress" =~ ^[a-f0-9]{12,64}$ ]] || refuse 'The bridge ingress must have one running container'
"${docker_host[@]}" inspect -f '{{json .NetworkSettings.Ports}}' "$bridge_ingress" |
  jq -e --argjson expected "$expected_ports" '
    . as $actual | all($expected[]; . as $wanted |
      any($actual[($wanted.target|tostring)+"/tcp"][]?; .HostIp==$wanted.host_ip and .HostPort==$wanted.published))
  ' >/dev/null || refuse 'The running bridge ingress does not publish the retained listeners'
project=$(jq -er '.splitPreflight|.installation+"-"+.host' <<< "$input")
reserved=$("${docker_host[@]}" ps -aq --filter "label=com.docker.compose.project=$project") || refuse 'Could not check the Agent Compose project'
[[ -z "$reserved" ]] || refuse 'An existing container already uses the Agent Compose project'

# Inspect the live port map as well as host listeners. Docker can publish a port without
# a host listener when its userland proxy is disabled.
running=$("${docker_host[@]}" ps -q) || refuse 'Could not list running containers'
published=''
if [[ -n "$running" ]]; then
  mapfile -t containers <<< "$running"
  published=$("${docker_host[@]}" inspect -f '{{json .NetworkSettings.Ports}}' "${containers[@]}" |
    jq -rs '[.[] // {} | to_entries[] | select(.key|endswith("/tcp")) | .value[]? | [.HostIp,.HostPort]]') ||
    refuse 'Could not read the published container ports'
fi
bind=$(jq -er .splitPreflight.console.bindAddress <<< "$input")
while IFS= read -r port; do
  listeners=$(ss -H -ltn "sport = :$port") || refuse "Could not inspect Agent port $port"
  if awk -v bind="$bind" '
    {address=$4; sub(/:[0-9]+$/, "", address); gsub(/[\[\]]/, "", address); sub(/^::ffff:/,"",address)
     if (address==bind || address=="*" || address=="::" || (bind=="0.0.0.0" && address~"\\.") ||
         (address=="0.0.0.0" && bind~"\\.") || bind=="::") matchFound=1}
    END {exit !matchFound}
  ' <<< "$listeners"; then refuse "Agent TCP port $port conflicts with a host listener"; fi
  if [[ -n "$published" ]] && jq -e --arg bind "$bind" --arg port "$port" '
    any(.[]; (.[0]|ltrimstr("::ffff:")) as $address |
      .[1]==$port and ($address=="" or $address==$bind or $address=="::" or $bind=="::" or
        ($bind=="0.0.0.0" and ($address|contains("."))) or ($address=="0.0.0.0" and ($bind|contains(".")))))
  ' <<< "$published" >/dev/null; then refuse "Agent TCP port $port conflicts with a published container port"; fi
done < <(jq -r '.splitPreflight.console|.httpsPort,.nativeListeners[].port' <<< "$input")

jq -c --argjson source "$source_bridge" '{schema:1,stage:"preflight-passed",bridge:{installation,version,digest},
  sourceBridge:$source,agents:{installation:.splitPreflight.installation,origin:.splitPreflight.origin}}' <<< "$input"

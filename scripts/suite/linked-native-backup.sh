#!/usr/bin/env bash

# The two configurations name different installations. Validate Ops independently
# and pin its configuration bytes, transport and release for this lifecycle.
hive_linked_native_ops_plan() (
  local agent=$HIVE_CONFIG config=$1
  jq -e '.kind=="agents" and (.hosts|length)==1' "$agent" >/dev/null ||
    hive_die 'Linked native recovery needs a single-host Agent installation'
  local peer_version
  peer_version=$(jq -er .release "$config")
  if [[ "$peer_version" == "$HIVE_VERSION" && "$peer_version" =~ -rc\.[0-9]+\.[a-f0-9]{12}$ &&
        "$HIVE_MANIFEST" == */agents/*.json && "$HIVE_TRUST_KEY" != "$HIVE_ROOT/trust/publisher.pub" ]]; then
    # Only the paired Ops candidate, under the same explicit lab trust.
    HIVE_MANIFEST="${HIVE_MANIFEST%/agents/*}/${HIVE_MANIFEST##*/}"
    HIVE_SIGNATURE="$HIVE_MANIFEST.sig"
  else
    HIVE_MANIFEST='' HIVE_SIGNATURE='' HIVE_TRUST_KEY="$HIVE_ROOT/trust/publisher.pub"
  fi
  HIVE_CONFIG=$config HIVE_VERSION=$peer_version
  hive_registry_configuration plan
  hive_validate
  hive_manifest linked-ops-backup
  jq -ce --slurpfile agent "$agent" --slurpfile manifest "$HIVE_MANIFEST" '
    $agent[0] as $agent |
    select(.kind=="ops" and (.origin|sub(":443$";""))==($agent.ops.url|sub(":443$";"")) and .installation==$agent.ops.installation and .tenant==$agent.tenant and
      .components.magnus!=null and .components.magnus.host==.console.host and
      ($manifest[0].link.accepts|index($agent.ops.linkProtocol)!=null)) |
    [.console.nativeListeners[]?|select(.component=="magnus")|.port] | select(length<=1)
  ' "$HIVE_CONFIG" | jq -c --slurpfile ops "$HIVE_CONFIG" --slurpfile agent "$agent" \
    --slurpfile manifest "$HIVE_MANIFEST" \
    --arg version "$HIVE_VERSION" --arg digest "$HIVE_MANIFEST_DIGEST" --arg plan "$HIVE_PLAN_DIGEST" '
    def name: sub("^https://";"") | split(":")[0] | ascii_downcase;
    . as $legacy | $ops[0] as $ops | $agent[0] as $agent |
    {$version,$digest,$plan,host:$ops.console.host,installation:$ops.installation,image:$manifest[0].components.magnus.image,
     nodeFqdn:($agent.origin|name),agentServerId:($agent.ops.agentServerId // $agent.installation),
     controlURL:$ops.origin} +
    (if ($legacy|length)==1 then {legacyControlURL:("https://"+($ops.origin|name)+":"+($legacy[0]|tostring))} else {} end)
  '
)

hive_linked_native_prepare() {
  local config=${HIVE_LINKED_NATIVE_OPS_CONFIG:?}
  [[ -f "$config" && ! -L "$config" && -r "$config" ]] || hive_die 'Provide the owning Ops installation configuration file'
  HIVE_LINKED_NATIVE_OPS_CONFIG=$(realpath -e -- "$config") || hive_die 'Could not resolve the Ops configuration'
  HIVE_LINKED_NATIVE_OPS_SHA=$(sha256sum -- "$HIVE_LINKED_NATIVE_OPS_CONFIG" | cut -d ' ' -f1)
  HIVE_LINKED_NATIVE_CONTEXT=$(hive_linked_native_ops_plan "$HIVE_LINKED_NATIVE_OPS_CONFIG") ||
    hive_die 'Linked native recovery needs the matching signed Ops configuration and its HTTPS origin'
  if [[ "$HIVE_OPERATION" != rehearse ]]; then
    hive_linked_native_ops_call null >/dev/null || hive_die 'The linked Ops backup coordinator preflight failed'
  fi
}

hive_linked_native_ops_call() (
  local context=$HIVE_LINKED_NATIVE_CONTEXT host
  local HIVE_CONFIG=$HIVE_LINKED_NATIVE_OPS_CONFIG HIVE_MANIFEST='' HIVE_LINKED_NATIVE_FRAME=null
  local HIVE_HOST_LOCAL_SUDO=false HIVE_HOST_REMOTE_SUDO=false HIVE_HOST_SUDO_FILE='' HIVE_HOST_STDIN_FILE='' HIVE_HOST_SECRET_FILE=''
  local HIVE_VERSION HIVE_ID HIVE_MANIFEST_DIGEST HIVE_PLAN_DIGEST
  [[ $(sha256sum -- "$HIVE_CONFIG" | cut -d ' ' -f1) == "$HIVE_LINKED_NATIVE_OPS_SHA" ]] ||
    hive_die 'The Ops configuration changed during linked native recovery'
  host=$(jq -er .host <<< "$context")
  HIVE_VERSION=$(jq -er .version <<< "$context")
  HIVE_ID=$(jq -er .installation <<< "$context")
  HIVE_MANIFEST_DIGEST=$(jq -er .digest <<< "$context")
  HIVE_PLAN_DIGEST=$(jq -er .plan <<< "$context")
  if jq -e --arg host "$host" '.hosts[$host].target=="local"' "$HIVE_CONFIG" >/dev/null; then
    if [[ $(id -u) != 0 ]]; then
      local directory
      directory=$(jq -er --arg host "$host" '.hosts[$host].directory' "$HIVE_CONFIG")
      if [[ ! -r "$directory/receipt.json" ]] || jq -e --arg host "$host" '.hosts[$host].sudoPasswordFile!=null' "$HIVE_CONFIG" >/dev/null; then
        HIVE_HOST_LOCAL_SUDO=true
      fi
    fi
  else HIVE_HOST_REMOTE_SUDO=true; fi
  HIVE_LINKED_NATIVE_FENCE=$1 HIVE_LINKED_NATIVE_FENCE_IMAGE=$(jq -er .image <<< "$context") HIVE_HOST_ACTION=linked-native-fence \
    hive_host "$host" "$(cat "$HIVE_ROOT/scripts/suite/linked-native-fence-host.sh")"
)

# Relay only typed backup-fence requests for this Agent's canonical binding over
# the operator's existing transports. Neither host receives the other's SSH access.
hive_linked_native_host() (
  local host=$1 script=$2 scratch nonce prefix line request response worker incoming outgoing status=0
  local HIVE_HOST_STDIN_FILE=''
  umask 077
  scratch=$(mktemp -d)
  trap 'unlink "$scratch/in"; unlink "$scratch/out"; rmdir "$scratch"' EXIT
  mkfifo -m 600 "$scratch/in" "$scratch/out"
  nonce=$(openssl rand -hex 16)
  prefix="HIVE_NATIVE_FENCE_$nonce "
  HIVE_LINKED_NATIVE_FRAME=$(jq -c --arg nonce "$nonce" '{nonce:$nonce,nodeFqdn,agentServerId,controlURL} + (if .legacyControlURL then {legacyControlURL} else {} end)' <<< "$HIVE_LINKED_NATIVE_CONTEXT")
  hive_host "$host" "$script" < "$scratch/in" > "$scratch/out" &
  worker=$!
  exec {outgoing}>"$scratch/in"
  exec {incoming}<"$scratch/out"
  while IFS= read -r line <&"$incoming" || [[ -n "$line" ]]; do
    if [[ "$line" != "$prefix"* ]]; then printf '%s\n' "$line"; continue; fi
    request=${line#"$prefix"}
    response=null
    if ((${#request}<=4096)) && jq -e --argjson context "$HIVE_LINKED_NATIVE_CONTEXT" '
      type=="object" and keys==["action","agentServerId","nodeFqdn","nodeId","session"] and
      (.action|IN("reserve","verify","release")) and .agentServerId==$context.agentServerId and .nodeFqdn==$context.nodeFqdn and
      (.nodeId|type=="string" and test("^[A-Za-z0-9_-]{1,128}$")) and
      (.session|type=="string" and test("^[a-f0-9-]{36}$"))
    ' <<< "$request" >/dev/null 2>&1; then
      response=$(hive_linked_native_ops_call "$request") &&
        response=$(jq -ce 'select(type=="object" and .verified==true)' <<< "$response") || response=null
    fi
    printf '%s\n' "$response" >&"$outgoing" || break
  done
  exec {outgoing}>&- {incoming}<&-
  wait "$worker" || status=$?
  return "$status"
)

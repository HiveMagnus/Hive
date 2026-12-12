#!/usr/bin/env bash

hive_v4_sources() {
  local ranges_input
  hive_prompt ranges_input "$1" "${2:-}"
  jq -nc --arg ranges "$ranges_input" '$ranges|split(",")|map(gsub("^ +| +$";"")|select(length>0))'
}

hive_v4_link_trust_anchor() (
  local target=$1 certificate=$2 hostname=${3#https://} pending
  [[ ${HIVE_SETUP_TAILSCALE:-false} == true ]] || { printf '%s\n' "$certificate"; return; }
  pending=$(mktemp "$target.XXXXXX") || return
  trap 'rm -f -- "$pending"' EXIT
  "$HIVE_ROOT/scripts/console-certificate.sh" trust-anchor --cert "$certificate" --name "${hostname%%:*}" > "$pending" &&
    chmod 0644 "$pending" && mv -Tf -- "$pending" "$target" || return
  printf '%s\n' "$target"
)

# hive_configure has verified the initial manifest and publisher key before calling this.
# Decode only the public origin for setup. The signed Registry tool still checks
# the entire token, the configured origin and the supplied CA before joining.
hive_guided_join_token() {
  IFS= read -rs -n 513 -p 'One-time Ops join token: ' HIVE_GUIDED_JOIN_TOKEN || hive_die 'Could not read the join token'
  printf '\n' >&2
}

hive_guided_token_origin() {
  local encoded origin
  [[ ${#HIVE_GUIDED_JOIN_TOKEN} -le 512 && "$HIVE_GUIDED_JOIN_TOKEN" =~ ^hjt_1\.([A-Za-z0-9_-]+)\.[a-f0-9]{64}\.[A-Za-z0-9_-]{43}$ ]] || return 1
  encoded=${BASH_REMATCH[1]}
  while (( ${#encoded} % 4 )); do encoded+='='; done
  origin=$(printf '%s' "$encoded" | tr -- '_-' '/+' | base64 -d) || return 1
  hive_valid_origin "$origin" || return 1
  [[ $(printf '%s' "$origin" | base64 -w0 | tr '+/' '-_') == "$encoded" ]] || return 1
  printf '%s' "$origin"
}

hive_configure_v4() {
  local kind=${HIVE_INSTALL_KIND:-} manifest_kind id tenant saved resume directory origin bind port
  local architecture profile selected certificate private_key authority username email operators clients links nodes
  local tailnet_bind='' default_bind=127.0.0.1 operator_default='127.0.0.1/32,::1/128'
  local ops_origin='' ops_id='' ops_link_port='' temporary output authority_default
  manifest_kind=$(jq -er '.kind|select(IN("ops","agents"))' "$HIVE_MANIFEST") ||
    hive_die 'This release does not contain Hive 4 installation kinds'
  if [[ -z "$kind" && "$manifest_kind" == ops ]]; then
    hive_prompt_valid kind 'Installation kind (ops/agents)' ops 'Choose ops or agents.' hive_valid_choice ops agents
  else kind=${kind:-$manifest_kind}; fi
  if [[ "$kind" != "$manifest_kind" ]]; then
    [[ "$kind" == agents && "$HIVE_MANIFEST" == "$HIVE_ROOT/releases/$HIVE_VERSION.json" ]] ||
      hive_die 'Select the signed manifest for this installation kind'
    HIVE_MANIFEST="$HIVE_ROOT/releases/agents/$HIVE_VERSION.json"
    HIVE_SIGNATURE="$HIVE_MANIFEST.sig"
    [[ -f "$HIVE_MANIFEST" && -f "$HIVE_SIGNATURE" ]] &&
      openssl pkeyutl -verify -pubin -inkey "$HIVE_TRUST_KEY" -rawin -in "$HIVE_MANIFEST" -sigfile "$HIVE_SIGNATURE" >/dev/null 2>&1 ||
      hive_die 'Agents manifest signature verification failed'
  fi
  jq -e --arg kind "$kind" --arg version "$HIVE_VERSION" --arg digest "$(hive_controller_digest)" '
    .schema==1 and .kind==$kind and .version==$version and .controllerSHA256==$digest
  ' "$HIVE_MANIFEST" >/dev/null || hive_die 'The selected Hive 4 manifest does not pin this controller, kind and release'
  HIVE_INSTALL_KIND=$kind
  HIVE_V4_GUIDED=true
  [[ ${HIVE_SETUP_LOCAL:-yes} != no ]] || hive_die 'Hive 4 guided installation runs on its own host. For SSH deployment use a saved configuration.'

  hive_prompt_valid id 'Installation name' "$([[ "$kind" != ops ]] || printf ops)" 'Enter a lowercase installation ID.' hive_valid_id
  saved="${XDG_CONFIG_HOME:-${HOME:-$PWD}/.config}/hive/$id/installation.json"
  if [[ -e "$saved" || -L "$saved" ]]; then
    [[ -f "$saved" && ! -L "$saved" ]] || hive_die 'Unsafe saved configuration'
    jq -e --arg kind "$kind" --arg version "$HIVE_VERSION" '.kind==$kind and .release==$version' "$saved" >/dev/null ||
      hive_die 'The saved installation has a different kind or release'
    hive_prompt resume 'Continue with the saved configuration (yes/no)' yes
    [[ "$resume" == yes ]] || hive_die 'Choose another installation name'
    HIVE_CONFIG=$saved
    hive_setup_resume "$saved"
    return
  fi
  hive_prompt_valid tenant 'Tenant name' "$id" 'Enter the same lowercase tenant ID for Ops and its Agent servers.' hive_valid_id
  hive_prompt_valid directory 'Installation directory on this host' "/opt/$id" 'Enter a canonical absolute directory such as /opt/hive.' hive_valid_directory
  hive_setup_directory "$directory"
  hive_writable_directory "$directory" || hive_die 'The installation directory must be writable on this host'
  case $(uname -m) in x86_64) architecture=amd64;; aarch64) architecture=arm64;; *) hive_die 'Hive 4 requires AMD64 or ARM64';; esac
  hive_setup_origin
  hive_prompt_valid origin 'Console HTTPS origin' "${HIVE_SETUP_ORIGIN:-}" 'Enter an HTTPS origin, such as https://agents.example.com.' hive_valid_origin
  # Match the local MagicDNS origin, never infer access from a hostname suffix.
  if hive_setup_uses_tailscale "$origin" && tailnet_bind=$(tailscale ip -4 2>/dev/null) &&
      hive_valid_bind "$tailnet_bind" && [[ "$tailnet_bind" =~ ^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\. ]]; then
    default_bind=tailscale
    printf 'The default binds HTTPS to this host’s Tailscale address (%s). Users on your tailnet can reach sign-in. Hive permissions still apply.\n' "$tailnet_bind"
  else
    tailnet_bind=''
    printf 'Loopback is local only. For remote users enter the HTTPS interface address and their trusted source CIDRs.\n'
  fi
  hive_prompt_valid bind 'HTTPS bind address' "$default_bind" "Enter an IPv4 address, :: or ::1${tailnet_bind:+, or tailscale}." hive_valid_bind_answer
  if [[ "$bind" == tailscale ]]; then bind=$tailnet_bind; fi
  if [[ "$bind" == "$tailnet_bind" ]]; then
    operator_default=100.64.0.0/10
  elif [[ "$bind" != 127.* && "$bind" != ::1 ]]; then
    operator_default=''
  fi
  port=${origin#https://}
  if [[ "$port" == *:* ]]; then port=${port##*:}; else port=443; fi
  hive_prompt_valid port 'HTTPS listener port' "$port" 'Enter a port from 1 to 65535.' hive_valid_port
  hive_setup_certificate "$origin"
  certificate=${HIVE_SETUP_CERTIFICATE:-}
  private_key=${HIVE_SETUP_PRIVATE_KEY:-}
  [[ -n "$certificate" ]] || hive_prompt_valid certificate 'Console certificate file on this host' '' 'Enter an absolute file path.' hive_valid_directory
  [[ -n "$private_key" ]] || hive_prompt_valid private_key 'Protected console private key file on this host' '' 'Enter an absolute file path.' hive_valid_directory
  hive_prompt_valid username 'Bootstrap account name' admin 'Enter a username.' hive_valid_username
  hive_prompt_valid email 'Bootstrap account email' '' 'Enter an email address such as alice@example.com.' hive_valid_email
  printf 'Operator sources can reach this UI. Agent users also need access to the Ops sign-in origin.\n'
  while :; do
    operators=$(hive_v4_sources 'Operator source CIDRs (comma separated)' "$operator_default")
    [[ "$operators" != '[]' ]] && break
    printf 'Enter the trusted source networks for this console.\n' >&2
  done
  nodes=$(hive_v4_sources 'Managed node source CIDRs (blank for none)')
  if [[ "$kind" == ops ]]; then
    profile=core
    authority_default=$(hive_v4_link_trust_anchor "$directory/ops-link-ca.pem" "$certificate" "$origin") || authority_default=''
    hive_prompt_valid authority 'Public CA certificate to pin for this Ops console' "$authority_default" 'Enter an absolute file path.' hive_valid_directory
    clients=$(hive_v4_sources 'Additional browser sign-in source CIDRs (blank for none)')
    links=$(hive_v4_sources 'Linked Agent server source CIDRs (blank for none)')
    hive_prompt ops_link_port 'Magnus API listener port for Agent nodes (none to disable)' "$([[ $port == 4000 ]] && printf 4001 || printf 4000)"
    if [[ "$ops_link_port" == none ]]; then ops_link_port=''; fi
    [[ -z "$ops_link_port" ]] || { hive_valid_port "$ops_link_port" && [[ "$ops_link_port" != "$port" ]]; } ||
      hive_die 'Magnus needs a different valid listener port'
  else
    hive_prompt_valid profile 'Agent product profile (core/full)' core 'Choose core or full.' hive_valid_choice core full
    hive_guided_join_token
    ops_origin=$(hive_guided_token_origin) || hive_die 'Invalid Ops join token. Request a new one in Agent servers.'
    printf 'Ops address from the join token: %s\n' "$ops_origin"
    hive_prompt_valid ops_id 'Ops installation name' ops 'Enter the exact Ops installation ID.' hive_valid_id
    hive_prompt_valid authority 'Public CA certificate pinned by the Ops join token' '' 'Enter an absolute file path.' hive_valid_directory
    clients=$(hive_v4_sources 'Agent console client source CIDRs (blank for none)')
    links=$(hive_v4_sources 'Ops source CIDRs for product access (blank for none)')
  fi
  selected=$(jq -cer --arg profile "$profile" '.profiles[$profile]|select(type=="array" and length>0)' "$HIVE_MANIFEST")
  temporary=$(mktemp)
  jq -n --arg kind "$kind" --arg id "$id" --arg tenant "$tenant" --arg version "$HIVE_VERSION" --arg directory "$directory" \
    --arg arch "$architecture" --arg profile "$profile" --arg origin "$origin" --arg bind "$bind" --arg port "$port" \
    --arg certificate "$certificate" --arg key "$private_key" --arg username "$username" --arg email "$email" \
    --arg ops "$ops_origin" --arg opsId "$ops_id" --arg authority "$authority" --arg listener "$ops_link_port" \
    --argjson operators "$operators" --argjson nodes "$nodes" --argjson clients "$clients" --argjson links "$links" \
    --argjson selected "$selected" --slurpfile release "$HIVE_MANIFEST" '
    {schema:1,$kind,installation:$id,$tenant,release:$version,$profile,$origin,
     hosts:{control:{target:"local",$directory,architecture:$arch}},
     components:($selected|map(. as $name|$release[0].components[$name].kind as $type|
       {key:$name,value:({host:"control"}+(if $type=="static-ui" then {} else
         {configDirectory:($directory+"/config/"+$name)} +
         (if $type=="datastore" then {} else {envFile:($directory+"/config/"+$name+".env")} end)
       end))})|from_entries),
     console:({host:"control",bindAddress:$bind,httpsPort:($port|tonumber),runtimeFile:($directory+"/config/runtime.json")} +
       (if $listener!="" then {nativeListeners:[{component:"magnus",port:($listener|tonumber)}]} else {} end)),
     bootstrap:{adminUsername:$username,adminEmail:$email,certificateFile:$certificate,privateKeyFile:$key},
     agents:[],inference:[],firewall:{$operators,$nodes}} |
    if $kind=="ops" then .bootstrap.opsLinkCaFile=$authority | .firewall+={signIn:$clients,links:$links}
    else .ops={url:$ops,installation:$opsId,agentServerId:$id,caFile:$authority,linkProtocol:$release[0].link.protocol} |
      .firewall+={clients:$clients,ops:$links} end
  ' > "$temporary"
  if ! (HIVE_CONFIG=$temporary; hive_validate; hive_manifest); then
    unlink "$temporary"; hive_die 'The guided settings do not match this signed installation'
  fi
  hive_prompt output 'Write protected installation configuration to' "$saved"
  [[ ! -e "$output" && ! -L "$output" ]] || { unlink "$temporary"; hive_die 'Configuration already exists'; }
  install -d -m 700 "$(dirname -- "$output")"
  (set -o noclobber; cat "$temporary" > "$output") || { unlink "$temporary"; hive_die 'Could not create configuration'; }
  unlink "$temporary"
  HIVE_CONFIG=$output
}

hive_guided_agent_join() {
  local status ca authority_default directory origin certificate
  if ! status=$(hive_agent_link read 2>/dev/null); then
    directory=$(jq -er '.hosts[.console.host].directory' "$HIVE_CONFIG")
    origin=$(jq -er '.origin' "$HIVE_CONFIG")
    certificate=$(jq -er '.bootstrap.certificateFile' "$HIVE_CONFIG")
    authority_default=$(hive_v4_link_trust_anchor "$directory/agent-link-ca.pem" "$certificate" "$origin") || authority_default=''
    hive_prompt_valid ca 'Agent console public CA certificate to register with Ops' \
      "$authority_default" 'Enter an absolute certificate file path.' hive_valid_directory
    # A saved configuration can resume without the original prompt.
    if [[ -z "${HIVE_GUIDED_JOIN_TOKEN:-}" ]]; then hive_guided_join_token; fi
    status=$(HIVE_AGENT_JOIN_TOKEN_FILE=- HIVE_AGENT_JOIN_CA_FILE=$ca hive_agent_link join <<< "$HIVE_GUIDED_JOIN_TOKEN") ||
      hive_die 'Join request failed. The saved configuration can resume guided setup.'
    unset HIVE_GUIDED_JOIN_TOKEN
  fi
  if jq -e '.status=="pending"' <<< "$status" >/dev/null; then
    jq -r '"Agent server \(.serverId) is pending. Approve fingerprint \(.keyFingerprint) in Ops."' <<< "$status"
    hive_confirm 'The fingerprint has been approved in Ops. Continue?' || hive_die 'Continue setup after approval using the saved installation name'
    status=$(hive_agent_link read) || hive_die 'Could not verify Ops approval'
  fi
  jq -e '.status=="active"' <<< "$status" >/dev/null || hive_die 'The Agent link still needs Ops approval'
}

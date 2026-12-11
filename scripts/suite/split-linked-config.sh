#!/usr/bin/env bash

# Apply an approved link to the private copy of the Agent product configuration. The tool's
# describe command authenticates to Ops and owns the protected receipt it can reuse offline.
hive_split_configure_agents() (
  set -Eeuo pipefail
  umask 077
  local verified=$1 workspace=$2 spec approved stage product file config ca origin audience auxiliary
  python3 "$HIVE_ROOT/scripts/suite/split-archive.py" verify-preparation "$verified/plan.json" "$workspace" > "$verified/prepared.json"
  workspace=$(realpath -e -- "$workspace")
  [[ ! -L "$workspace/.rehearsal.lock" ]] || hive_die 'Unsafe split rehearsal lock'
  exec 9>"$workspace/.rehearsal.lock"
  flock -xn 9 || hive_die 'This split workspace is already being rehearsed'
  spec="$workspace/agents/compose.rehearsal.json"
  hive_split_render_candidate "$verified/agents.json" "$workspace" > "$verified/agents.compose"
  cmp -s "$spec" "$verified/agents.compose" || hive_die 'The Agent Compose file differs from the verified rehearsal candidate'
  local running
  running=$(docker --host unix:///var/run/docker.sock compose -f "$spec" ps -q) ||
    hive_die 'The local rehearsal project could not be inspected'
  [[ -z "$running" ]] || hive_die 'Stop the restored Agent services before applying the approved link'
  approved="$verified/approved-agent-link.json"
  HIVE_CONFIG=$HIVE_SPLIT_AGENTS_CONFIG
  HIVE_VERSION=$(jq -er .config.release "$verified/agents.json")
  HIVE_MANIFEST="$HIVE_ROOT/releases/agents/$HIVE_VERSION.json"
  HIVE_PLAN_DIGEST=$(jq -er .planDigest "$verified/agents.json")
  HIVE_MANIFEST_DIGEST=$(jq -er .manifestDigest "$verified/agents.json")
  hive_agent_link describe > "$approved"
  jq -e --slurpfile target "$HIVE_CONFIG" '
    $target[0] as $target | .agentOrigin==$target.origin and .opsOrigin==$target.ops.url and
    .link.serverId==($target.ops.agentServerId // $target.installation) and .link.linkProtocol==$target.ops.linkProtocol
  ' "$approved" >/dev/null || hive_die 'The approved link does not match the signed Agent target'
  jq -er '.opsCa' "$approved" > "$verified/ops-ca.pem"
  openssl x509 -in "$verified/ops-ca.pem" -noout || hive_die 'The approved Ops CA is not a certificate'

  source "$HIVE_ROOT/scripts/suite/env-file-host.sh"
  origin=$(jq -er .agentOrigin "$approved")
  local -a products=() sources=() targets=()
  for product in emberpath hivemem hiveskills chattermost emberfold; do
    jq -e --arg product "$product" '.placements[$product]!=null' "$verified/prepared.json" >/dev/null || continue
    file=$(jq -er --arg product "$product" '.services[$product].env_file|select(length==1)|.[0]' "$spec")
    config=$(jq -er --arg product "$product" '.services[$product].volumes|map(select(.target=="/config")|.source)|select(length==1)|.[0]' "$spec")
    hive_split_agent_config_file "$file" "$workspace" ||
      hive_die "The restored environment file for $product is missing or outside its workspace"
    [[ "$config" == "$workspace/agents/config/"* && -d "$config" && "$config" == "$(realpath -e -- "$config")" ]] ||
      hive_die "The restored configuration directory for $product is missing or outside its workspace"
    ca="$config/authority.pem"
    [[ ! -L "$ca" && ( ! -e "$ca" || -f "$ca" ) ]] || hive_die "Unsafe restored CA path for $product"
    audience=$(jq -er --arg product "$product" '.link.audiences[$product] | select(type=="string" and length>0)' "$approved")
    stage="$verified/$product.env"
    cp -- "$file" "$stage"
    if [[ "$product" == emberfold ]]; then
      auxiliary="$config/service.json"
      hive_split_agent_config_file "$auxiliary" "$workspace" || hive_die 'The restored Emberfold service configuration is missing or unsafe'
      jq -e --slurpfile approval "$approved" --arg audience "$audience" '
        select(type=="object") | .oathweave=((.oathweave // {}) + ($approval[0].link |
          {issuer,audience:$audience,jwks_url:.endpoints.jwks}))
      ' "$auxiliary" > "$verified/emberfold-service.json"
      hive_split_agent_setting "$stage" NODE_EXTRA_CA_CERTS /config/authority.pem
      sources+=("$verified/emberfold-service.json")
      targets+=("$auxiliary")
    else
      hive_split_agent_identity "$stage" "$approved" "$audience"
    fi
    if [[ "$product" == emberpath ]]; then
      hive_split_agent_setting "$stage" EMBERPATH_IAM_BRIDGE off
      hive_split_agent_setting "$stage" HIVE_ROUTER_AUTH_MODE os
      hive_env_render_unset "$stage" HIVE_ROUTER_IAM_CLIENT_SECRET > "$stage.next"
      mv -T -- "$stage.next" "$stage"
      hive_split_agent_setting "$stage" PUBLIC_API_URL "$origin"
      hive_split_agent_setting "$stage" PUBLIC_ADMIN_URL "$origin"
      hive_split_agent_setting "$stage" EMBERPATH_STEP_UP_AUDIENCES "$(jq -er '.link.clientIds.browser' "$approved")"
    elif [[ "$product" == hiveskills ]]; then
      hive_split_agent_setting "$stage" HIVE_SKILLS_EXECUTOR_MODE pull
      hive_split_agent_setting "$stage" HIVE_SKILLS_PUBLIC_URL "$origin/api/hiveskills"
    elif [[ "$product" == chattermost ]]; then
      hive_split_agent_chat_origins "$stage" "$origin"
      if [[ $(hive_env_get "$stage" CHATTERMOST_ENV_FILE) == /config/runtime.env ]]; then
        auxiliary="$config/runtime.env"
        hive_split_agent_config_file "$auxiliary" "$workspace" || hive_die 'The restored ChatterMost runtime environment is missing or unsafe'
        cp -- "$auxiliary" "$verified/chattermost-runtime.env"
        hive_split_agent_identity "$verified/chattermost-runtime.env" "$approved" "$audience"
        hive_split_agent_chat_origins "$verified/chattermost-runtime.env" "$origin"
        sources+=("$verified/chattermost-runtime.env")
        targets+=("$auxiliary")
      fi
    fi
    python3 "$HIVE_ROOT/scripts/suite/split-archive.py" extend-authority "$verified/ops-ca.pem" "$ca" > "$verified/$product.ca"
    products+=("$product")
    sources+=("$stage" "$verified/$product.ca")
    targets+=("$file" "$ca")
  done

  local index next mode target
  for index in "${!targets[@]}"; do
    target=${targets[$index]}
    next=$(mktemp "$(dirname -- "$target")/.hive-linked.XXXXXX")
    mode=600
    [[ "$target" == */authority.pem ]] && mode=644
    if install -m "$mode" -- "${sources[$index]}" "$next" &&
       { [[ ! -e "$target" || "$(stat -c '%u:%g' "$target")" == "$(stat -c '%u:%g' "$next")" ]] ||
         chown --reference="$target" -- "$next"; } &&
       mv -T -- "$next" "$target"; then
      continue
    fi
    [[ ! -f "$next" ]] || unlink "$next"
    hive_die 'Could not install the approved link settings into the rehearsal copy'
  done
  jq -n --args '{stage:"agent-products-configured",products:$ARGS.positional}' "${products[@]}"
)

hive_split_agent_config_file() {
  local file=$1 workspace=$2
  [[ "$file" == "$workspace/agents/config/"* && -f "$file" && ! -L "$file" && "$file" == "$(realpath -e -- "$file")" ]] &&
    (( (8#$(stat -c %a "$file") & 077)==0 ))
}

hive_split_agent_identity() {
  local file=$1 approved=$2 audience=$3
  hive_split_agent_setting "$file" OATHWEAVE_ISSUER "$(jq -er '.link.issuer' "$approved")"
  hive_split_agent_setting "$file" OATHWEAVE_JWKS_URL "$(jq -er '.link.endpoints.jwks' "$approved")"
  hive_split_agent_setting "$file" OATHWEAVE_USERINFO_URL "$(jq -er '.link.endpoints.userinfo' "$approved")"
  hive_split_agent_setting "$file" OATHWEAVE_AUDIENCE "$audience"
  hive_split_agent_setting "$file" NODE_EXTRA_CA_CERTS /config/authority.pem
}

hive_split_agent_chat_origins() {
  local file=$1 origin=$2
  hive_split_agent_setting "$file" SERVER_URL "$origin"
  hive_split_agent_setting "$file" OATHWEAVE_BROWSER_ORIGINS_JSON "$(jq -nc --arg origin "$origin" '[$origin]')"
}

hive_split_agent_setting() {
  local file=$1 setting=$2 value=$3
  hive_env_render_set "$file" "$setting" <(printf '%s' "$value") > "$file.next"
  mv -T -- "$file.next" "$file"
}

#!/usr/bin/env bash

# Apply an approved link to the private copy of the Agent product configuration. The tool's
# describe command authenticates to Ops and owns the protected receipt it can reuse offline.
hive_split_configure_agents() (
  set -Eeuo pipefail
  set +x +v
  umask 077
  local verified=$1 workspace=$2 retired spec approved stage product file config ca origin audience auxiliary runtime='' relay_ca='' server
  local ingress='' ingress_env='' ingress_data ingress_owner
  python3 "$HIVE_ROOT/scripts/suite/split-archive.py" verify-preparation "$verified/plan.json" "$workspace" > "$verified/prepared.json"
  workspace=$(realpath -e -- "$workspace")
  [[ ! -L "$workspace/.rehearsal.lock" ]] || hive_die 'Unsafe split rehearsal lock'
  exec 9>"$workspace/.rehearsal.lock"
  flock -xn 9 || hive_die 'This split workspace is already being rehearsed'
  spec="$workspace/agents/compose.rehearsal.json"
  hive_split_render_candidate "$verified/agents.json" "$workspace" > "$verified/agents.compose"
  cmp -s "$spec" "$verified/agents.compose" || hive_die 'The Agent Compose file differs from the verified rehearsal candidate'
  local project running
  project=$(hive_split_rehearsal_project "$verified/agents.compose") || hive_die 'Invalid Agent rehearsal project'
  running=$(hive_split_running_rehearsal "$project") ||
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
  source "$HIVE_ROOT/scripts/suite/initialize-full-host.sh"
  origin=$(jq -er .agentOrigin "$approved")
  local -a products=() sources=() targets=()
  if jq -e '.services.hivexui!=null' "$spec" >/dev/null; then
    source "$HIVE_ROOT/scripts/suite/public-runtime.sh"
    server=$(jq -er .link.serverId "$approved")
    runtime=$(jq -er '.services.hivexui.volumes[] | select(.target=="/usr/share/nginx/html/runtime.json") | .source' "$spec")
    hive_split_agent_public_path "$workspace" "$runtime" || hive_die 'The restored Agent console runtime path is unsafe'
    if [[ -e "$runtime" ]]; then
      hive_check_public_runtime "$runtime" agents "$server" || hive_die 'The Agent console runtime path already holds other configuration'
    fi
    hive_agents_public_runtime "$(cat "$approved")" "$(jq -c .services "$spec")" > "$verified/agent-runtime.json"
    hive_check_public_runtime "$verified/agent-runtime.json" agents "$server" || hive_die 'The restored Agent browser client does not match the approved installation'
  fi
  relay_ca=$(jq -r '.services.ingress.volumes[]? | select(.target=="/run/hive-ops-ca.pem") | .source' "$spec")
  if [[ -n "$relay_ca" ]]; then
    hive_split_agent_public_path "$workspace" "$relay_ca" || hive_die 'The restored Agent relay authority path is unsafe'
    openssl x509 -in "$verified/ops-ca.pem" -outform PEM > "$verified/agent-relay-ca.pem"
    if [[ -e "$relay_ca" ]] && ! cmp -s "$relay_ca" "$verified/agent-relay-ca.pem"; then
      hive_die 'The Agent relay authority path already holds a different file'
    fi
  fi
  if jq -e '.services.ingress!=null' "$spec" >/dev/null && jq -e '.config.bootstrap!=null' "$verified/agents.json" >/dev/null; then
    ingress=$(jq -er '.services.ingress.volumes[]|select(.target=="/config")|.source' "$spec")
    ingress_env=$(jq -er '.services.ingress.env_file|select(length==1)|.[0]' "$spec")
    ingress_data=$(jq -er '.services.ingress.volumes[]|select(.target=="/data")|.source' "$spec")
    ingress_owner=$(jq -er '.services.ingress.user|select(test("^[1-9][0-9]*:[1-9][0-9]*$"))' "$spec")
    [[ "$ingress" == "$workspace/agents/config/"* && "$ingress" == "$(realpath -m -- "$ingress")" &&
       -d "$(dirname -- "$ingress")" && ( ! -e "$ingress" || -d "$ingress" ) ]] &&
      hive_split_agent_public_path "$workspace" "$ingress_env" || hive_die 'The restored Agent ingress paths are unsafe'
    [[ "$ingress_data" == "$workspace/agents/data/ingress" && "$ingress_data" == "$(realpath -m -- "$ingress_data")" &&
       ( ! -e "$ingress_data" || -d "$ingress_data" ) ]] || hive_die 'The restored Agent ingress data path is unsafe'
    [[ $(id -u) == 0 || "$(id -u):$(id -g)" == "$ingress_owner" ]] ||
      hive_die 'Stage the Agent ingress as its signed service owner or a host administrator'
    jq -e --arg root "$ingress" --arg env "$ingress_env" '
      def overlaps($root): . as $path | $path==$root or ($path|startswith($root+"/")) or ($root|startswith($path+"/"));
      all(.services|to_entries[]|select(.key!="ingress");
        all(.value.volumes[]?; .source|overlaps($root)|not) and
        all(.value.env_file[]?; .!=$env and (overlaps($root)|not)))
    ' "$spec" >/dev/null || hive_die 'The Agent ingress shares its protected files with another service'
    hive_split_agent_ingress_inputs "$verified" "$workspace" "$approved"
    for file in Caddyfile console.crt console.key backend-ca.pem link-agent-ca.pem; do
      sources+=("$verified/agent-ingress/$file")
      targets+=("$ingress/$file")
    done
    sources+=("$verified/agent-ingress.env")
    targets+=("$ingress_env")
    local i
    for i in "${!targets[@]}"; do
      file=${targets[$i]}
      if [[ -e "$file" || -L "$file" ]]; then
        hive_split_agent_config_file "$file" "$workspace" && cmp -s "$file" "${sources[$i]}" ||
          hive_die 'The restored Agent ingress already holds different configuration'
      fi
    done
  fi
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
      hive_split_env_setting "$stage" NODE_EXTRA_CA_CERTS /config/authority.pem
      sources+=("$verified/emberfold-service.json")
      targets+=("$auxiliary")
    else
      hive_split_agent_identity "$stage" "$approved" "$audience"
    fi
    if [[ "$product" == emberpath ]]; then
      hive_split_env_setting "$stage" EMBERPATH_PASSWORD_RELAY false
      hive_split_env_setting "$stage" EMBERPATH_IAM_BRIDGE off
      hive_split_env_setting "$stage" HIVE_ROUTER_AUTH_MODE os
      hive_env_render_unset "$stage" HIVE_ROUTER_IAM_CLIENT_SECRET > "$stage.next"
      mv -T -- "$stage.next" "$stage"
      hive_split_env_setting "$stage" PUBLIC_API_URL "$origin"
      hive_split_env_setting "$stage" PUBLIC_ADMIN_URL "$origin"
      hive_split_env_setting "$stage" EMBERPATH_STEP_UP_AUDIENCES "$(jq -er '.link.clientIds.browser' "$approved")"
    elif [[ "$product" == hiveskills ]]; then
      for retired in HIVE_SKILLS_MAGNUS_EXECUTOR_JSON HIVE_SKILLS_DEPLOY_SCRIPT HIVE_SKILLS_DEPLOYMENT_WORKER_ENABLED; do
        hive_env_render_unset "$stage" "$retired" > "$stage.next"
        mv -T -- "$stage.next" "$stage"
      done
      hive_split_env_setting "$stage" HIVE_SKILLS_EXECUTOR_MODE pull
      hive_split_env_setting "$stage" HIVE_SKILLS_PUBLIC_URL "$origin/api/hiveskills"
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
  if [[ -n "$relay_ca" ]]; then
    sources+=("$verified/agent-relay-ca.pem")
    targets+=("$relay_ca")
  fi
  if [[ -n "$runtime" ]]; then
    sources+=("$verified/agent-runtime.json")
    targets+=("$runtime")
  fi
  if ((${#targets[@]})) && [[ $(printf '%s\n' "${targets[@]}" | sort -u | wc -l) != "${#targets[@]}" ]]; then
    hive_die 'Restored Agent settings share a destination path'
  fi

  if [[ -n "$ingress" ]]; then
    install -d -m 700 -o "${ingress_owner%:*}" -g "${ingress_owner#*:}" -- "$ingress" "$ingress_data"
  fi
  local index mode target owner
  for index in "${!targets[@]}"; do
    target=${targets[$index]}
    mode=600
    owner=
    if [[ -n "$ingress" && "$target" == "$ingress/"* ]]; then owner=$ingress_owner; fi
    [[ "$target" == */authority.pem || "$target" == "$runtime" || "$target" == "$relay_ca" ]] && mode=644
    hive_split_publish_config "${sources[$index]}" "$target" "$mode" "$owner" ||
      hive_die 'Could not install the approved link settings into the rehearsal copy'
  done
  jq -n --args '{stage:"agent-products-configured",products:$ARGS.positional}' "${products[@]}"
)

hive_split_agent_ingress_inputs() {
  local verified=$1 workspace=$2 approved=$3 host hostname verify_name=-verify_hostname tls="$1/agent-ingress" backup_ca
  host=$(jq -er '.config.hosts|keys[0]' "$verified/agents.json")
  hostname=$(jq -er '.config.origin|sub("^https://";"")|split(":")[0]' "$verified/agents.json")
  if [[ "$hostname" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then verify_name=-verify_ip; fi
  install -d -m 700 "$tls"
  HIVE_HOST_ACTION=split-agent-certificate hive_host "$host" "$(cat "$HIVE_ROOT/scripts/suite/split-agent-ingress-host.sh")" > "$verified/tls.json"
  jq -je '.certificate|select(type=="string" and length>0)' "$verified/tls.json" > "$tls/console.crt"
  jq -je '.privateKey|select(type=="string" and length>0)' "$verified/tls.json" > "$tls/console.key"
  jq -er '.agentCa|select(type=="string" and length>0)' "$approved" | openssl x509 -outform PEM > "$tls/link-agent-ca.pem"
  openssl verify -partial_chain -trusted "$tls/link-agent-ca.pem" -untrusted "$tls/console.crt" \
    "$verify_name" "$hostname" "$tls/console.crt" >/dev/null || hive_die 'The Agent console certificate does not verify against its approved authority'
  openssl x509 -in "$tls/console.crt" -noout -checkend 86400 >/dev/null || hive_die 'The Agent console certificate expires within one day'
  local certificate_key private_key
  certificate_key=$(openssl x509 -in "$tls/console.crt" -pubkey -noout | openssl pkey -pubin -outform DER | sha256sum)
  private_key=$(openssl pkey -in "$tls/console.key" -passin pass: -pubout -outform DER 2>/dev/null | sha256sum) ||
    hive_die 'The Agent console private key is invalid'
  [[ "$certificate_key" == "$private_key" ]] || hive_die 'The Agent console certificate and private key do not match'
  backup_ca=$(hive_split_render_candidate "$verified/ops.json" "$workspace" |
    jq -er '.services.ingress.volumes[]|select(.target=="/config")|.source')/backend-ca.pem
  [[ "$backup_ca" == "$workspace/ops/config/"* && -f "$backup_ca" && "$backup_ca" == "$(realpath -e -- "$backup_ca")" ]] ||
    hive_die 'The restored bridge ingress backend authority is missing or unsafe'
  openssl crl2pkcs7 -nocrl -certfile "$backup_ca" | openssl pkcs7 -print_certs -noout >/dev/null ||
    hive_die 'The restored bridge backend authority is not a certificate bundle'
  cp -- "$backup_ca" "$tls/backend-ca.pem"
  hive_ingress_template | base64 -d > "$tls/Caddyfile"
  [[ -s "$tls/Caddyfile" ]] || hive_die 'The signed Agent ingress template is empty'
  hive_console_ingress_environment "$(jq -c '.config | .bootstrapServiceUsers=.components' "$verified/agents.json")" > "$verified/agent-ingress.env"
}

hive_split_publish_config() {
  local source=$1 target=$2 mode=$3 owner=${4:-} next
  next=$(mktemp "$(dirname -- "$target")/.hive-linked.XXXXXX") || return 1
  if install -m "$mode" -- "$source" "$next" &&
     { if [[ -n "$owner" ]]; then chown "$owner" -- "$next";
       elif [[ -e "$target" && $(stat -c '%u:%g' "$target") != "$(stat -c '%u:%g' "$next")" ]]; then
         chown --reference="$target" -- "$next"
       fi; } && mv -T -- "$next" "$target"; then
    return 0
  fi
  unlink "$next"
  return 1
}

hive_split_agent_public_path() {
  local workspace=$1 path=$2
  [[ "$path" == "$workspace/agents/config/"* && "$path" == "$(realpath -m -- "$path")" &&
     -d "$(dirname -- "$path")" && ! -L "$path" && ( ! -e "$path" || -f "$path" ) ]]
}

hive_split_agent_config_file() {
  local file=$1 workspace=$2
  [[ "$file" == "$workspace/agents/config/"* && -f "$file" && ! -L "$file" && "$file" == "$(realpath -e -- "$file")" ]] &&
    (( (8#$(stat -c %a "$file") & 077)==0 ))
}

hive_split_agent_identity() {
  local file=$1 approved=$2 audience=$3
  hive_split_env_setting "$file" OATHWEAVE_ISSUER "$(jq -er '.link.issuer' "$approved")"
  hive_split_env_setting "$file" OATHWEAVE_JWKS_URL "$(jq -er '.link.endpoints.jwks' "$approved")"
  hive_split_env_setting "$file" OATHWEAVE_USERINFO_URL "$(jq -er '.link.endpoints.userinfo' "$approved")"
  hive_split_env_setting "$file" OATHWEAVE_AUDIENCE "$audience"
  hive_split_env_setting "$file" NODE_EXTRA_CA_CERTS /config/authority.pem
}

hive_split_agent_chat_origins() {
  local file=$1 origin=$2
  hive_split_env_setting "$file" SERVER_URL "$origin"
  hive_split_env_setting "$file" OATHWEAVE_BROWSER_ORIGINS_JSON "$(jq -nc --arg origin "$origin" '[$origin]')"
}

hive_split_env_setting() {
  local file=$1 setting=$2 value=$3
  hive_env_render_set "$file" "$setting" <(printf '%s' "$value") > "$file.next"
  mv -T -- "$file.next" "$file"
}

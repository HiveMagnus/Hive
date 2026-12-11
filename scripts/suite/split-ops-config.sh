#!/usr/bin/env bash

hive_split_configure_ops() (
  set -Eeuo pipefail
  set +x +v
  umask 077
  local verified=$1 workspace=$2 spec site placements pinned_ca origin endpoint anchor agent_anchor console_cert ca_sha ingress_caddy
  local product file staged runtime identity policies secrets clients bridge id policy old_policy value audit_file='' audit_owner grants old_grants
  local installation_kind=ops ops_directory_client=magnus-agent-directory ops_audit_client=cindertrace-audit-linked input
  local -a products=() env_files=()
  python3 "$HIVE_ROOT/scripts/suite/split-archive.py" verify-preparation "$verified/plan.json" "$workspace" > "$verified/prepared.json"
  workspace=$(realpath -e -- "$workspace")
  [[ ! -L "$workspace/.rehearsal.lock" ]] || hive_die 'Unsafe rehearsal lock'
  exec 9>"$workspace/.rehearsal.lock"
  flock -xn 9 || hive_die 'This split workspace is already in use'
  site="$workspace/ops/config"
  spec="$workspace/ops/compose.rehearsal.json"
  hive_split_render_candidate "$verified/ops.json" "$workspace" > "$verified/ops.compose"
  cmp -s "$spec" "$verified/ops.compose" || hive_die 'Ops Compose differs from the verified rehearsal candidate'
  local project running
  project=$(hive_split_rehearsal_project "$verified/ops.compose") || hive_die 'Invalid Ops rehearsal project'
  running=$(hive_split_running_rehearsal "$project") || hive_die 'Could not inspect the Ops rehearsal project'
  [[ -z "$running" ]] || hive_die 'Stop the restored Ops services before configuring the link'

  placements=$(jq -ce '.config.components | select(.oathweave!=null and .ingress!=null and .hivexui!=null)' "$verified/ops.json") ||
    hive_die 'The restored Ops target needs Oathweave, ingress and HiveXUI'
  origin=$(jq -er .config.origin "$verified/ops.json")
  endpoint=$(jq -er '.config.bootstrap.productEndpoints.oathweave.origin // "https://oathweave:4200"' "$verified/ops.json")/api/v1
  agent_anchor=$(jq -er .config.ops.caFile "$verified/agents.json") || hive_die 'The Agent target needs its Ops trust anchor'
  anchor=$(jq -r '.config.bootstrap.opsLinkCaFile // empty' "$verified/ops.json")
  anchor=${anchor:-$agent_anchor}
  pinned_ca=$(hive_split_ops_ca "$anchor")
  [[ "$pinned_ca" == "$(hive_split_ops_ca "$agent_anchor")" ]] || hive_die 'The Agent and Ops trust anchors differ'
  console_cert=$(jq -er '.services.ingress.volumes[] | select(.target=="/config") | .source' "$spec")/console.crt
  hive_split_ops_file "$site" "$console_cert" || hive_die 'The archived Ops console certificate is unsafe or missing'
  ingress_caddy="$(dirname -- "$console_cert")/Caddyfile"
  [[ ! -e "$(dirname -- "$ingress_caddy")/split-compat" && ! -L "$(dirname -- "$ingress_caddy")/split-compat" ]] ||
    hive_die 'The restored Ops ingress already contains a split compatibility directory'
  if [[ -e "$ingress_caddy" || -L "$ingress_caddy" ]]; then
    hive_split_ops_file "$site" "$ingress_caddy" || hive_die 'The restored Ops ingress template is unsafe'
  fi
  local hostname=${origin#https://} verify_name=-verify_hostname
  hostname=${hostname%%:*}
  if [[ "$hostname" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then verify_name=-verify_ip; fi
  openssl verify -partial_chain -trusted <(printf '%s\n' "$pinned_ca") -untrusted "$console_cert" \
    "$verify_name" "$hostname" "$console_cert" >/dev/null || hive_die 'The archived Ops certificate does not verify against the pinned authority'
  ca_sha=$(printf '%s\n' "$pinned_ca" | openssl x509 -outform DER | sha256sum | cut -d ' ' -f1)

  source "$HIVE_ROOT/scripts/suite/env-file-host.sh"
  source "$HIVE_ROOT/scripts/suite/initialize-full-host.sh"
  source "$HIVE_ROOT/scripts/suite/public-runtime.sh"
  input=$(jq -cn --argjson placements "$placements" '{$placements}')
  staged=$(mktemp -d "$verified/ops-config.XXXXXX")
  jq '.config' "$verified/ops.json" > "$staged/ops.json"
  HIVE_CONFIG="$staged/ops.json" hive_ingress_template | base64 -d > "$staged/Caddyfile"
  [[ -s "$staged/Caddyfile" ]] || hive_die 'The signed Ops ingress template is empty'
  for product in oathweave magnus cindertrace ardentstudio; do
    jq -e --arg name "$product" 'has($name)' <<< "$placements" >/dev/null || continue
    file=$(jq -er --arg name "$product" '.services[$name].env_file|select(length==1)|.[0]' "$spec")
    hive_split_ops_file "$site" "$file" && (( (8#$(stat -c %a "$file") & 077)==0 )) ||
      hive_die "The restored $product environment must be a private file in the Ops workspace"
    cp -- "$file" "$staged/$product"
    products+=("$product")
    env_files+=("$file")
  done

  identity="$staged/oathweave"
  policies=$(hive_env_get "$identity" IAM_MACHINE_CLIENT_POLICIES)
  secrets=$(hive_env_get "$identity" IAM_MACHINE_CLIENT_SECRETS)
  policies=${policies:-'{}'}
  secrets=${secrets:-'{}'}
  jq -e 'type=="object"' <<< "$policies" >/dev/null && jq -e 'type=="object"' <<< "$secrets" >/dev/null ||
    hive_die 'The restored machine client configuration is invalid'
  local -a contracts=()
  [[ ! -f "$staged/magnus" ]] || contracts+=(magnus "$ops_directory_client")
  [[ ! -f "$staged/cindertrace" ]] || contracts+=("$ops_audit_client")
  [[ ! -f "$staged/ardentstudio" ]] || contracts+=(ardentstudio)
  for product in "${contracts[@]}"; do
    clients=$(hive_full_machine_clients "$product")
    bridge=$(installation_kind=suite hive_full_machine_clients "$product")
    while IFS=$'\t' read -r id policy; do
      old_policy=$(jq -c --arg id "$id" '.[$id].policy' <<< "$bridge")
      if jq -e --arg id "$id" 'has($id)' <<< "$policies" >/dev/null; then
        jq -e --arg id "$id" --argjson wanted "$policy" --argjson predecessor "$old_policy" \
          'def binding: {audience,issuer:(.issuer // "native"),permissions:(.permissions|sort)};
          (.[$id]|binding) as $current | $current==($wanted|binding) or ($predecessor!=null and $current==($predecessor|binding))' \
          <<< "$policies" >/dev/null &&
          jq -e --arg id "$id" '.[$id] | type=="string" and length>0' <<< "$secrets" >/dev/null ||
          hive_die "The archived machine client $id conflicts with the signed Ops configuration"
        policies=$(jq -c --arg id "$id" --argjson policy "$policy" '
          .[$id] |= (. + ($policy|{audience,permissions,issuer}))
        ' <<< "$policies")
      else
        if jq -e --arg id "$id" 'has($id)' <<< "$secrets" >/dev/null; then hive_die "The archived client $id has a secret with no policy"; fi
        value=$(openssl rand -hex 32)
        secrets=$(jq -c --arg id "$id" --rawfile value <(printf '%s' "$value") '. + {($id):$value}' <<< "$secrets")
        policies=$(jq -c --arg id "$id" --argjson policy "$policy" '. + {($id):$policy}' <<< "$policies")
      fi
    done < <(jq -r 'to_entries[]|[.key,(.value.policy|tojson)]|@tsv' <<< "$clients")
  done
  hive_split_env_setting "$identity" IAM_PUBLIC_URL "$origin/api/oathweave"
  hive_split_env_setting "$identity" IAM_LINK_CA_SHA256 "$ca_sha"
  grants=$(hive_ops_link_grants)
  old_grants=$(hive_env_get "$identity" IAM_LINK_OPS_GRANTS_JSON)
  if [[ -n "$old_grants" ]] && ! jq -e --argjson grants "$grants" '.==$grants' <<< "$old_grants" >/dev/null; then
    hive_die 'The archived linked grants differ from the selected Ops products'
  fi
  hive_split_env_setting "$identity" IAM_LINK_OPS_GRANTS_JSON "$grants"
  if [[ "$policies" != '{}' ]]; then
    hive_split_env_setting "$identity" IAM_MACHINE_CLIENT_POLICIES "$policies"
    hive_split_env_setting "$identity" IAM_MACHINE_CLIENT_SECRETS "$secrets"
  fi
  if [[ -f "$staged/magnus" ]]; then
    hive_split_env_setting "$staged/magnus" MAGNUS_INSTALLATION_KIND ops
    hive_split_env_setting "$staged/magnus" MAGNUS_AGENT_DIRECTORY_URL "$endpoint"
    hive_split_ops_credential "$staged/magnus" MAGNUS_AGENT_DIRECTORY "$ops_directory_client"
    hive_split_ops_credential "$staged/magnus" MAGNUS_ARDENT_HIVEMEM "$magnus_hivemem_client"
    hive_split_env_setting "$staged/magnus" MAGNUS_ARDENT_HIVEMEM_TOKEN_URL "$endpoint/oauth/token"
    value=$(hive_env_get "$staged/magnus" MAGNUS_ARDENT_HIVEMEM_WORKSPACE_ID)
    hive_split_env_setting "$staged/magnus" MAGNUS_ARDENT_HIVEMEM_WORKSPACE_ID "${value:-ardent-agents}"
  fi
  if [[ -f "$staged/ardentstudio" ]]; then
    hive_env_render_unset "$staged/ardentstudio" ARDENT_STUDIO_HIVEMEM_URL > "$staged/ardentstudio.next"
    mv -T -- "$staged/ardentstudio.next" "$staged/ardentstudio"
    hive_split_env_setting "$staged/ardentstudio" ARDENT_STUDIO_AGENT_DIRECTORY_URL "$endpoint"
    hive_split_env_setting "$staged/ardentstudio" ARDENT_STUDIO_OATHWEAVE_TOKEN_URL "$endpoint/oauth/token"
    hive_split_ops_credential "$staged/ardentstudio" ARDENT_STUDIO_HIVEMEM "$studio_hivemem_client"
    hive_split_ops_credential "$staged/ardentstudio" ARDENT_STUDIO_MAGNUS "$studio_magnus_client"
  fi
  if [[ -f "$staged/cindertrace" ]]; then
    audit_file=$(jq -er '.services.cindertrace.volumes[] | select(.target=="/config") | .source' "$spec")/linked-audit-client-secret
    audit_owner=$(jq -er '.services.cindertrace.user|select(test("^[1-9][0-9]*:[1-9][0-9]*$"))' "$spec")
    [[ "$audit_file" == "$site/"* && -d "$(dirname -- "$audit_file")" &&
       "$audit_file" == "$(realpath -m -- "$audit_file")" && ! -L "$audit_file" ]] ||
      hive_die 'The restored Cindertrace audit credential path is unsafe'
    jq -er --arg id "$ops_audit_client" '.[$id]' <<< "$secrets" > "$staged/audit-secret"
    if [[ -e "$audit_file" ]]; then
      hive_split_ops_file "$site" "$audit_file" && cmp -s "$staged/audit-secret" "$audit_file" ||
        hive_die 'The archived Cindertrace audit credential differs from the Oathweave client'
    fi
    hive_split_env_setting "$staged/cindertrace" SECURITY_COLLECTOR_AUDIT_LINKED_PRODUCTS hivemem,hiveskills,chattermost,emberfold
    hive_split_env_setting "$staged/cindertrace" SECURITY_COLLECTOR_AUDIT_OATHWEAVE_URL "$endpoint"
    hive_split_env_setting "$staged/cindertrace" SECURITY_COLLECTOR_AUDIT_CLIENT_ID "$ops_audit_client"
    hive_split_env_setting "$staged/cindertrace" SECURITY_COLLECTOR_AUDIT_CLIENT_SECRET_FILE /config/linked-audit-client-secret
  fi

  runtime=$(jq -er '.services.hivexui.volumes[] | select(.target=="/usr/share/nginx/html/runtime.json") | .source' "$spec")
  hive_split_ops_file "$site" "$runtime" || hive_die 'The restored Ops console configuration is unsafe or missing'
  jq --argjson selected "$placements" --argjson external "$(jq -c '.config.external.magnus!=null' "$verified/ops.json")" '
    .edition="ops" | del(.enrollmentInstallationId) |
    .products |= with_entries(select($selected[.key]!=null or (.key=="magnus" and $external))) |
    .products as $products | .identity.clients |= with_entries(select($products[.key]!=null))
  ' "$runtime" > "$staged/runtime.json"
  hive_check_public_runtime "$staged/runtime.json" ops || hive_die 'The restored Ops console runtime does not match the selected edition'

  # Commit the Oathweave policy and credential together, first. A retry reads the same generated
  # client secrets after a partial write and completes the remaining product files.
  local i
  for i in "${!products[@]}"; do
    hive_split_publish_config "$staged/${products[$i]}" "${env_files[$i]}" 600 || hive_die 'Could not publish the restored Ops environment'
  done
  if [[ -n "$audit_file" ]]; then
    hive_split_publish_config "$staged/audit-secret" "$audit_file" 600 "$audit_owner" || hive_die 'Could not publish the linked audit credential'
  fi
  hive_split_publish_config "$staged/Caddyfile" "$ingress_caddy" 600 || hive_die 'Could not publish the signed Ops ingress template'
  hive_split_publish_config "$staged/runtime.json" "$runtime" 644 || hive_die 'Could not publish the Ops runtime configuration'
  jq -n --args '{stage:"ops-products-configured",products:($ARGS.positional+["hivexui"])}' "${products[@]}"
)

hive_split_ops_file() {
  [[ "$2" == "$1/"* && -f "$2" && "$2" == "$(realpath -e -- "$2")" && ! -L "$2" ]]
}

hive_split_ops_ca() {
  [[ -f "$1" && -r "$1" && "$1" == "$(realpath -e -- "$1")" && ! -L "$1" ]] && (( $(stat -c %s "$1") <= 49152 )) ||
    hive_die 'The Ops link authority must be a bounded canonical certificate file'
  openssl x509 -in "$1" -outform PEM || hive_die 'The Ops link authority is not a certificate'
}

hive_split_ops_credential() {
  local file=$1 prefix=$2 id=$3 existing_id existing_secret configured_secret
  existing_id=$(hive_env_get "$file" "${prefix}_CLIENT_ID")
  existing_secret=$(hive_env_get "$file" "${prefix}_CLIENT_SECRET")
  configured_secret=$(jq -er --arg id "$id" '.[$id]' <<< "$secrets")
  [[ ( -z "$existing_id" || "$existing_id" == "$id" ) && ( -z "$existing_secret" || "$existing_secret" == "$configured_secret" ) ]] ||
    hive_die "The restored service credential for $id differs from its Oathweave client"
  hive_split_env_setting "$file" "${prefix}_CLIENT_ID" "$id"
  hive_split_env_setting "$file" "${prefix}_CLIENT_SECRET" "$configured_secret"
}

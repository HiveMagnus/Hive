#!/usr/bin/env bash

# Runs the normal signed-plan validation independently for each proposed installation.
hive_split_target() (
  local config=$1 kind=$2
  HIVE_CONFIG=$config
  HIVE_MANIFEST=
  HIVE_SIGNATURE=
  # Target manifests belong to this controller bundle. An explicit trust key for the archived
  # bridge cannot replace the candidate publisher key carried by the target controller.
  HIVE_TRUST_KEY="$HIVE_ROOT/trust/publisher.pub"
  HIVE_VERSION=$(jq -er '.release|select(type=="string")' "$config") || hive_die "The $kind configuration needs an exact target release"
  jq -e --arg kind "$kind" '.kind==$kind' "$config" >/dev/null || hive_die "The target configuration must have kind $kind"
  [[ "$HIVE_VERSION" =~ ^4\.[0-9]+\.[0-9]+$ ]] || hive_die 'A split target must name a Hive 4 release'
  hive_registry_configuration plan
  hive_validate
  hive_manifest
  jq -n --slurpfile config "$HIVE_CONFIG" --slurpfile manifest "$HIVE_MANIFEST" --arg plan "$HIVE_PLAN_DIGEST" \
    --arg digest "$HIVE_MANIFEST_DIGEST" '
    {config:$config[0], manifest:$manifest[0], planDigest:$plan, manifestDigest:$digest}
  '
)

hive_split_map() { # bridge JSON, Ops JSON, Agents JSON as files
  jq -n --slurpfile input "$1" --slurpfile ops "$2" --slurpfile agents "$3" '
    $input[0] as $source | $ops[0] as $ops | $agents[0] as $agents |
    def singleHost($site): if ($site.config.hosts|length)==1 then ($site.config.hosts|to_entries[0]) else error("A split uses single-host installations") end;
    def directory($host): $host.value.directory | rtrimstr("/");
    def hostname: sub("^https://";"") | split(":")[0] | ascii_downcase | rtrimstr(".");
    def keepable($name): $name=="hivexui" or $name=="ingress";
    def plannedComponent($site;$name): $site.config.components[$name]!=null and $site.manifest.components[$name]!=null;
    singleHost($source) as $oldHost | singleHost($ops) as $opsHost | singleHost($agents) as $agentHost |
    directory($oldHost) as $oldDirectory | directory($agentHost) as $agentDirectory |
    if $source.config.kind!=null then error("The split source must be a suite 3 installation")
    elif ($source.manifest.version|test("^3\\.[0-9]+\\.[0-9]+$")|not) then error("The source must use the signed suite 3 bridge")
    elif $ops.manifest.kind!="ops" or $agents.manifest.kind!="agents" or $ops.manifest.version!=$agents.manifest.version or
         $ops.manifest.controllerSHA256!=$agents.manifest.controllerSHA256 or $ops.manifest.link!=$agents.manifest.link or
         $ops.manifest.upgrade!=$agents.manifest.upgrade then error("The targets need a matching signed Ops and Agents release pair")
    elif $source.manifest.version!=$ops.manifest.upgrade.minSuiteFrom then error("The source release does not match the bridge named by the Hive 4 manifests")
    elif $ops.config.origin!=$source.config.origin or $ops.config.installation!=$source.config.installation or
         directory($opsHost)!=$oldDirectory or $opsHost.value.target!=$oldHost.value.target then
         error("Ops must retain the source installation ID, public origin and host directory")
    elif $agents.config.installation==$ops.config.installation or
         $agents.config.ops.installation!=$ops.config.installation or $agents.config.ops.url!=$ops.config.origin or
         $agents.config.ops.linkProtocol!=$ops.manifest.link.protocol or $agents.config.tenant!=$ops.config.tenant then
         error("The Agent target needs a distinct identity and an Ops link to the retained installation and tenant")
    elif ($ops.config.origin|hostname)==($agents.config.origin|hostname) then
      error("The Ops and Agent consoles must use distinct hostnames")
    elif $agents.config.ops.agentServerId==$ops.config.installation or
         $agentDirectory==$oldDirectory or ($agentDirectory|startswith($oldDirectory+"/")) or
         ($oldDirectory|startswith($agentDirectory+"/")) then error("The Agent target must have a separate identity and non-overlapping installation directory")
    elif $source.config.external.magnus!=$ops.config.external.magnus or $agents.config.external.magnus!=null then
         error("An external Magnus stays assigned to Ops during the split")
    elif ($ops.config.agents|length)!=0 then error("Existing agent placements must be assigned to the Agent target")
    else . end |
    [ $source.config.components|keys[] as $name |
      (plannedComponent($ops;$name)) as $ownsOps | (plannedComponent($agents;$name)) as $ownsAgents |
      if $ownsOps and $ownsAgents and keepable($name) then
        {component:$name,action:"retain-ops-recreate-agents",sourceData:($oldDirectory+"/data/"+$name),agentData:($agentDirectory+"/data/"+$name)}
      elif $ownsOps and $ownsAgents then error("Both split targets claim the data for "+$name)
      elif $ownsOps then {component:$name,action:"retain-ops",sourceData:($oldDirectory+"/data/"+$name)}
      elif $ownsAgents then {component:$name, action:"transfer-to-agents",sourceData:($oldDirectory+"/data/"+$name),agentData:($agentDirectory+"/data/"+$name)}
      else error("No split target claims the data for "+$name) end
    ] as $placements |
    {schema:1,operation:"migrate-split",stage:"plan",
      bridge:{release:$source.manifest.version,manifestDigest:$source.manifestDigest,planDigest:$source.planDigest},
      release:{version:$ops.manifest.version,controllerSHA256:$ops.manifest.controllerSHA256,linkProtocol:$ops.manifest.link.protocol},
      ops:{installation:$ops.config.installation,origin:$ops.config.origin,host:$opsHost.key,directory:directory($opsHost),
        manifestDigest:$ops.manifestDigest,planDigest:$ops.planDigest},
      agents:{installation:$agents.config.installation,origin:$agents.config.origin,host:$agentHost.key,directory:$agentDirectory,
        manifestDigest:$agents.manifestDigest,planDigest:$agents.planDigest},
      placements:$placements
    }'
}

hive_split_render_live() ( # VERIFIED_TARGET
  local verified=$1 host
  host=$(jq -er '.config.hosts|keys[0]' "$verified")
  local HIVE_CONFIG HIVE_MANIFEST
  HIVE_CONFIG=$(mktemp); HIVE_MANIFEST=$(mktemp)
  trap 'unlink "$HIVE_CONFIG"; unlink "$HIVE_MANIFEST"' EXIT
  jq '.config' "$verified" > "$HIVE_CONFIG"
  jq '.manifest' "$verified" > "$HIVE_MANIFEST"
  hive_render "$host"
)

hive_split_render_candidate() ( # VERIFIED_TARGET WORKSPACE
  local verified=$1 workspace=$2 kind name base
  kind=$(jq -er '.config.kind' "$verified")
  base=$(jq -er '.config.hosts[].directory|rtrimstr("/")' "$verified")
  name="split-$(printf '%s' "$workspace" | sha256sum | cut -c1-12)-$kind"
  hive_split_render_live "$verified" | jq --arg kind "$kind" --arg name "$name" --arg base "$base/" --arg copy "$workspace/$kind/" '
    def restoredPath:
      if startswith($base) and (split("/")|index("..")==null) then $copy+ltrimstr($base)
      else error("A candidate references an input outside its installation") end;
    .name=$name |
    .networks |= map_values({driver:"bridge",internal:true}) |
    .services |= with_entries(.value |= (
      del(.ports,.restart,.links,.external_links,.container_name) |
      if (.network_mode!=null or .privileged==true or .devices!=null or .pid!=null or .ipc!=null
          or .extends!=null or .volumes_from!=null or .extra_hosts!=null or .dns!=null)
      then error("A candidate requests access outside its rehearsal")
      else . end |
      .environment=((.environment // {})+{
        HIVE_REHEARSAL:"true",HIVE_AUTO_MIGRATE:"false",HIVE_AUTO_UPGRADE:"false",
        HIVE_UPDATE_CHECK:"false",HIVE_UI_UPGRADE:"false",MAGNUS_AUTO_MIGRATE:"false",
        HIVE_SKILLS_DEPLOYMENT_WORKER_ENABLED:"false",SECURITY_FUSION_COLLECTOR_ENABLED:"false"
      }) |
      .volumes |= map(
        if .type!="bind" then error("A candidate references a non-private volume")
        elif $kind=="agents" and .target=="/run/hive-ops-ca.pem"
          then .source=($copy+"config/rehearsal-ops-ca.pem")
        else .source|=restoredPath end |
        .bind.create_host_path=false) |
      if .env_file then .env_file |= map(restoredPath) else . end
    ))
  '
)

hive_split_rehearsal_project() { # VERIFIED_COMPOSE
  jq -er '.name|select(test("^split-[a-f0-9]{12}-(ops|agents)$"))' "$1"
}

hive_split_running_rehearsal() { # PROJECT
  # Inspect the complete project without asking Compose to load deferred environment files.
  docker --host unix:///var/run/docker.sock ps -q --filter "label=com.docker.compose.project=$1"
}

hive_split_preflight() (
  local verified=$1 host
  host=$(jq -er '.hosts|keys[0]' "$HIVE_CONFIG")
  HIVE_SPLIT_PREFLIGHT_INPUT=$(jq -cen --slurpfile plan "$verified/plan.json" \
    --slurpfile bridge "$HIVE_CONFIG" --slurpfile ops "$verified/ops.json" --slurpfile agents "$verified/agents.json" '
    def destination: .hosts[] | {target,sshConfig,sudoPasswordFile};
    def listener: .console | {bindAddress,httpsPort,nativeListeners:(.nativeListeners // [])};
    $agents[0] as $agentTarget |
    $bridge[0] as $bridge | $ops[0].config as $ops | $agentTarget.config as $agents |
    if ($bridge|destination)!=($ops|destination) or ($bridge|destination)!=($agents|destination)
    then error("The co-located cutover needs the same host transport on all three configurations")
    elif ($bridge.hosts|keys)!=($ops.hosts|keys)
    then error("Ops must retain the bridge host ownership key")
    elif $bridge.console==null or $ops.console==null or $agents.console==null
    then error("The cutover needs a console on the bridge and both targets")
    elif ($bridge|listener)!=($ops|listener)
    then error("Ops must retain the bridge console and native listeners during cutover")
    elif $agents.bootstrap==null or ($agents.ops.caFile // "")==""
    then error("Supply the Agent console certificate, key and Ops CA in its configuration")
    else {
      directory:$plan[0].agents.directory,
      installation:$agents.installation,
      host:$plan[0].agents.host,
      console:($agents|listener),
      origin:$agents.origin,
      certificate:$agents.bootstrap.certificateFile,
      privateKey:$agents.bootstrap.privateKeyFile,
      opsCA:$agents.ops.caFile,
      ingressUser:$agentTarget.manifest.components.ingress.service.user,
      configuredOpsCA:($ops.bootstrap.opsLinkCaFile // $agents.ops.caFile),
      minimumFreeMiB:($agents.hosts[].minimumFreeMiB // 2048)
    } end
  ') || hive_die 'The proposed cutover configurations failed preflight'
  HIVE_HOST_ACTION=split-preflight hive_host "$host" "$(cat "$HIVE_ROOT/scripts/suite/split-preflight-host.sh")" |
    jq -ce --slurpfile plan "$verified/plan.json" '
      select(.stage=="preflight-passed") |
      . + {planDigests:($plan[0]|{bridge:.bridge.planDigest,ops:.ops.planDigest,agents:.agents.planDigest})}
    '
)

hive_migrate_split() (
  [[ $# == 1 && "$1" =~ ^(plan|preflight|prepare-rehearsal|configure-ops|configure-agents|rehearse|verify-identity|prepare-cutover|apply|rollback|finish)$ ]] ||
    hive_die 'Supply a split operation and both target configurations. Split operations include plan, preflight, prepare-rehearsal, configure-ops, configure-agents, rehearse, verify-identity, prepare-cutover, apply, rollback and finish.'
  [[ -n "${HIVE_SPLIT_OPS_CONFIG:-}" && -n "${HIVE_SPLIT_AGENTS_CONFIG:-}" ]] || hive_die 'Supply both proposed installation configuration files'
  for config in "$HIVE_SPLIT_OPS_CONFIG" "$HIVE_SPLIT_AGENTS_CONFIG"; do
    [[ -f "$config" && ! -L "$config" ]] || hive_die 'Split target configurations must be regular files'
  done
  local temporary
  temporary=$(mktemp -d)
  trap 'rm -rf -- "$temporary"' EXIT
  hive_manifest split-bridge
  jq -n --slurpfile config "$HIVE_CONFIG" --slurpfile manifest "$HIVE_MANIFEST" --arg plan "$HIVE_PLAN_DIGEST" \
    --arg digest "$HIVE_MANIFEST_DIGEST" '{config:$config[0],manifest:$manifest[0],planDigest:$plan,manifestDigest:$digest}' > "$temporary/bridge.json"
  hive_split_target "$HIVE_SPLIT_OPS_CONFIG" ops > "$temporary/ops.json"
  hive_split_target "$HIVE_SPLIT_AGENTS_CONFIG" agents > "$temporary/agents.json"
  if [[ "$1" == plan || "$1" == preflight ]]; then
    [[ -z "${HIVE_SPLIT_BACKUP_DIRECTORY:-}${HIVE_SPLIT_WORKSPACE:-}" ]] || hive_die 'Backup and workspace arguments apply to prepare-rehearsal'
    hive_split_map "$temporary/bridge.json" "$temporary/ops.json" "$temporary/agents.json" > "$temporary/plan.json"
    if [[ "$1" == plan ]]; then cat "$temporary/plan.json"; else hive_split_preflight "$temporary"; fi
  elif [[ "$1" == prepare-cutover || "$1" == apply || "$1" == rollback || "$1" == finish ]]; then
    [[ "${HIVE_SPLIT_CONFIRMED:-false}" == true ]] || hive_die 'Changing bridge service state requires --yes'
    [[ -z "${HIVE_SPLIT_BACKUP_DIRECTORY:-}${HIVE_ARCHIVE:-}" ]] || hive_die 'The split transaction owns its stopped archive on the bridge host'
    hive_split_map "$temporary/bridge.json" "$temporary/ops.json" "$temporary/agents.json" > "$temporary/plan.json"
    source "$HIVE_ROOT/scripts/suite/split-cutover.sh"
    hive_split_cutover "$1" "$temporary" "${HIVE_SPLIT_WORKSPACE:-}"
  elif [[ "$1" == configure-ops ]]; then
    [[ -n "${HIVE_SPLIT_WORKSPACE:-}" && -z "${HIVE_SPLIT_BACKUP_DIRECTORY:-}" ]] ||
      hive_die 'Configuring restored Ops needs only the prepared --workspace'
    hive_need python3; hive_need docker; hive_need flock
    hive_split_map "$temporary/bridge.json" "$temporary/ops.json" "$temporary/agents.json" > "$temporary/plan.json"
    source "$HIVE_ROOT/scripts/suite/split-linked-config.sh"
    source "$HIVE_ROOT/scripts/suite/split-ops-config.sh"
    hive_split_configure_ops "$temporary" "$HIVE_SPLIT_WORKSPACE"
  elif [[ "$1" == configure-agents ]]; then
    [[ -n "${HIVE_SPLIT_WORKSPACE:-}" && -z "${HIVE_SPLIT_BACKUP_DIRECTORY:-}" ]] ||
      hive_die 'Configuring restored Agent products needs only the prepared --workspace'
    hive_need python3; hive_need docker; hive_need flock
    hive_split_map "$temporary/bridge.json" "$temporary/ops.json" "$temporary/agents.json" > "$temporary/plan.json"
    source "$HIVE_ROOT/scripts/suite/split-linked-config.sh"
    hive_split_configure_agents "$temporary" "$HIVE_SPLIT_WORKSPACE"
  elif [[ "$1" == rehearse ]]; then
    [[ -n "${HIVE_SPLIT_WORKSPACE:-}" && -z "${HIVE_SPLIT_BACKUP_DIRECTORY:-}" ]] ||
      hive_die 'Rehearsing restored stores needs only the prepared --workspace'
    hive_need python3; hive_need docker; hive_need flock
    hive_split_map "$temporary/bridge.json" "$temporary/ops.json" "$temporary/agents.json" > "$temporary/plan.json"
    source "$HIVE_ROOT/scripts/suite/split-rehearsal.sh"
    hive_split_rehearse_stores "$temporary" "$HIVE_SPLIT_WORKSPACE"
  elif [[ "$1" == verify-identity ]]; then
    [[ -n "${HIVE_SPLIT_WORKSPACE:-}" && -z "${HIVE_SPLIT_BACKUP_DIRECTORY:-}" ]] ||
      hive_die 'Verifying restored identity needs only the existing --workspace'
    hive_need python3
    hive_split_map "$temporary/bridge.json" "$temporary/ops.json" "$temporary/agents.json" > "$temporary/plan.json"
    python3 "$HIVE_ROOT/scripts/suite/split-archive.py" verify-identity "$temporary/plan.json" "$HIVE_SPLIT_WORKSPACE"
  else
    [[ -n "${HIVE_SPLIT_BACKUP_DIRECTORY:-}" && -n "${HIVE_SPLIT_WORKSPACE:-}" ]] ||
      hive_die 'Preparing a split rehearsal needs --backup-directory and --workspace'
    hive_need python3
    hive_split_map "$temporary/bridge.json" "$temporary/ops.json" "$temporary/agents.json" > "$temporary/plan.json"
    local workspace
    workspace=$(realpath -m -- "$HIVE_SPLIT_WORKSPACE")
    for kind in ops agents; do
      hive_split_render_candidate "$temporary/$kind.json" "$workspace" > "$temporary/$kind.compose.json"
    done
    python3 "$HIVE_ROOT/scripts/suite/split-archive.py" prepare "$temporary/plan.json" "$HIVE_SPLIT_WORKSPACE" \
      "$HIVE_SPLIT_BACKUP_DIRECTORY" > "$temporary/prepared.json"
    local runtime
    runtime=$(jq -r '.services.hivexui.volumes[]? | select(.target=="/usr/share/nginx/html/runtime.json") | .source' \
      "$temporary/ops.compose.json")
    if [[ -n "$runtime" && -e "$runtime" ]]; then
      # Archive extraction protects every file. The validated public console document must
      # still be readable through its individual bind mount by the unprivileged UI.
      source "$HIVE_ROOT/scripts/suite/public-runtime.sh"
      hive_check_public_runtime "$runtime" || hive_die 'The restored console runtime contains unsupported fields'
      chmod 644 "$runtime"
    fi
    for kind in ops agents; do
      (set -o noclobber; cat "$temporary/$kind.compose.json" > "$workspace/$kind/compose.rehearsal.json")
    done
    cat "$temporary/prepared.json"
  fi
)

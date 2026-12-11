#!/usr/bin/env bash

hive_split_reviewed_archive() {
  local verified=$1 workspace=$2 storage="$2/storage-rehearsal.json"
  [[ -f "$storage" && ! -L "$storage" && -O "$storage" ]] || hive_die 'A completed storage rehearsal is required'
  (( (8#$(stat -c %a "$storage") & 077)==0 )) || hive_die 'The storage rehearsal receipt must be private'
  python3 "$HIVE_ROOT/scripts/suite/split-archive.py" verify-preparation "$verified/plan.json" "$workspace" > "$verified/prepared.json"
  jq -ce --slurpfile prepared "$verified/prepared.json" '
    $prepared[0] as $saved |
    select(.schema==1 and .stage=="stores-verified" and .isolated and .sourceBridge==$saved.sourceBridge and
      .archiveSHA256==$saved.archiveSHA256 and .identity.stage=="identity-verified" and
      .identity.archiveSHA256==$saved.archiveSHA256 and .identity.planDigests==$saved.planDigests) |
    {sourceBridge,rehearsalArchiveSHA256:.archiveSHA256}
  ' "$storage" || hive_die 'The storage rehearsal does not match the prepared split'
}

# Package the rehearsed trees and the live signed render together under the workspace lock.
hive_split_package_promotion() (
  set -Eeuo pipefail
  umask 077
  local kind=$1 verified=$2 workspace=$3 output=$4 site="$3/$1"
  local target="$2/$1.json" rehearsal="$3/storage-rehearsal.json" formats="$3/bridge-records/data-formats.json"
  local reviewed tree issue mounts plan server=''
  [[ "$kind" == ops || "$kind" == agents ]] || hive_die 'Invalid split promotion kind'
  reviewed=$(hive_split_reviewed_archive "$verified" "$workspace")
  [[ -d "$output" && -O "$output" && "$output" == "$(realpath -e -- "$output")" &&
     "$output" != "$workspace" && "$output" != "$workspace/"* ]] ||
    hive_die 'The promotion output must be a private operator directory'
  (( (8#$(stat -c %a "$output") & 077)==0 )) || hive_die 'The promotion output must be owner-only'
  [[ -z "$(find "$output" -mindepth 1 -maxdepth 1 -print -quit)" ]] || hive_die 'The promotion output must be empty'
  [[ -f "$formats" && "$formats" == "$(realpath -e -- "$formats")" ]] || hive_die 'The bridge storage formats are missing or unsafe'
  hive_need findmnt
  mounts=$(findmnt --json --output TARGET) || hive_die 'Could not inspect the promotion mounts'
  for tree in config data; do
    tree="$site/$tree"
    [[ -d "$tree" && "$tree" == "$(realpath -e -- "$tree")" ]] || hive_die 'The restored promotion tree is missing or unsafe'
    jq -e --arg path "$tree" 'all(.. | objects | .target // empty; .!=$path and (startswith($path+"/")|not))' <<< "$mounts" >/dev/null ||
      hive_die 'The restored promotion tree crosses a mount'
    issue=$(find "$tree" -xdev \( ! -type f ! -type d -o -type f -links +1 \) -print -quit) ||
      hive_die 'Could not inspect the restored promotion tree'
    [[ -z "$issue" ]] || hive_die 'The restored promotion tree contains links or special files'
  done
  plan=$(jq -er --arg kind "$kind" 'select(.config.kind==$kind)|.planDigest|select(test("^[a-f0-9]{64}$"))' "$target")
  if [[ "$kind" == agents ]]; then server=$(jq -er '.config.ops.agentServerId // .config.installation' "$target"); fi
  hive_split_render_live "$target" > "$output/compose.json"
  python3 "$HIVE_ROOT/scripts/suite/split-archive.py" normalize-promotion-ownership \
    "$verified/plan.json" "$workspace" "$kind" "$output/compose.json"
  jq -ce --arg kind "$kind" --slurpfile target "$target" --slurpfile rehearsal "$rehearsal" '
    $target[0] as $target | $rehearsal[0][$kind] as $stores |
    select(type=="object" and ($stores.migrations|type=="array") and
      all($stores.migrations[];
        . as $name | $target.config.components[$name]!=null and ($target.manifest.components[$name].storageFormat|type=="string"))) |
    with_entries(select($target.config.components[.key]!=null)) +
    ($stores.migrations|map(. as $name|{key:$name,value:$target.manifest.components[$name].storageFormat})|from_entries)
  ' "$formats" > "$output/data-formats.json" || hive_die 'The restored formats do not match the signed promotion'
  # Set timestamps only on the generated records. The captured service files retain their times.
  touch -d @0 "$output/compose.json" "$output/data-formats.json"
  tar --create --gzip --sparse --numeric-owner --one-file-system --sort=name --format=posix \
    --pax-option=delete=atime,delete=ctime --file "$output/stores.tar.gz" \
    --directory "$site" config data --directory "$output" data-formats.json compose.json
  jq -nce --arg kind "$kind" --arg plan "$plan" --arg server "$server" --argjson reviewed "$reviewed" \
    --arg files "$(sha256sum "$output/stores.tar.gz" | cut -d ' ' -f1)" \
    --arg compose "$(sha256sum "$output/compose.json" | cut -d ' ' -f1)" '
      {schema:1,$kind,planDigest:$plan,archiveSHA256:$reviewed.rehearsalArchiveSHA256,
       sourceBridge:$reviewed.sourceBridge,storesSHA256:$files,composeSHA256:$compose}
      + (if $server!="" then {agentServerId:$server} else {} end)
    ' > "$output/promotion.json"
)

hive_split_send_promotion() {
  local kind=$1 verified=$2 workspace=$3 host=$4 plans=$5 output="$2/$1-promotion"
  install -d -m 700 "$output"
  hive_split_package_promotion "$kind" "$verified" "$workspace" "$output"
  HIVE_SPLIT_CUTOVER_INPUT=$(jq -c --argjson plans "$plans" --slurpfile promotion "$output/promotion.json" '
    . + {$plans,promotion:$promotion[0]}
  ' <<< "$HIVE_SPLIT_CUTOVER_INPUT")
  HIVE_HOST_STDIN_FILE="$output/stores.tar.gz" hive_action "$host" "split-bridge-stage-$kind"
}

hive_split_agent_link_status() (
  local verified=$1
  HIVE_CONFIG="$HIVE_SPLIT_AGENTS_CONFIG"
  HIVE_ID=$(jq -er .config.installation "$verified/agents.json")
  HIVE_VERSION=$(jq -er .manifest.version "$verified/agents.json")
  HIVE_MANIFEST="$HIVE_ROOT/releases/agents/$HIVE_VERSION.json"
  HIVE_SIGNATURE="$HIVE_MANIFEST.sig"
  HIVE_TRUST_KEY="$HIVE_ROOT/trust/publisher.pub"
  HIVE_MANIFEST_DIGEST=$(jq -er .manifestDigest "$verified/agents.json")
  HIVE_PLAN_DIGEST=$(jq -er .planDigest "$verified/agents.json")
  hive_agent_link status
)

hive_split_activate_role() (
  local kind=$1 verified=$2 action=${3:-activate} bridge_plan=$HIVE_PLAN_DIGEST host manifest_directory="$HIVE_ROOT/releases"
  local role="$2/$1.json" activation
  if [[ "$kind" == ops ]]; then
    HIVE_CONFIG="$HIVE_SPLIT_OPS_CONFIG"
    activation=$(jq -nc --arg bridgePlan "$bridge_plan" '{opsStage:{$bridgePlan}}')
  else
    HIVE_CONFIG="$HIVE_SPLIT_AGENTS_CONFIG"
    manifest_directory="$manifest_directory/agents"
    activation=$(jq -nc --arg bridgePlan "$bridge_plan" --slurpfile saved "$verified/plan.json" '
      {agentStage:{$bridgePlan,bridgeDirectory:$saved[0].ops.directory}}
    ')
  fi
  host=$(jq -er '.config.hosts|keys[0]' "$role")
  HIVE_ID=$(jq -er .config.installation "$role")
  HIVE_VERSION=$(jq -er .manifest.version "$role")
  HIVE_MANIFEST="$manifest_directory/$HIVE_VERSION.json"
  HIVE_SIGNATURE="$HIVE_MANIFEST.sig"
  HIVE_TRUST_KEY="$HIVE_ROOT/trust/publisher.pub"
  HIVE_MANIFEST_DIGEST=$(jq -er .manifestDigest "$role")
  HIVE_PLAN_DIGEST=$(jq -er .planDigest "$role")
  HIVE_CONTROLLER_DIGEST=$(jq -er .manifest.controllerSHA256 "$role")
  HIVE_SPLIT_CUTOVER_INPUT=$activation
  # This activation uses the migrated workspace. Hosting a different storage format
  # requires a rehearsal of that transition before any target starts.
  HIVE_ALLOW_MIGRATIONS=false
  if [[ "$action" == activate ]]; then
    hive_stage
    hive_action "$host" activate
  fi
  if [[ "$kind" == ops ]]; then
    HIVE_OPERATION=upgrade hive_registry_complete || hive_registry_failed 'split activation'
  fi
  hive_action "$host" complete
  if [[ "$kind" == agents ]]; then
    hive_agent_link sync || printf 'Hive: Agent services are active. Retry Registry synchronization with hive.sh link sync.\n' >&2
  fi
  jq -nc --arg role "$kind" '{stage:($role+"-live")}'
)

hive_split_host_administration() {
  local host=$1 action=$2
  local HIVE_HOST_LOCAL_SUDO=${HIVE_HOST_LOCAL_SUDO:-false} HIVE_HOST_REMOTE_SUDO=${HIVE_HOST_REMOTE_SUDO:-false}
  if jq -e --arg host "$host" '.hosts[$host].target=="local"' "$HIVE_CONFIG" >/dev/null; then
    if [[ $(id -u) != 0 ]]; then HIVE_HOST_LOCAL_SUDO=true; fi
  else HIVE_HOST_REMOTE_SUDO=true; fi
  hive_action "$host" "$action"
}

hive_split_cutover() (
  set -Eeuo pipefail
  umask 077
  local operation=$1 verified=$2 workspace=$3 state host source_plan qualification
  host=$(jq -er '.ops.host' "$verified/plan.json")
  # The host journal includes both destinations, even though the hold uses the bridge configuration.
  source_plan=$(jq -c '{bridge,ops,agents}' "$verified/plan.json")
  HIVE_PLAN_DIGEST=$(printf '%s\n' "$source_plan" | sha256sum | cut -d ' ' -f1)
  HIVE_NATIVE_BACKUP_TOOL=$(base64 -w0 "$HIVE_ROOT/scripts/suite/native-backup-coordinator.mjs")
  if [[ "$operation" == finish ]]; then
    [[ -z "$workspace" ]] || hive_die 'Finish uses the split transaction on the bridge host'
    hive_split_host_administration "$host" split-bridge-finish
    return
  fi
  if [[ "$operation" == rollback ]]; then
    [[ -z "$workspace" ]] || hive_die 'Rollback uses the bridge host transaction instead of a rehearsal workspace'
    state=$(hive_action "$host" split-bridge-status)
    if jq -e '.phase|IN("ops-starting","ops-live","agents-starting","agents-live","ops-restoring-live")' <<< "$state" >/dev/null; then
      hive_split_host_administration "$host" split-bridge-resume
    else hive_action "$host" split-bridge-resume; fi
    return
  fi

  [[ -n "$workspace" ]] || hive_die 'Supply the completed split rehearsal with --workspace'
  hive_need python3
  hive_need flock
  # Verify the directory before opening the lock inside it. It must be private to the operator.
  [[ -d "$workspace" && "$workspace" == "$(realpath -e -- "$workspace")" && -O "$workspace" && ! -L "$workspace/.rehearsal.lock" ]] ||
    hive_die 'The rehearsal workspace must be a canonical operator directory'
  (( (8#$(stat -c %a "$workspace") & 077)==0 )) || hive_die 'The rehearsal workspace must be private'
  exec 8>"$workspace/.rehearsal.lock"
  flock -xn 8 || hive_die 'This split workspace is already in use'
  HIVE_SPLIT_CUTOVER_INPUT=$(hive_split_reviewed_archive "$verified" "$workspace")
  state=$(hive_action "$host" split-bridge-status)
  if [[ "$operation" == apply ]]; then
    jq -e '.config.firewall!=null' "$verified/ops.json" >/dev/null || hive_die 'The Ops target needs reviewed firewall source classes'
    if [[ $(jq -er .phase <<< "$state") == split-complete ]]; then
      printf '{"stage":"split-complete"}\n'
      return
    fi
    if [[ $(jq -er .phase <<< "$state") == agents-live ]]; then
      hive_action "$host" split-bridge-agents-active >/dev/null
      hive_split_activate_role agents "$verified" reconcile
      hive_split_host_administration "$host" split-bridge-compatibility
      return
    fi
    if [[ $(jq -er .phase <<< "$state") == ops-live ]]; then
      hive_action "$host" split-bridge-ops-active >/dev/null
      hive_split_activate_role ops "$verified" reconcile
      if ! hive_split_agent_link_status "$verified" > "$verified/agent-status.json"; then return; fi
      if ! jq -e '.status=="active"' "$verified/agent-status.json" >/dev/null; then return; fi
      jq -e '.config.firewall!=null' "$verified/agents.json" >/dev/null || hive_die 'The Agent target needs reviewed firewall source classes'
      flock -u 8
      source "$HIVE_ROOT/scripts/suite/split-linked-config.sh"
      hive_split_configure_agents "$verified" "$workspace"
      flock -xn 8 || hive_die 'This split workspace is already in use'
      HIVE_SPLIT_CUTOVER_INPUT=$(hive_split_reviewed_archive "$verified" "$workspace")
      hive_split_send_promotion agents "$verified" "$workspace" "$host" "$source_plan"
      hive_action "$host" split-bridge-stage-agent-files
      hive_split_activate_role agents "$verified"
      hive_split_host_administration "$host" split-bridge-compatibility
      return
    fi
    if jq -e '.phase|IN("ops-switching","ops-files-ready")' <<< "$state" >/dev/null; then
      hive_action "$host" split-bridge-switch-ops-files
      hive_split_activate_role ops "$verified"
      return
    fi
    [[ $(jq -er .phase <<< "$state") == backed-up ]] || hive_die 'Prepare the stopped bridge before applying the split'
    qualification=$(hive_action "$host" split-bridge-evidence)
    jq -e '.stage=="bridge-held" and .qualified==true' <<< "$qualification" >/dev/null ||
      hive_die 'Apply requires the workspace for the exact held archive'
    hive_split_send_promotion ops "$verified" "$workspace" "$host" "$source_plan"
    hive_action "$host" split-bridge-switch-ops-files
    hive_split_activate_role ops "$verified"
    return
  fi
  if [[ $(jq -er .phase <<< "$state") == backed-up ]]; then
    hive_action "$host" split-bridge-evidence
    return
  fi
  if [[ $(jq -er .phase <<< "$state") == idle ]]; then
    hive_split_preflight "$verified" > "$verified/current-preflight.json"
    jq -e --argjson reviewed "$HIVE_SPLIT_CUTOVER_INPUT" '.sourceBridge==$reviewed.sourceBridge' "$verified/current-preflight.json" >/dev/null ||
      hive_die 'The running bridge differs from the verified rehearsal'
    HIVE_SPLIT_CUTOVER_INPUT=$(jq -c '.start=true' <<< "$HIVE_SPLIT_CUTOVER_INPUT")
  fi
  state=$(hive_action "$host" split-bridge-prepare)
  HIVE_ARCHIVE=$(jq -er .archive <<< "$state")
  case $(jq -er .phase <<< "$state") in
    prepared)
      hive_native_begin_all
      hive_action "$host" quiesce
      hive_action "$host" backup;;
    quiesced) hive_action "$host" backup;;
    backed-up) ;; # The capture may have completed between the status and prepare calls.
    *) hive_die 'The held bridge phase requires recovery';;
  esac
  hive_action "$host" split-bridge-evidence
)

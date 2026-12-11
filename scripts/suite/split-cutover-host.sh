#!/usr/bin/env bash

# The ordinary host runtime holds controller.lock while these functions run.
split_bridge_source() {
  local file records="$directory" prior current
  [[ "$directory" == "$(realpath -e -- "$directory")" ]] || die 'The bridge directory must be canonical'
  current=$(phase)
  if [[ "$current" =~ ^(ops-starting|ops-live|agents-starting|agents-live|ops-restoring-live)$ ]]; then
    prior=$(jq -er '.split.archive|select(test("^before-split-[0-9]{14}-[a-f0-9]{8}$"))' "$transaction")
    records="$directory/bridge-before-ops.$prior"
    [[ -d "$records" && ! -L "$records" ]] || die 'The retained bridge installation records are missing'
  fi
  [[ -f "$directory/installation.json" && ! -L "$directory/installation.json" ]] || die 'The bridge ownership record must be a regular file'
  for file in receipt.json compose.json; do
    [[ -f "$records/$file" && ! -L "$records/$file" ]] || die 'The bridge release records must be regular files'
  done
  jq -ce --slurpfile owner "$directory/installation.json" --slurpfile release "$records/receipt.json" \
    --slurpfile compose "$records/compose.json" '
    $owner[0] as $owner | $release[0] as $release |
    select(.kind==null and .operation=="migrate-split" and $owner.schema==1 and
      $owner.installation==.installation and $owner.host==.host and ($owner.uuid|type=="string" and length>0) and
      $release.version==.version and $release.digest==.digest and ($release.plan|type=="string" and test("^[a-f0-9]{64}$")) and
      ($compose[0].services|keys)==(.placements|keys)) |
    {installationUUID:$owner.uuid,manifestDigest:$release.digest,installedPlanDigest:$release.plan}
  ' <<< "$input" || die 'The active installation no longer matches the signed bridge'
}

split_bridge_transaction() {
  local source=$1
  [[ ! -L "$transaction" ]] || die 'Unsafe bridge transaction record'
  assert_transaction
  jq -ce --argjson source "$source" '
    select(.split.sourceBridge==$source and (.split.archive|test("^before-split-[0-9]{14}-[a-f0-9]{8}$")) and
      (.split.rehearsalArchiveSHA256|test("^[a-f0-9]{64}$")) and
      (.phase|IN("prepared","quiesced","backed-up","recovery-required","split-resuming","ops-switching","ops-files-ready","ops-starting","ops-live","agents-starting","agents-live","ops-restoring","ops-restoring-live"))) |
    {phase,archive:.split.archive,sourceBridge:.split.sourceBridge,rehearsalArchiveSHA256:.split.rehearsalArchiveSHA256}
  ' "$transaction" || die 'The transaction is not a matching held bridge before promotion'
}

split_bridge_verify_archive() {
  local source=$1
  verify_archive
  jq -e --argjson source "$source" --arg version "$version" '
    (.mode // "stopped")=="stopped" and .uuid==$source.installationUUID and .release.version==$version and
    .release.digest==$source.manifestDigest and .release.plan==$source.installedPlanDigest
  ' "$backup/receipt.json" >/dev/null || die 'The stopped archive belongs to a different installed bridge'
}

split_bridge_validate_operation() {
  local source state
  source=$(split_bridge_source)
  state=$(split_bridge_transaction "$source")
  jq -e --arg archive "$archive" --arg action "$action" '
    .archive==$archive and (if $action=="backup" then .phase=="quiesced"
      else .phase=="prepared" end)
  ' <<< "$state" >/dev/null || die 'The bridge archive or phase changed before the next split action'
}

split_bridge_reviewed_archive() {
  jq -ce --argjson source "$1" '
    .splitCutover | select(.sourceBridge==$source and (.rehearsalArchiveSHA256|type=="string" and test("^[a-f0-9]{64}$"))) |
    {sourceBridge,rehearsalArchiveSHA256}
  ' <<< "$input" || die 'The rehearsed installation differs from the current bridge'
}

split_bridge_assert_unchanged() {
  tree_digest_matches "$directory/data" "$(jq -er .dataSHA256 "$backup/receipt.json")" &&
    tree_digest_matches "$directory/config" "$(jq -er .configSHA256 "$backup/receipt.json")" ||
    die "$1"
}

split_bridge_verify_live_services() {
  local compose_file=$1
  [[ -f "$compose_file" && ! -L "$compose_file" ]] || die 'The promoted Compose definition is missing'
  docker compose -f "$compose_file" ps --format json | jq -es --slurpfile spec "$compose_file" '
    flatten | (map(.Service)|sort)==($spec[0].services|keys) and
    all(.[];.State=="running" and (.Health|IN("","healthy")))
  ' >/dev/null || die 'The promoted installation is not healthy'
}

split_bridge_verify_live_ops() {
  [[ $(phase) =~ ^(ops-live|agents-starting|agents-live)$ && -f "$directory/receipt.json" && ! -L "$directory/receipt.json" ]] ||
    die 'The Ops installation receipt is missing'
  jq -e --slurpfile split "$transaction" '.plan==$split[0].split.opsPromotion.planDigest' "$directory/receipt.json" >/dev/null ||
    die 'The Ops installation receipt differs from the promoted plan'
  split_bridge_verify_live_services "$directory/compose.json"
}

split_bridge_promotion_public_runtime() {
  local stage=$1 kind=$2 plans=$3 promotion=$4 mount source_directory runtime server
  mount=$(jq -r '.services.hivexui.volumes[]? | select(.target=="/usr/share/nginx/html/runtime.json") | .source' "$stage/compose.json")
  [[ -n "$mount" ]] || return 0
  source_directory=$(jq -er --arg kind "$kind" '.[$kind].directory' <<< "$plans")
  [[ "$mount" == "$source_directory/config/"* ]] || die 'Unsafe public runtime mount in the promotion'
  runtime="$stage/${mount#"$source_directory/"}"
  [[ -f "$runtime" && "$runtime" == "$(realpath -e -- "$runtime")" ]] || die 'The promotion lacks its public runtime'
  server=$(jq -r '.agentServerId // empty' <<< "$promotion")
  hive_check_public_runtime "$runtime" "$kind" "$server" || die 'The restored promotion runtime is not a public console configuration'
  chmod 644 "$runtime"
}

split_bridge_stage_promotion() (
  local kind=$1 source=$2 state=$3 promotion plans advertised expected stage package archive_sha member record_field
  case "$kind" in
    ops)
      record_field=opsPromotion
      [[ $(jq -r .phase <<< "$state") == backed-up ]] || die 'The Ops payload requires a held bridge'
      assert_stopped;;
    agents)
      record_field=agentPromotion
      [[ $(jq -r .phase <<< "$state") == ops-live ]] || die 'The Agent payload requires active promoted Ops'
      split_bridge_verify_live_ops;;
    *) die 'Unknown split promotion role';;
  esac
  plans=$(jq -ce '.splitCutover.plans|select(type=="object")' <<< "$input") || die 'The promotion payload requires the reviewed split plans'
  advertised=$(printf '%s\n' "$plans" | sha256sum | cut -d ' ' -f1)
  [[ "$advertised" == "$plan" ]] || die 'The promotion payload names different split plans'
  expected=$(jq -er --arg kind "$kind" '.[$kind].planDigest|select(test("^[a-f0-9]{64}$"))' <<< "$plans")
  split_bridge_verify_archive "$source"
  if [[ "$kind" == ops ]]; then
    split_bridge_assert_unchanged 'Bridge files changed after capture; restore the verified bridge before staging promotion files'
  fi
  archive_sha=$(jq -er .sha256 "$backup/receipt.json")
  jq -e --arg sha "$archive_sha" '.split.qualifiedArchiveSHA256==$sha' "$transaction" >/dev/null ||
    die 'The held archive must pass the exact rehearsal before staging promotion files'
  promotion=$(jq -ce --arg sha "$archive_sha" --arg plan "$expected" --arg kind "$kind" --argjson source "$source" '
    .splitCutover.promotion |
    select(.schema==1 and .kind==$kind and .archiveSHA256==$sha and .sourceBridge==$source and .planDigest==$plan and
      all(.storesSHA256,.composeSHA256;type=="string" and test("^[a-f0-9]{64}$")))
  ' <<< "$input") || die 'The promotion payload does not match the qualified archive and target plan'
  stage="$directory/split-$kind.$archive"
  jq -e --arg field "$record_field" --argjson promotion "$promotion" '(.split[$field] // $promotion)==$promotion' "$transaction" >/dev/null ||
    die 'A different promotion payload owns this split'
  if [[ -d "$stage" && ! -L "$stage" ]]; then
    cat >/dev/null
    local record="$stage/promotion.json"
    [[ -f "$record" && ! -L "$record" && -d "$stage/config" && ! -L "$stage/config" && -d "$stage/data" && ! -L "$stage/data" &&
       -f "$stage/compose.json" && ! -L "$stage/compose.json" && -f "$stage/data-formats.json" && ! -L "$stage/data-formats.json" ]] &&
      jq -e --argjson promotion "$promotion" '.promotion==$promotion' "$record" >/dev/null &&
      tree_digest_matches "$stage/config" "$(jq -er .configSHA256 "$record")" &&
      tree_digest_matches "$stage/data" "$(jq -er .dataSHA256 "$record")" &&
      [[ $(digest "$stage/compose.json") == "$(jq -er .composeSHA256 <<< "$promotion")" &&
         $(digest "$stage/data-formats.json") == "$(jq -er .formatsSHA256 "$record")" ]] ||
      die 'A different staged promotion payload already exists'
  else
    [[ ! -e "$stage" && ! -L "$stage" ]] || die 'Unsafe promotion staging path'
    package=$(mktemp -d "$directory/.split-promotion.XXXXXX")
    trap 'if [[ -n "$package" ]]; then find "$package" -depth -delete; fi' EXIT
    cat > "$package/stores.tar.gz"
    [[ $(digest "$package/stores.tar.gz") == "$(jq -er .storesSHA256 <<< "$promotion")" ]] ||
      die 'The restored promotion payload checksum differs'
    tar -tvzf "$package/stores.tar.gz" | awk 'substr($0,1,1)!="-" && substr($0,1,1)!="d" {bad=1} END {exit bad}' ||
      die 'The promotion payload contains a link or special file'
    tar -tzf "$package/stores.tar.gz" > "$package/members"
    while IFS= read -r member; do
      [[ "$member" =~ ^(config|data)/ || "$member" == compose.json || "$member" == data-formats.json ]] &&
        [[ "/$member/" != *'/../'* && "/$member/" != *'/./'* && "$member" != *\\* ]] || die 'Unsafe path in the restored promotion payload'
    done < "$package/members"
    [[ -z "$(sort "$package/members" | uniq -d)" ]] || die 'The restored promotion payload contains duplicate paths'
    install -d -m 700 "$package/state"
    tar --extract --gzip --numeric-owner --delay-directory-restore --file "$package/stores.tar.gz" --directory "$package/state"
    [[ -d "$package/state/config" && -d "$package/state/data" &&
       -f "$package/state/data-formats.json" && -f "$package/state/compose.json" &&
       $(digest "$package/state/compose.json") == "$(jq -er .composeSHA256 <<< "$promotion")" ]] ||
      die 'The restored promotion payload lacks the verified live Compose definition or storage trees'
    jq -e 'type=="object" and all(.[];type=="string")' "$package/state/data-formats.json" >/dev/null ||
      die 'The restored promotion payload has invalid data formats'
    split_bridge_promotion_public_runtime "$package/state" "$kind" "$plans" "$promotion"
    jq -n --argjson promotion "$promotion" \
      --arg configSHA256 "$(tree_digest "$package/state/config")" --arg dataSHA256 "$(tree_digest "$package/state/data")" \
      --arg formatsSHA256 "$(digest "$package/state/data-formats.json")" '{$promotion,$configSHA256,$dataSHA256,$formatsSHA256}' |
      atomic_json "$package/state/promotion.json"
    mv -T -- "$package/state" "$stage"
    sync -f "$directory"
  fi
  split_bridge_promotion_public_runtime "$stage" "$kind" "$plans" "$promotion"
  jq --arg field "$record_field" --argjson promotion "$promotion" '.split[$field]=$promotion' "$transaction" | atomic_json "$transaction"
  jq -nc --arg kind "$kind" --arg plan "$expected" '{stage:($kind+"-payload-staged"),planDigest:$plan}'
)

split_bridge_layout_digest() {
  local path=$1
  [[ ! -L "$path" ]] || return 1
  if [[ -d "$path" ]]; then tree_digest "$path"
  elif [[ -f "$path" ]]; then digest "$path"
  else return 1
  fi
}

split_bridge_layout_matches() {
  local path=$1 expected=$2
  [[ ! -L "$path" && "$expected" =~ ^[a-f0-9]{64}$ ]] || return 1
  if [[ -d "$path" ]]; then tree_digest_matches "$path" "$expected"
  elif [[ -f "$path" ]]; then [[ $(digest "$path") == "$expected" ]]
  else return 1
  fi
}

# Both moves take place in the installation filesystem. The expected hashes identify
# each tree if the process stops between the two moves.
split_bridge_move_layout() {
  local incoming=$1 active=$2 retained=$3 incoming_sha=$4 original_sha=$5
  [[ ! -L "$incoming" && ! -L "$active" && ! -L "$retained" ]] || die 'Unsafe path in the Ops directory switch'
  if [[ ! -e "$retained" ]]; then
    split_bridge_layout_matches "$active" "$original_sha" &&
      split_bridge_layout_matches "$incoming" "$incoming_sha" ||
      die 'The active or staged Ops files changed before the directory switch'
    mv --no-copy -T -- "$active" "$retained"
    sync -f "$(dirname -- "$active")"
  fi
  split_bridge_layout_matches "$retained" "$original_sha" || die 'The retained bridge files differ'
  if [[ -e "$incoming" ]]; then
    [[ ! -e "$active" ]] && split_bridge_layout_matches "$incoming" "$incoming_sha" ||
      die 'The interrupted Ops directory switch differs'
    mv --no-copy -T -- "$incoming" "$active"
    sync -f "$(dirname -- "$active")"
  fi
  split_bridge_layout_matches "$active" "$incoming_sha" || die 'The active Ops files differ'
}

split_bridge_restore_layout() {
  local original=$1 active=$2 staged=$3 original_sha=$4 staged_sha=$5
  [[ ! -L "$original" && ! -L "$active" && ! -L "$staged" ]] || die 'Unsafe path in the bridge directory recovery'
  if [[ -e "$original" ]]; then
    split_bridge_layout_matches "$original" "$original_sha" || die 'The retained bridge files differ'
    if [[ -e "$active" ]]; then
      [[ ! -e "$staged" ]] && split_bridge_layout_matches "$active" "$staged_sha" ||
        die 'Ops files changed during promotion; reconcile them before restoring the bridge'
      mv --no-copy -T -- "$active" "$staged"
      sync -f "$(dirname -- "$active")"
    fi
    split_bridge_layout_matches "$staged" "$staged_sha" || die 'The staged Ops files differ'
    mv --no-copy -T -- "$original" "$active"
    sync -f "$(dirname -- "$active")"
  fi
  split_bridge_layout_matches "$active" "$original_sha" &&
    split_bridge_layout_matches "$staged" "$staged_sha" || die 'The recovered bridge or staged Ops files differ'
}

split_bridge_stage_agent_layout() (
  local plans advertised destination agent_target stage="$directory/split-agents.$archive" pending record path field hash unexpected copy=''
  split_bridge_verify_live_ops
  plans=$(jq -ce '.splitCutover.plans|select(type=="object")' <<< "$input") || die 'The Agent layout requires the reviewed split plans'
  advertised=$(printf '%s\n' "$plans" | sha256sum | cut -d ' ' -f1)
  [[ "$advertised" == "$plan" ]] || die 'The Agent layout names different split plans'
  destination=$(jq -er '.agents.directory|select(test("^/[A-Za-z0-9_./-]+$"))' <<< "$plans")
  agent_target=$(jq -ce '.agents|{directory,installation,host,origin}' <<< "$plans")
  [[ -d "$destination" && "$destination" == "$(realpath -e -- "$destination")" &&
     "$destination" != "$directory" && "$destination" != "$directory/"* && "$directory" != "$destination/"* ]] ||
    die 'The joined Agent directory must be separate and canonical'
  record="$stage/promotion.json"
  [[ -d "$stage" && ! -L "$stage" && -f "$record" && ! -L "$record" ]] || die 'The Agent payload was not staged'
  jq -e --slurpfile receipt "$record" '.split.agentPromotion==$receipt[0].promotion' "$transaction" >/dev/null ||
    die 'The staged Agent payload differs from this split'
  if jq -e '.split.agentFilesReady==true' "$transaction" >/dev/null; then
    printf '{"stage":"agents-files-ready"}\n'
    return
  fi
  pending="$destination/.split-promotion.$archive"
  [[ ! -L "$pending" ]] || die 'Unsafe Agent promotion directory'
  if ! jq -e '.split.agentFilesCopying==true' "$transaction" >/dev/null; then
    [[ ! -e "$pending" && -d "$destination/config" && ! -L "$destination/config" &&
       -d "$destination/config/agent-link" && ! -L "$destination/config/agent-link" ]] ||
      die 'An approved Agent link must already own its configuration directory'
    unexpected=$(find "$destination" -mindepth 1 -maxdepth 1 ! -name config ! -name controller.lock -print -quit) ||
      die 'Could not inspect the Agent installation directory'
    [[ -z "$unexpected" ]] || die 'The Agent directory already contains product files'
    unexpected=$(find "$destination/config" -mindepth 1 -maxdepth 1 ! -name agent-link -print -quit) ||
      die 'Could not inspect the Agent configuration directory'
    [[ -z "$unexpected" && ! -e "$stage/config/agent-link" && ! -L "$stage/config/agent-link" ]] ||
      die 'The Agent configuration already contains separate product or link state'
    jq --argjson agentTarget "$agent_target" '.split.agentFilesCopying=true | .split.agentTarget=$agentTarget' "$transaction" | atomic_json "$transaction"
  fi
  if ! jq -e '.split.agentFilesPreparing==true' "$transaction" >/dev/null; then
    if [[ ! -e "$pending" ]]; then
      copy=$(mktemp -d "$destination/.split-payload.XXXXXX")
      trap 'if [[ -n "$copy" ]]; then find "$copy" -depth -delete; fi' EXIT
      cp -a -- "$stage/config" "$stage/data" "$stage/data-formats.json" "$copy/"
      sync -f "$copy"
      mv --no-copy -T -- "$copy" "$pending"
      copy=''
    fi
    for path in config data data-formats.json; do
      case "$path" in
        config|data) field="${path}SHA256";;
        *) field=formatsSHA256;;
      esac
      hash=$(jq -er --arg field "$field" '.[$field]' "$record")
      split_bridge_layout_matches "$pending/$path" "$hash" || die 'The copied Agent files differ from the staged payload'
    done
    sync -f "$pending"
    jq '.split.agentFilesPreparing=true' "$transaction" | atomic_json "$transaction"
  fi
  if [[ -d "$pending/config" && ! -L "$pending/config" ]]; then
    if [[ -d "$destination/config/agent-link" && ! -L "$destination/config/agent-link" ]]; then
      [[ ! -e "$pending/config/agent-link" && ! -L "$pending/config/agent-link" ]] || die 'The promoted Agent link is already in use'
      mv --no-copy -T -- "$destination/config/agent-link" "$pending/config/agent-link"
    fi
    [[ -d "$pending/config/agent-link" && ! -L "$pending/config/agent-link" ]] || die 'The joined Agent link could not be retained'
    if [[ -d "$destination/config" ]]; then rmdir -- "$destination/config"; fi
    mv --no-copy -T -- "$pending/config" "$destination/config"
    sync -f "$destination"
  fi
  for path in data data-formats.json; do
    if [[ -e "$pending/$path" ]]; then
      [[ ! -e "$destination/$path" && ! -L "$destination/$path" ]] || die 'The Agent product destination is already in use'
      mv --no-copy -T -- "$pending/$path" "$destination/$path"
      sync -f "$destination"
    fi
  done
  [[ -d "$destination/config/agent-link" && ! -L "$destination/config/agent-link" && -d "$destination/data" &&
     -f "$destination/data-formats.json" && ! -L "$destination/data-formats.json" ]] || die 'The staged Agent layout is incomplete'
  jq '.split.agentFilesReady=true' "$transaction" | atomic_json "$transaction"
  printf '{"stage":"agents-files-ready"}\n'
)

split_bridge_verify_live_agents() {
  local agent_directory
  split_bridge_verify_live_ops
  agent_directory=$(jq -er '.split.agentTarget.directory|select(test("^/[A-Za-z0-9_./-]+$"))' "$transaction")
  [[ $(phase) == agents-live && "$agent_directory" == "$(realpath -e -- "$agent_directory")" &&
     -f "$agent_directory/receipt.json" && ! -L "$agent_directory/receipt.json" ]] || die 'The Agent installation receipt is missing'
  jq -e --slurpfile bridge "$transaction" '.plan==$bridge[0].split.agentPromotion.planDigest' "$agent_directory/receipt.json" >/dev/null ||
    die 'The Agent installation receipt differs from the promoted plan'
  split_bridge_verify_live_services "$agent_directory/compose.json"
}

split_bridge_stop_promoted_agents() (
  local agent_directory agent_firewall live_compose="$directory/split-agents.$archive/compose.json" running
  agent_directory=$(jq -er '.split.agentTarget.directory|select(test("^/[A-Za-z0-9_./-]+$"))' "$transaction")
  [[ -d "$agent_directory" && "$agent_directory" == "$(realpath -e -- "$agent_directory")" &&
     "$agent_directory" != "$directory" && "$agent_directory" != "$directory/"* && "$directory" != "$agent_directory/"* &&
     ! -L "$agent_directory/controller.lock" ]] || die 'The promoted Agent directory is missing or unsafe'
  exec 8>"$agent_directory/controller.lock"
  flock -xn 8 || die 'Another controller holds the promoted Agent server'
  [[ -f "$live_compose" && ! -L "$live_compose" &&
     $(digest "$live_compose") == "$(jq -er .split.agentPromotion.composeSHA256 "$transaction")" ]] ||
    die 'The promoted Agent Compose file differs'
  docker compose -f "$live_compose" stop --timeout 45
  running=$(docker compose -f "$live_compose" ps --status running -q) || die 'Could not verify that the promoted Agent server is stopped'
  [[ -z "$running" ]] || die 'Stop the promoted Agent server before recovering the bridge'
  agent_firewall=$(jq -ce '.split.agentTarget|{installation,host}' "$transaction")
  hive_firewall_remove "$agent_firewall" || die 'Could not remove the promoted Agent firewall'
  jq '.phase="ops-live"' "$transaction" | atomic_json "$transaction"
)

split_bridge_compatibility() (
  set -Eeuo pipefail
  umask 077
  local action=$1 ops_config agent_directory agent_config agent_compose origin name authority owner path files ca route temporary='' field verify_name=-verify_hostname
  split_bridge_verify_live_agents
  ops_config=$(jq -er '.services.ingress.volumes[]|select(.target=="/config")|.source' "$directory/compose.json")
  [[ "$ops_config" == "$directory/config/"* && -d "$ops_config" && "$ops_config" == "$(realpath -e -- "$ops_config")" ]] ||
    die 'The active Ops ingress configuration is unsafe'
  files="$ops_config/split-compat"
  ca="$files/agent-ca.pem"
  route="$files/legacy-agents.caddy"
  [[ ! -L "$files" && ! -L "$ca" && ! -L "$route" ]] || die 'Unsafe split compatibility path'
  if [[ "$action" == finish ]]; then
    jq -e '.split.compatibilityStarted==true' "$transaction" >/dev/null || die 'The split compatibility route was not prepared'
    for path in "$route" "$ca"; do
      if [[ -e "$path" ]]; then
        field=$(basename -- "$path")
        [[ -f "$path" && $(digest "$path") == "$(jq -er --arg field "$field" '.split.compatibilitySHA256[$field]' "$transaction")" ]] ||
          die 'The recorded split compatibility files differ'
        unlink "$path"
      fi
    done
    if [[ -d "$files" ]]; then rmdir "$files"; fi
    compose restart ingress || die 'Could not restart Ops ingress after removing compatibility routes'
    compose up -d --no-recreate --wait --wait-timeout 90 ingress || die 'Ops ingress did not become healthy after removing compatibility routes'
    native_backup_finish || die 'The bridge native backup is still held'
    jq '.split.finished=true | .phase="complete"' "$transaction" | atomic_json "$transaction"
    printf '{"stage":"split-complete"}\n'
    exit
  fi
  agent_directory=$(jq -er '.split.agentTarget.directory|select(test("^/[A-Za-z0-9_./-]+$"))' "$transaction")
  origin=$(jq -er '.split.agentTarget.origin|select(test("^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?$"))' "$transaction")
  authority=${origin#https://}; name=${authority%%:*}
  if [[ "$name" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then verify_name=-verify_ip; fi
  agent_compose="$directory/split-agents.$archive/compose.json"
  [[ -f "$agent_compose" && ! -L "$agent_compose" &&
     $(digest "$agent_compose") == "$(jq -er .split.agentPromotion.composeSHA256 "$transaction")" ]] ||
    die 'The staged Agent ingress definition differs'
  agent_config=$(jq -er '.services.ingress.volumes[]|select(.target=="/config")|.source' "$agent_compose")
  [[ "$agent_config" == "$agent_directory/config/"* && "$agent_config" == "$(realpath -e -- "$agent_config")" ]] ||
    die 'The active Agent ingress configuration is unsafe'
  for path in "$agent_config/link-agent-ca.pem" "$agent_config/console.crt"; do
    [[ -f "$path" && "$path" == "$(realpath -e -- "$path")" ]] || die 'The approved Agent ingress TLS files are not available'
  done
  openssl verify -partial_chain -trusted "$agent_config/link-agent-ca.pem" -untrusted "$agent_config/console.crt" \
    "$verify_name" "$name" "$agent_config/console.crt" >/dev/null || die 'The Agent ingress certificate no longer matches the approved authority'
  owner=$(jq -er '.services.ingress.user|select(test("^[1-9][0-9]*:[1-9][0-9]*$"))' "$directory/compose.json")
  if jq -e '.split.compatibilityStarted==true' "$transaction" >/dev/null; then
    [[ -d "$files" && -f "$route" && -f "$ca" &&
       $(digest "$route") == "$(jq -er '.split.compatibilitySHA256["legacy-agents.caddy"]' "$transaction")" &&
       $(digest "$ca") == "$(jq -er '.split.compatibilitySHA256["agent-ca.pem"]' "$transaction")" ]] ||
      die 'The recorded split compatibility files differ'
    printf '{"stage":"compatibility-active"}\n'
    exit
  fi
  temporary=$(mktemp -d "$ops_config/.split-compat.XXXXXX")
  trap 'if [[ -n "$temporary" ]]; then find "$temporary" -depth -delete; fi' EXIT
  openssl x509 -in "$agent_config/link-agent-ca.pem" -outform PEM > "$temporary/agent-ca.pem"
  printf '%s\n' \
    '@split_agents path /v1/* /memory/* /api/v4/* /api/emberfold/*' \
    'handle @split_agents {' \
    '  import body_limit 64MiB' \
    "  reverse_proxy $origin {" \
    "    header_up Host $authority" \
    '    header_up -Cookie' \
    '    header_down -Set-Cookie' \
    '    transport http {' \
    "      tls_server_name $name" \
    '      tls_trust_pool file /config/split-compat/agent-ca.pem' \
    '    }' '  }' '}' > "$temporary/legacy-agents.caddy"
  if [[ -d "$files" ]]; then
    cmp -s "$temporary/agent-ca.pem" "$ca" && cmp -s "$temporary/legacy-agents.caddy" "$route" ||
      die 'Different split compatibility files already exist'
  else
    [[ ! -e "$files" ]] || die 'Unsafe split compatibility directory'
    chown -R "$owner" -- "$temporary"
    mv --no-copy -T -- "$temporary" "$files"
    temporary=''
    sync -f "$ops_config"
  fi
  if ! compose exec -T ingress caddy validate --config /config/Caddyfile --adapter caddyfile >&2; then
    unlink "$route"
    unlink "$ca"
    rmdir "$files"
    die 'The split compatibility route did not validate'
  fi
  compose restart ingress || die 'Could not restart Ops ingress with the compatibility routes'
  compose up -d --no-recreate --wait --wait-timeout 90 ingress || die 'Ops ingress did not become healthy with the compatibility routes'
  jq --arg route "$(digest "$route")" --arg ca "$(digest "$ca")" '
    .split.compatibilityStarted=true | .split.compatibilitySHA256={"legacy-agents.caddy":$route,"agent-ca.pem":$ca}
  ' "$transaction" | atomic_json "$transaction"
  printf '{"stage":"compatibility-active"}\n'
)

split_bridge_switch_ops_layout() {
  local action=$1 source=$2 state=$3 stage="$directory/split-ops.$archive" retained="$directory/bridge-before-ops.$archive"
  local phase field path parent_sha staged_sha formats_sha
  phase=$(jq -er .phase <<< "$state")
  [[ -d "$stage" && ! -L "$stage" && -f "$stage/promotion.json" && ! -L "$stage/promotion.json" ]] ||
    die 'No matching Ops payload was staged'
  [[ ! -L "$retained" ]] || die 'Unsafe retained bridge path'
  jq -e --slurpfile staged "$stage/promotion.json" '.split.opsPromotion==$staged[0].promotion' "$transaction" >/dev/null ||
    die 'The staged Ops payload differs from the held transaction'
  assert_stopped
  split_bridge_verify_archive "$source"
  formats_sha=$(tar -xOzf "$backup/state.tar.gz" data-formats.json | sha256sum | cut -d ' ' -f1) ||
    die 'The stopped archive has no storage formats'
  if [[ "$action" == restore ]]; then
    [[ "$phase" == ops-switching || "$phase" == ops-files-ready || "$phase" == ops-restoring ]] ||
      die 'No Ops directory switch can be restored'
    jq '.phase="ops-restoring"' "$transaction" | atomic_json "$transaction"
  else
    jq -e --arg sha "$(jq -er .sha256 "$backup/receipt.json")" --argjson source "$source" '
      .splitCutover.rehearsalArchiveSHA256==$sha and .splitCutover.sourceBridge==$source
    ' <<< "$input" >/dev/null || die 'The Ops directory switch requires the exact held archive'
    if [[ "$phase" == backed-up ]]; then
      split_bridge_assert_unchanged 'Bridge files changed after capture; the Ops directory switch cannot start'
      [[ ! -e "$retained" || -d "$retained" ]] || die 'The retained bridge directory is already in use'
      install -d -m 700 "$retained"
      for path in receipt.json compose.json; do
        if [[ -e "$retained/$path" || -L "$retained/$path" ]]; then
          [[ -f "$retained/$path" && ! -L "$retained/$path" && $(digest "$retained/$path") == "$(digest "$directory/$path")" ]] ||
            die 'The retained bridge release records differ'
        else
          cp -p -- "$directory/$path" "$retained/$path"
        fi
      done
      sync -f "$retained"
      jq '.phase="ops-switching"' "$transaction" | atomic_json "$transaction"
    else
      [[ "$phase" == ops-switching || "$phase" == ops-files-ready ]] || die 'The Ops directory switch cannot continue'
    fi
  fi
  for path in data config data-formats.json; do
    case "$path" in
      data|config)
        field="${path}SHA256"
        parent_sha=$(jq -er --arg field "$field" '.[$field]' "$backup/receipt.json");;
      data-formats.json) field=formatsSHA256; parent_sha=$formats_sha;;
    esac
    staged_sha=$(jq -er --arg field "$field" '.[$field]|select(test("^[a-f0-9]{64}$"))' "$stage/promotion.json")
    if [[ "$action" == restore ]]; then
      split_bridge_restore_layout "$retained/$path" "$directory/$path" "$stage/$path" "$parent_sha" "$staged_sha"
    else
      split_bridge_move_layout "$stage/$path" "$directory/$path" "$retained/$path" "$staged_sha" "$parent_sha"
    fi
  done
  if [[ "$action" == restore ]]; then
    jq '.phase="backed-up"' "$transaction" | atomic_json "$transaction"
  else
    jq '.phase="ops-files-ready"' "$transaction" | atomic_json "$transaction"
    printf '{"stage":"ops-files-ready"}\n'
  fi
}

split_bridge_recover_after_ops_start() {
  local source=$1 stage="$directory/split-ops.$archive" retained="$directory/bridge-before-ops.$archive"
  local path field original_sha promoted_sha old_formats records live_compose stored next
  [[ -d "$stage" && ! -L "$stage" && -d "$retained" && ! -L "$retained" ]] || die 'The promoted and retained split layouts are required'
  split_bridge_verify_archive "$source"
  live_compose="$stage/compose.json"
  [[ -f "$live_compose" && ! -L "$live_compose" &&
     $(digest "$live_compose") == "$(jq -er .split.opsPromotion.composeSHA256 "$transaction")" ]] || die 'The promoted Ops Compose file differs'
  if [[ $(phase) != ops-restoring-live ]]; then
    docker compose -f "$live_compose" stop --timeout 45
    local running
    running=$(docker compose -f "$live_compose" ps --status running -q) || die 'Could not verify that promoted Ops is stopped'
    [[ -z "$running" ]] || die 'Promoted Ops must be stopped before resuming the bridge'
    hive_firewall_remove "$input" || die 'Could not remove the promoted Ops firewall'
    records=$(jq -n --arg data "$(split_bridge_layout_digest "$directory/data")" \
      --arg config "$(split_bridge_layout_digest "$directory/config")" \
      --arg formats "$(split_bridge_layout_digest "$directory/data-formats.json")" '{$data,$config,$formats}')
    jq -e 'all(.[];test("^[a-f0-9]{64}$"))' <<< "$records" >/dev/null || die 'Could not identify the stopped Ops files'
    jq --argjson recorded "$records" '.phase="ops-restoring-live" | .split.stoppedOps=$recorded' "$transaction" | atomic_json "$transaction"
  fi
  old_formats=$(tar -xOzf "$backup/state.tar.gz" data-formats.json | sha256sum | cut -d ' ' -f1)
  for path in data config data-formats.json; do
    case "$path" in
      data|config)
        field=$path
        original_sha=$(jq -er --arg field "${path}SHA256" '.[$field]' "$backup/receipt.json");;
      data-formats.json) field=formats; original_sha=$old_formats;;
    esac
    promoted_sha=$(jq -er --arg field "$field" '.split.stoppedOps[$field]' "$transaction")
    split_bridge_restore_layout "$retained/$path" "$directory/$path" "$stage/$path" "$original_sha" "$promoted_sha"
  done
  for path in receipt.json compose.json; do
    stored="$stage/promoted-$path"
    [[ -f "$retained/$path" && ! -L "$retained/$path" && -f "$directory/$path" && ! -L "$directory/$path" && ! -L "$stored" ]] ||
      die 'The bridge or promoted Ops release records are unsafe'
    original_sha=$(tar -xOzf "$backup/state.tar.gz" "$path" | sha256sum | cut -d ' ' -f1)
    [[ $(digest "$retained/$path") == "$original_sha" ]] || die 'The retained bridge release records differ'
    if [[ $(digest "$directory/$path") != "$original_sha" ]]; then
      if [[ -e "$stored" ]]; then
        cmp -s "$directory/$path" "$stored" || die 'The stopped Ops release records changed during recovery'
      else
        cp -p -- "$directory/$path" "$stored"
      fi
      next=$(mktemp "$directory/.bridge-record.XXXXXX")
      cp -p -- "$retained/$path" "$next"
      sync -f "$next"
      mv --no-copy -T -- "$next" "$directory/$path"
      sync -f "$directory"
    fi
  done
  jq '.phase="backed-up"' "$transaction" | atomic_json "$transaction"
}

split_bridge_action() {
  local source state reviewed prefix rehearsed archived qualified=false
  if [[ -f "$transaction" && ! -L "$transaction" ]] &&
    jq -e --arg plan "$plan" '.plan==$plan and .operation=="migrate-split" and .phase=="complete" and .split.finished==true' "$transaction" >/dev/null; then
    case "$1" in
      split-bridge-finish) printf '{"stage":"split-complete"}\n'; return;;
      split-bridge-status) printf '{"phase":"split-complete"}\n'; return;;
      split-bridge-resume) die 'Recover a finished split from the retained archive using its original bridge controller';;
    esac
  fi
  source=$(split_bridge_source) || exit 1
  [[ ! -L "$transaction" ]] || die 'Unsafe bridge transaction record'
  if [[ "$1" == split-bridge-prepare ]]; then
    reviewed=$(split_bridge_reviewed_archive "$source") || exit 1
    if [[ ! -e "$transaction" ]] || closed; then
      jq -e '.splitCutover.start==true' <<< "$input" >/dev/null || die 'The bridge hold closed; repeat preflight before creating another'
      prefix="before-split-$(date -u +%Y%m%d%H%M%S)-$(openssl rand -hex 4)"
      jq -n --arg version "$version" --arg plan "$plan" --arg archive "$prefix" --argjson reviewed "$reviewed" '
        {schema:1,$version,$plan,phase:"prepared",operation:"migrate-split",split:($reviewed+{$archive})}
      ' | atomic_json "$transaction"
    fi
  fi
  if [[ "$1" == split-bridge-status ]] && { [[ ! -e "$transaction" ]] || closed; }; then
    jq -nc '{phase:"idle"}'
    return
  fi
  if [[ "$1" == split-bridge-resume && $(phase) == complete ]] &&
    jq -e --arg plan "$plan" --argjson source "$source" '.plan==$plan and .operation=="migrate-split" and .split.sourceBridge==$source' "$transaction" >/dev/null; then
    printf '{"stage":"bridge-resumed"}\n'
    exit 0
  fi
  state=$(split_bridge_transaction "$source") || exit 1
  archive=$(jq -er .archive <<< "$state") || exit 1
  case "$1" in
    split-bridge-status) printf '%s\n' "$state";;
    split-bridge-stage-ops) split_bridge_stage_promotion ops "$source" "$state";;
    split-bridge-stage-agents) split_bridge_stage_promotion agents "$source" "$state";;
    split-bridge-stage-agent-files) split_bridge_stage_agent_layout;;
    split-bridge-switch-ops-files) split_bridge_switch_ops_layout apply "$source" "$state";;
    split-bridge-ops-active)
      split_bridge_verify_live_ops
      printf '{"stage":"ops-live"}\n';;
    split-bridge-agents-active)
      split_bridge_verify_live_agents
      printf '{"stage":"agents-live"}\n';;
    split-bridge-compatibility) split_bridge_compatibility enable;;
    split-bridge-finish) split_bridge_compatibility finish;;
    split-bridge-prepare)
      jq -e --argjson reviewed "$reviewed" 'del(.phase,.archive)==$reviewed' <<< "$state" >/dev/null ||
        die 'A different rehearsal owns the held bridge'
      printf '%s\n' "$state";;
    split-bridge-evidence)
      [[ $(jq -r .phase <<< "$state") == backed-up ]] || die 'No stopped cutover archive is recorded'
      reviewed=$(split_bridge_reviewed_archive "$source") || exit 1
      rehearsed=$(jq -er '.rehearsalArchiveSHA256' <<< "$reviewed")
      assert_stopped
      split_bridge_verify_archive "$source"
      archived=$(jq -er '.sha256|select(test("^[a-f0-9]{64}$"))' "$backup/receipt.json") ||
        die 'The stopped archive has no verified digest'
      if [[ "$rehearsed" == "$archived" ]]; then
        split_bridge_assert_unchanged 'Bridge files changed after capture; qualify the exact stopped archive before promotion'
        case $(jq -r '.split.qualifiedArchiveSHA256 // empty' "$transaction") in
          '') jq --arg sha "$archived" '.split.qualifiedArchiveSHA256=$sha' "$transaction" | atomic_json "$transaction";;
          "$archived") ;;
          *) die 'The qualified cutover archive differs';;
        esac
        qualified=true
      elif [[ "$rehearsed" != "$(jq -er '.rehearsalArchiveSHA256' <<< "$state")" ]]; then
        die 'The rehearsal does not match the original rehearsal or the exact held archive'
      fi
      jq -nce --arg archive "$archive" --argjson source "$source" --arg sha "$archived" --argjson qualified "$qualified" '
        {stage:"bridge-held",$archive,sourceBridge:$source,archiveSHA256:$sha} +
        (if $qualified then {qualified:true} else {} end)
      ';;
    split-bridge-resume)
      if jq -e '.phase|IN("agents-starting","agents-live")' <<< "$state" >/dev/null; then
        split_bridge_stop_promoted_agents
        state=$(split_bridge_transaction "$source")
      fi
      if jq -e '.phase|IN("ops-starting","ops-live","ops-restoring-live")' <<< "$state" >/dev/null; then
        split_bridge_recover_after_ops_start "$source"
      elif jq -e '.phase|IN("ops-switching","ops-files-ready","ops-restoring")' <<< "$state" >/dev/null; then
        split_bridge_switch_ops_layout restore "$source" "$state"
      fi
      if [[ $(jq -r .phase <<< "$state") != split-resuming ]] &&
        { [[ -e "$directory/backups/$archive/receipt.json" || -L "$directory/backups/$archive/receipt.json" ]] ||
          jq -e --arg archive "$archive" '.archive==$archive' "$transaction" >/dev/null; }; then
        split_bridge_verify_archive "$source"
        split_bridge_assert_unchanged 'Bridge files changed after capture; resuming them requires recovery'
      fi;;
  esac
}

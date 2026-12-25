#!/usr/bin/env bash
# Hive Registry host operations, transported verbatim by the controller. Only JSON
# crosses the SSH boundary. Writes go through the client inside the registry container,
# so the host needs no Node runtime and the credential stays in its protected file.
set -Eeuo pipefail
umask 077
read -r input
directory=$(jq -er .directory <<< "$input")
host=$(jq -er .host <<< "$input")
plan=$(jq -r '.plan // empty' <<< "$input")
action=$(jq -er .action <<< "$input")
component=hive-registry
die() { printf 'Hive Registry: %s\n' "$*" >&2; exit 1; }
[[ "$directory" =~ ^/[A-Za-z0-9_./-]+$ && "$directory" != *'/../'* && "$directory" != */.. && ! -L "$directory" ]] || die 'Invalid installation path'
placed() { jq -e --arg name "$component" '.placements[$name]!=null' <<< "$input" >/dev/null; }
lock() {
  [[ ! -L "$directory/controller.lock" ]] || die 'Unsafe controller lock'
  exec 9>"$directory/controller.lock"
  flock -n 9 || die 'Another controller holds this host'
}
# The active definition, or the staged candidate before activation records it.
definition() {
  if [[ -n "$plan" && -f "$directory/candidate.$plan.json" ]]; then printf '%s\n' "$directory/candidate.$plan.json"; else printf '%s\n' "$directory/compose.json"; fi
}
client() {
  local method=$1 path=$2 level=$3
  docker compose -f "$(definition)" exec -T "$component" node /app/dist/cli.js request "$method" "$path" "$level"
}
credential() {
  local path=$1 pending="$1.pending" owner=$2 value
  [[ ! -L "$path" && ! -L "$pending" ]] || die 'Unsafe registry credential path'
  if [[ ! -e "$path" ]]; then
    if [[ ! -e "$pending" ]]; then openssl rand -hex 32 > "$pending"; chown "$owner" "$pending"; sync -f "$pending"; fi
    value=$(cat "$pending")
    [[ "$value" =~ ^[a-f0-9]{64}$ ]] || die 'Interrupted credential generation needs recovery; existing bytes are retained'
    mv -T -- "$pending" "$path"
  fi
  [[ -f "$path" && $(cat "$path") =~ ^[a-f0-9]{64}$ ]] || die 'Invalid protected registry credential'
  permissions=$(stat -c %a "$path"); (( (8#$permissions & 077)==0 )) || die 'Registry credential must be owner-only'
}
# Oathweave sign-in for the inventory view (Hive Registry 1.4.0 and later): identity.json and the
# internal authority that signs Oathweave's certificate, beside the credentials. Neither is a
# secret and both derive from the configuration, so each is replaced whenever it differs. The
# environment file stays as it was first written. An older registry image ignores both.
config_file() {
  local path=$1 owner=$2 temporary
  [[ ! -L "$path" ]] || die 'Unsafe registry configuration path'
  temporary=$(mktemp "$directory/config/.$component.XXXXXX")
  cat > "$temporary"
  if [[ -f "$path" ]] && cmp -s "$temporary" "$path"; then rm -f -- "$temporary"; return 0; fi
  chown "$owner" "$temporary"; chmod 600 "$temporary"; sync -f "$temporary"; mv -T -- "$temporary" "$path"
}
identity() {
  local owner=$1 config=$2 wanted authority="$directory/config/ingress/backend-ca.pem"
  wanted=$(jq -c '.registry.identity // null' <<< "$input")
  if [[ "$wanted" == null ]]; then
    # No Oathweave here: people cannot sign in to the inventory, so no stale file may remain.
    [[ ! -L "$config/identity.json" ]] || die 'Unsafe registry configuration path'
    rm -f -- "$config/identity.json"
    return 0
  fi
  if [[ -f "$authority" && ! -L "$authority" ]]; then
    config_file "$config/authority.pem" "$owner" < "$authority"
    wanted=$(jq -c '.+{authorityFile:"/config/authority.pem"}' <<< "$wanted")
  fi
  jq '{schema:1,issuer,jwksUrl,userinfoUrl,audience:"hive-registry"}+(if .authorityFile then {authorityFile} else {} end)' <<< "$wanted" | config_file "$config/identity.json" "$owner"
}
provision() {
  local owner uid gid installation environment temporary config
  owner=$(jq -er .registry.serviceUser <<< "$input"); uid=${owner%:*}; gid=${owner#*:}
  installation=$(jq -er .installation <<< "$input")
  config="$directory/config/$component"; environment="$directory/config/$component.env"
  install -d -m 700 "$directory" "$directory/config"
  [[ ! -L "$config" && ! -L "$environment" ]] || die 'Unsafe registry configuration path'
  [[ -d "$config" ]] || install -d -m 700 -o "$uid" -g "$gid" "$config"
  credential "$config/read-token" "$owner"
  credential "$config/write-token" "$owner"
  temporary=$(mktemp "$directory/config/.$component.XXXXXX")
  printf 'NODE_ENV=production\nHIVE_REGISTRY_INSTALLATION=%s\nHIVE_REGISTRY_DATA_DIR=/data\nHIVE_REGISTRY_PORT=8095\nHIVE_REGISTRY_READ_TOKEN_FILE=/config/read-token\nHIVE_REGISTRY_WRITE_TOKEN_FILE=/config/write-token\n' "$installation" > "$temporary"
  if [[ -e "$environment" ]]; then
    cmp -s "$temporary" "$environment" || { rm -f -- "$temporary"; die 'Existing registry environment differs; it will not be overwritten'; }
    rm -f -- "$temporary"
  else chown "$owner" "$temporary"; chmod 600 "$temporary"; sync -f "$temporary"; mv -T -- "$temporary" "$environment"; fi
  identity "$owner" "$config"
  case "$(jq -r .operation <<< "$input")" in
    upgrade|rollback|adopt|rehearse)
      # An existing installation gains an empty store before its pre-change backup.
      install -d -m 700 "$directory/data"
      [[ ! -L "$directory/data/$component" ]] || die 'Data directory cannot be a symlink'
      [[ -d "$directory/data/$component" ]] || install -d -m 700 -o "$uid" -g "$gid" "$directory/data/$component"
      ;;
  esac
}
# The controller owns installation records. The ingress service, which drops
# all capabilities, owns its own mode-0600 files. Never change that boundary.
agent_record() {
  [[ -f "$1" && ! -L "$1" && -O "$1" && $(stat -c %a:%h -- "$1") == 600:1 &&
     "$1" == "$(realpath -e -- "$1")" ]] || die 'Unsafe linked Agent installation record'
}
agent_file() {
  [[ -f "$1" && ! -L "$1" && "$1" == "$(realpath -e -- "$1")" &&
     $(stat -c %u:%g:%a:%h -- "$1") == "$service:600:1" ]] || die 'Unsafe linked Agent ingress file or owner'
}
agent_hash() { sha256sum < "$1" | cut -d' ' -f1; }
agent_manifest() {
  local p=$1 manifest="$directory/manifest.$1.json" key="$directory/trust.$1.pub" sig="$directory/signature.$1"
  [[ "$p" =~ ^[a-f0-9]{64}$ ]] || die 'Invalid Agent plan'
  agent_record "$manifest"; agent_record "$key"; agent_record "$sig"
  openssl pkeyutl -verify -pubin -inkey "$key" -rawin -in "$manifest" -sigfile "$sig" >/dev/null ||
    die 'Stored Agent manifest signature differs'
  jq -e --arg service "$service" '.kind=="agents" and .components.ingress.service.user==$service' "$manifest" >/dev/null ||
    die 'The Agent ingress service owner changed'
}

# Check the installed release and ALL its pinned inputs. If a refresh was
# interrupted after publishing the new file, replay only the retained old
# template in memory, just as the isolated rehearsal does. Never repin here.
check_agent_release() {
  local owner="$directory/installation.json" active="$directory/receipt.json" live="$directory/compose.json"
  local p stored manifest pin actual saved
  agent_record "$owner"; agent_record "$active"; agent_record "$live"
  p=$(jq -er .plan "$active")
  agent_manifest "$p"
  manifest="$directory/manifest.$p.json"
  pin="$directory/deployment-inputs.$p.json"
  agent_record "$pin"
  saved="$directory/releases/$(jq -er '.version|select(test("^[0-9]+[.][0-9]+[.][0-9]+([-][A-Za-z0-9.-]+)?$"))' "$active")"
  agent_record "$saved/trust"; agent_record "$saved/compose.json"
  cmp -s "$saved/trust" "$directory/trust.$p.pub" && cmp -s "$saved/compose.json" "$live" ||
    die 'Active Agent trust or Compose differs from the installed release'
  stored=$(jq -er --arg id "$installation" --arg host "$host" --arg path "$base" --arg hash "$(agent_hash "$manifest")" \
    --slurpfile owner "$owner" --slurpfile m "$manifest" --slurpfile compose "$live" --slurpfile pin "$pin" '
    select(.schema==1 and .installation==$id and .host==$host and
      $owner[0].schema==1 and $owner[0].installation==$id and $owner[0].host==$host and
      ($owner[0].uuid|type=="string" and length>0) and .digest==$hash and
      .controllerSourceSHA256==$m[0].controllerSHA256 and .version==$m[0].version and
      $pin[0].schema==1 and $pin[0].sha256==.deploymentInputSHA256 and
      ($compose[0].services.ingress | .image==$m[0].components.ingress.image and
        .user==$m[0].components.ingress.service.user and
        ([.volumes[] | select(.target=="/config")] |
        length==1 and .[0].source==$path and .[0].type=="bind" and .[0].read_only==true))) |
    .deploymentInputSHA256 | select(test("^[a-f0-9]{64}$"))
  ' "$active") || die 'Agent deployment does not match its signed installation'
  actual=$(deployment_inputs_digest "$live") || die 'Cannot read Agent deployment inputs'
  if [[ "$actual" != "$stored" ]]; then
    [[ "$current" == "$sha" ]] || die 'Unreviewed Agent deployment input change'
    agent_file "$previous"
    actual=$(input=$(jq -c --arg prior "$(base64 -w0 < "$previous")" \
      '.operation="rehearse" | .ingressTemplate=$prior' <<< "$input") deployment_inputs_digest "$live") ||
      die 'Cannot check Agent input recovery'
    [[ "$actual" == "$stored" ]] || die 'Agent deployment inputs differ beyond the signed ingress change'
  fi
}

# A 4.0.3 split promoted an existing Agent store without running the fresh
# initializer. An operator can supply the retained, completed bridge on this
# host. Bind its promotion to this Agent and the original signed controller.
# The three digests identify the signed public bridge, Agent and its rendered
# Agent Caddyfile. A different split requires its own evidence review.
check_split_ingress() {
  local source=$1 journal="$1/transaction.json" archive stage p
  [[ "$source" =~ ^/[A-Za-z0-9_./-]+$ && "$source" != "$directory" && -d "$source" && -O "$source" &&
     "$source" == "$(realpath -e -- "$source")" && $(stat -c %a -- "$source") == 700 ]] ||
    die 'Specify a protected retained split directory on the Agent host'
  agent_record "$journal"
  archive=$(jq -er --argjson request "$(jq -ce '{directory,installation,host,origin,agentServerId}' <<< "$input")" '
    select(.schema==1 and .operation=="migrate-split" and .phase=="complete" and .version=="3.25.9" and
      .split.finished==true and .split.agentFilesReady==true and
      .split.agentTarget==($request|{directory,installation,host,origin}) and
      .split.sourceBridge.manifestDigest=="664fc1a0ad5af75d0035cfa7aa6f1927604a26b0d08663c6e1aca397b8b7a392" and
      (.split.sourceBridge.installedPlanDigest|test("^[a-f0-9]{64}$")) and
      (.split.sourceBridge.installationUUID|type=="string" and length>0) and
      .split.agentPromotion.sourceBridge==.split.sourceBridge and
      ($request.agentServerId|type=="string" and length>0) and
      .split.agentPromotion.agentServerId==$request.agentServerId and
      .split.agentPromotion.schema==1 and .split.agentPromotion.kind=="agents" and
      (.split.qualifiedArchiveSHA256|test("^[a-f0-9]{64}$")) and
      .split.agentPromotion.archiveSHA256==.split.qualifiedArchiveSHA256) |
    .split.archive | select(test("^before-split-[0-9]{14}-[a-f0-9]{8}$"))
  ' "$journal") || die 'A completed matching Agent split is required'
  stage="$source/split-agents.$archive"
  [[ -d "$stage" && -O "$stage" && $(stat -c %a -- "$stage") == 700 ]] || die 'Unsafe split promotion directory'
  agent_record "$stage/promotion.json"; agent_record "$stage/compose.json"
  agent_file "$stage/config/ingress/Caddyfile"
  p=$(jq -er --slurpfile journal "$journal" --arg hash "$(agent_hash "$stage/compose.json")" '
    select(.promotion==$journal[0].split.agentPromotion and .promotion.composeSHA256==$hash) |
    .promotion.planDigest' "$stage/promotion.json") || die 'Split promotion or Compose changed'
  agent_manifest "$p"
  [[ $(agent_hash "$directory/manifest.$p.json") == 93e43c980a054c71dea78e0fb7afec1cf46c118d51fec22c6d7d086eaa533987 &&
     $(agent_hash "$directory/trust.$p.pub") == fc4ec4d5f5fb6353e0eb87048b56c11555a08faa007c1fc4c33ea52f64842fc2 &&
     $(agent_hash "$stage/config/ingress/Caddyfile") == fdf89b5fe2bc53f9b7f7b7c492b939cc0a44df7992ebd949950f73c02fa5021b ]] ||
    die 'The original signed split Agent release and template must match'
  jq -e --arg base "$base" --slurpfile m "$directory/manifest.$p.json" '
    .services.ingress | .image==$m[0].components.ingress.image and .user==$m[0].components.ingress.service.user and
    any(.volumes[]; .target=="/config" and .source==$base and .type=="bind" and .read_only==true)
  ' "$stage/compose.json" >/dev/null || die 'The split ingress belongs to a different installation'
  jq -nc --arg id "$installation" --arg host "$host" --arg path "$file" --arg plan "$p" \
    --arg hash "$(agent_hash "$stage/config/ingress/Caddyfile")" --arg proof "$(agent_hash "$journal")" \
    --slurpfile owner "$directory/installation.json" '
    {schema:1,source:"migrate-split",installation:$id,host:$host,uuid:$owner[0].uuid,
     splitPlan:$plan,transactionSHA256:$proof,files:{($path):$hash}}'
}

refresh_agent_ingress() (
  local base="$directory/config/ingress" record="$directory/config/.initializer/receipt.json"
  local file="$base/Caddyfile" previous="$base/Caddyfile.previous" template prior sha scratch current
  local service installation source receipt split="$directory/config/.split-ingress.json"
  jq -e '.kind=="agents" and .placements["hive-registry"]==null and
    .console.host==.host and .placements.ingress.configDirectory==(.directory+"/config/ingress")' <<< "$input" >/dev/null ||
    die 'Invalid linked Agent ingress placement'
  service=$(jq -er '.registry.serviceUser | select(test("^[0-9]+:[0-9]+$"))' <<< "$input")
  installation=$(jq -er .installation <<< "$input")
  source=$(jq -r '.registry.splitIngressSource // ""' <<< "$input")
  [[ -d "$directory/config" && -O "$directory/config" && $(stat -c %a "$directory/config") == 700 &&
     $(stat -c %u:%g:%a "$base") == "$service:700" ]] || die 'Unexpected Agent configuration directory owner or mode'
  agent_file "$file"
  template=$(jq -er .ingressTemplate <<< "$input" | base64 -d)
  grep -Fq 'reverse_proxy unix//run/hive-node/agent.sock' <<< "$template" &&
    grep -Fq 'HIVE_OPS_IDENTITY_ORIGIN' <<< "$template" &&
    ! grep -Fq 'hive-registry:8095' <<< "$template" || die 'Expected the signed Agent ingress template'
  sha=$(printf '%s\n' "$template" | sha256sum | cut -d " " -f1)
  current=$(agent_hash "$file")
  check_agent_release

  if [[ -e "$directory/config/.initializer" || -L "$directory/config/.initializer" ]]; then
    [[ -z "$source" && ! -e "$split" && ! -L "$split" && -O "$directory/config/.initializer" &&
       $(stat -c %a "$directory/config/.initializer") == 700 ]] || die 'Ambiguous Agent ingress ownership'
    agent_record "$record"
    receipt=$(jq -ce 'select(.phase=="complete")' "$record") || die 'Missing completed Agent initialization'
  else
    record=$split
    if [[ -e "$record" || -L "$record" ]]; then
      agent_record "$record"
      receipt=$(jq -ce --slurpfile owner "$directory/installation.json" '
        select(.source=="migrate-split" and .uuid==$owner[0].uuid and
          (.splitPlan|test("^[a-f0-9]{64}$")) and (.transactionSHA256|test("^[a-f0-9]{64}$")))
      ' "$record") || die 'Invalid split Agent ingress record'
    else
      [[ -n "$source" && $(jq -er .operation <<< "$input") == upgrade ]] ||
        die 'Missing Agent initializer. For a verified split supply HIVE_SPLIT_INGRESS_SOURCE on upgrade'
      receipt=$(check_split_ingress "$source") || die 'Cannot prove original split Agent ownership'
    fi
  fi
  prior=$(jq -er --arg host "$host" --arg id "$installation" --arg path "$file" '
    select(.schema==1 and .host==$host and .installation==$id) |
    .files[$path] | select(test("^[a-f0-9]{64}$"))' <<< "$receipt") || die 'Missing Agent ingress ownership receipt'

  # Use a controller-owned staging directory, outside the service-writable
  # mount. No controller receipt or private scratch file is exposed to ingress.
  scratch=$(mktemp -d "$directory/config/.refresh.XXXXXXXX")
  trap 'rm -f -- "$scratch/current" "$scratch/previous" "$scratch/receipt"; rmdir -- "$scratch"' EXIT
  if [[ "$current" == "$sha" ]]; then
    [[ "$prior" != "$sha" ]] || return 0
    agent_file "$previous"
    [[ "$(agent_hash "$previous")" == "$prior" ]] || die 'Cannot verify interrupted Agent ingress refresh'
  else
    [[ ! -L "$previous" && ! -d "$previous" && "$current" == "$prior" ]] ||
      die 'Unreviewed Agent ingress change. Preserve the file and reconcile with the installation receipt'
    cp -p -- "$file" "$scratch/previous"
    agent_file "$scratch/previous"
    [[ $(agent_hash "$scratch/previous") == "$prior" ]] || die 'The Agent ingress changed during refresh'
    printf '%s\n' "$template" > "$scratch/current"
    if [[ "$(stat -c %u:%g "$scratch/current")" != "$service" ]]; then chown "$service" "$scratch/current"; fi
    chmod 0600 "$scratch/current"
    sync -f "$scratch/current"
    mv -T -- "$scratch/previous" "$previous"
    mv -T -- "$scratch/current" "$file"
  fi
  agent_file "$file"
  [[ $(agent_hash "$file") == "$sha" ]] || die 'The signed Agent ingress was not installed'
  jq --arg path "$file" --arg sha "$sha" '.files[$path]=$sha' <<< "$receipt" > "$scratch/receipt"
  chmod 600 "$scratch/receipt"
  sync -f "$scratch/receipt"
  mv -T -- "$scratch/receipt" "$record"
  sync -f "$directory/config"
)
# The ingress configuration belongs to the release: an upgrade, rollback or adoption installs
# this controller's Caddyfile wherever it differs, such as a release that adds the registry
# route or changes an upstream transport. Fresh installs publish it already. The previous file
# is retained beside it (Caddyfile.pre-registry when it had no registry route, otherwise
# Caddyfile.previous). The ingress reads it when it next starts.
refresh_ingress() {
  local caddyfile="$directory/config/ingress/Caddyfile" template receipt="$directory/config/.initializer/receipt.json" previous
  [[ -f "$caddyfile" && ! -L "$caddyfile" ]] || return 0
  template=$(jq -er .ingressTemplate <<< "$input" | base64 -d)
  grep -q 'hive-registry:8095' <<< "$template" || die 'Controller ingress template has no registry route'
  # Caddy accepts only a single * wildcard for optional imports. Refuse
  # unintended matches, including retained copies, before activating a template.
  if grep -Fq 'import /config/native-routes.*addy' <<< "$template"; then
    local fragment stem
    for stem in native-routes native-listeners native-routes-01-magnus-services native-routes-02-magnus-metrics; do
      for fragment in "$directory/config/ingress/$stem".*addy; do
        [[ -e "$fragment" || -L "$fragment" ]] || continue
        [[ "$fragment" == "$directory/config/ingress/$stem.caddy" && -f "$fragment" && ! -L "$fragment" ]] ||
          die 'Unexpected optional ingress fragment. Move backup copies outside the ingress configuration directory before upgrading.'
      done
    done
  fi
  # The Magnus host agent port imports its route set from the Caddyfile.
  if [[ -f "$directory/config/ingress/native-listeners-magnus-agents.caddy" ]] &&
     jq -e 'any(.console.nativeListeners[]?; .component=="magnus")' <<< "$input" >/dev/null && ! grep -q '^(magnus_agent_listener) {' <<< "$template"; then
    die 'This installation publishes a Magnus host agent port, which this controller cannot serve; use the controller of the release that installed it'
  fi
  ! cmp -s -- "$caddyfile" <(printf '%s\n' "$template") || return 0
  previous="$caddyfile.previous"; grep -q 'hive-registry:8095' "$caddyfile" || previous="$caddyfile.pre-registry"
  cp -p -- "$caddyfile" "$previous"
  printf '%s\n' "$template" > "$caddyfile.new"
  chown --reference="$caddyfile" "$caddyfile.new"; chmod --reference="$caddyfile" "$caddyfile.new"
  sync -f "$caddyfile.new"; mv -T -- "$caddyfile.new" "$caddyfile"
  if [[ -f "$receipt" && ! -L "$receipt" ]] && jq -e --arg path "$caddyfile" '.files[$path]!=null' "$receipt" >/dev/null; then
    jq --arg path "$caddyfile" --arg sha "$(sha256sum "$caddyfile" | cut -d ' ' -f1)" '.files[$path]=$sha' "$receipt" > "$receipt.new"
    chmod 600 "$receipt.new"; mv -T -- "$receipt.new" "$receipt"
  fi
}
# Reports what this host actually runs. Never fails on an absent or stopped service.
observe() {
  local compose="$directory/compose.json" services='' row service image container state health running local_image matches reference active=false receipt=null phase=null catalog=null version
  # Older installations may still have separate role receipts. Interpret them
  # for status only, without resuming or promoting a held transaction.
  local split_phase=null split_archive split_plan role_transaction
  if [[ -f "$directory/receipt.json" && -f "$compose" ]] && jq -e '.services|type=="object"' "$compose" >/dev/null 2>&1; then
    active=true
    receipt=$(jq -c '{version,digest,plan}' "$directory/receipt.json")
    phase=$(jq -c '.phase // null' "$directory/transaction.json" 2>/dev/null || printf 'null\n')
    if jq -e '.kind=="ops"' <<< "$input" >/dev/null && [[ -f "$directory/transaction.json" && ! -L "$directory/transaction.json" ]]; then
      split_plan=$(jq -r '.plan' <<< "$receipt")
      split_archive=$(jq -r --arg plan "$split_plan" '
        select(.operation=="migrate-split" and .split.opsPromotion.planDigest==$plan and
          (.phase|IN("ops-live","agents-starting","agents-live"))) |
        .split.archive|select(test("^before-split-[0-9]{14}-[a-f0-9]{8}$"))
      ' "$directory/transaction.json")
      if [[ -n "$split_archive" && "$split_plan" =~ ^[a-f0-9]{64}$ ]]; then
        role_transaction="$directory/ops-transaction.$split_archive.$split_plan.json"
        if [[ -f "$role_transaction" && ! -L "$role_transaction" ]] &&
          jq -e --arg plan "$split_plan" '.operation=="migrate-split" and .plan==$plan and .phase=="complete"' "$role_transaction" >/dev/null; then
          split_phase=$phase
          phase='"complete"'
        fi
      fi
    fi
    version=$(jq -r .version <<< "$receipt")
    [[ ! -f "$directory/releases/$version/manifest" ]] || catalog=$(jq -c '.components|to_entries|map({id:.key,image:.value.image,storageFormat:(.value.storageFormat // null),version:(.value.version // null),catalog:(.value.catalog!=null)})' "$directory/releases/$version/manifest")
    while IFS= read -r service; do
      image=$(jq -r --arg name "$service" '.services[$name].image' "$compose")
      container=$(docker compose -f "$compose" ps -aq "$service" 2>/dev/null | head -n 1 || true)
      state=missing health='' running='' local_image='' matches=false
      if [[ -n "$container" ]] && reference=$(docker inspect -f '{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{end}}|{{.Config.Image}}|{{.Image}}' "$container" 2>/dev/null); then
        IFS='|' read -r state health running local_image <<< "$reference"
        [[ "$running" == "$image" && "$local_image" == "$(docker image inspect -f '{{.Id}}' "$image" 2>/dev/null || true)" ]] && matches=true
      fi
      # runningImage is the container's configured reference and imageId the local image it runs.
      row=$(jq -nc --arg service "$service" --arg image "$image" --arg state "$state" --arg health "$health" --argjson matches "$matches" --arg running "$running" --arg id "$local_image" \
        '{service:$service,image:$image,state:$state,health:$health,imageMatches:$matches,runningImage:(if $running=="" then null else $running end),imageId:(if ($id|test("^sha256:[a-f0-9]{64}$")) then $id else null end)}')
      services+="$row"$'\n'
    done < <(jq -r '.services|keys[]' "$compose")
  fi
  jq -n --arg host "$host" --argjson active "$active" --argjson receipt "$receipt" --argjson phase "$phase" --argjson splitPhase "$split_phase" \
    --slurpfile catalog <(printf '%s' "$catalog") --slurpfile services <(printf '%s' "$services") \
    '{host:$host,active:$active,receipt:$receipt,transactionPhase:$phase,catalog:$catalog[0],services:$services} +
     (if $splitPhase==null then {} else {$splitPhase} end)'
}
# Prepare a separate mount for a subsequent signed upgrade. The current plan,
# including its rollback config and ingress attribution, stays byte-for-byte intact.
stage_emberfold_route() (
  local base="$directory/config/ingress" source="$directory/config/emberfold"
  local link="$directory/config/agent-link/agent-link.json" installation service user target approve
  local scratch old before after digest destination review hash current=unchanged sha=required
  installation=$(jq -er .installation <<< "$input")
  service=$(jq -er .registry.ingressUser <<< "$input")
  user=$(jq -er '.registry.user|select(test("^[0-9]+:[0-9]+$"))' <<< "$input")
  approve=$(jq -r .registry.approve <<< "$input")
  jq -e '.kind=="agents" and .placements.emberpath!=null and .console.host==.host and
    .placements.emberfold.configDirectory==(.directory+"/config/emberfold") and
    .placements.ingress.configDirectory==(.directory+"/config/ingress")' <<< "$input" >/dev/null ||
    die 'Expected the standard linked Agent placement with Emberfold and Emberpath'
  agent_record "$link"
  agent_record "$directory/transaction.json"
  jq -e '.phase=="complete"' "$directory/transaction.json" >/dev/null || die 'Finish the active transaction first'
  # There is no interrupted-ingress exception for this command.
  check_agent_release
  [[ $(stat -c %u:%a "$directory/config") == "$EUID:700" && -d "$source" && ! -L "$source" &&
     $(stat -c %u:%g:%a "$source") == "$user:700" ]] || die 'Unsafe Emberfold source directory'
  jq -e --arg user "$user" --arg path "$source" '
    .services.emberfold | .user==$user and
    ([.volumes[] | select(.target=="/config")]| length==1 and .[0].source==$path and
      .[0].type=="bind" and .[0].read_only==true)' "$directory/compose.json" >/dev/null ||
    die 'Emberfold does not use the expected read-only configuration'
  target=$(jq -er --argjson request "$input" '
    select(.origin==$request.origin and .serverId==$request.registry.server and
      (.origin|test("^https://[A-Za-z0-9.-]+(:[0-9]+)?$")))|.origin+"/v1"' "$link") ||
    die 'Expected the approved linked Agent origin'
  [[ $(find "$source" -mindepth 1 -maxdepth 1 -printf x) == xx &&
     -f "$source/authority.pem" && ! -L "$source/authority.pem" &&
     $(stat -c %u:%g:%a:%h "$source/authority.pem") == "$user:644:1" ]] ||
    die 'Expected only service.json and the public authority certificate'
  service=$user
  agent_file "$source/service.json"
  [[ $(stat -c %s "$source/service.json") -le 1048576 ]] || die 'Oversized Emberfold configuration'
  before=$(agent_hash "$source/service.json")
  old=$(jq -er '
    . as $config | [.providers[] | select(.id=="emberpath")] |
    select(length==1) | .[0] | select(.type=="http" and .api_key_env=="EMBERPATH_API_KEY") |
    .base_url | select(test("^https://[A-Za-z0-9.-]+:4020/v1$") and
      (sub(":4020/v1$";"/api/oathweave")==$config.oathweave.issuer))' "$source/service.json") ||
    die 'Expected a single legacy Emberpath HTTP provider on the issuer host'
  [[ "$old" != "$target" ]] || die 'The provider already uses the linked origin'
  scratch=$(mktemp -d "$directory/.emberfold-route.XXXXXXXX")
  trap 'rm -rf -- "$scratch"' EXIT
  # Substitute the sole quoted URL. Avoid reserializing credentials or numeric fields.
  jq -Rrsj --arg old "\"$old\"" --arg target "\"$target\"" '
    split($old) | if length==2 then join($target) else error("ambiguous legacy URL") end' \
    "$source/service.json" > "$scratch/service.json"
  jq -es --slurpfile src "$source/service.json" --arg target "$target" '
    length==1 and ($src|length)==1 and
    .[0]==($src[0]|(.providers[] |select(.id=="emberpath")|.base_url)=$target)' "$scratch/service.json" >/dev/null ||
    die 'The proposed provider edit differs outside its URL'
  cp -- "$source/authority.pem" "$scratch/authority.pem"
  after=$(agent_hash "$scratch/service.json")
  digest=$(emberfold_route_digest "$scratch")
  destination="$directory/config/emberfold-linked-$digest"
  review=$(jq -nc --arg target "$target" --arg path "$destination" --arg before "$before" --arg after "$after" \
    --argjson request "$input" --slurpfile active "$directory/receipt.json" '
    {installation:$request.installation,host:$request.host,activePlan:$active[0].plan,
     releaseDigest:$request.digest,configDirectory:$path,target:$target,beforeSHA256:$before,afterSHA256:$after}')
  hash=$(printf '%s' "$review"|sha256sum|cut -d' ' -f1)
  if [[ -n "$approve" ]]; then
    [[ "$hash" == "$approve" ]] || die 'Review the current Emberfold route plan before staging'
    service=$(jq -er .registry.ingressUser <<< "$input")
    check_agent_release
    if [[ -e "$destination" || -L "$destination" ]]; then
      [[ -d "$destination" && ! -L "$destination" && $(stat -c %u:%g:%a "$destination") == "$user:700" &&
         $(stat -c %u:%g:%a:%h "$destination/service.json") == "$user:600:1" &&
         $(stat -c %u:%g:%a:%h "$destination/authority.pem") == "$user:644:1" &&
         $(emberfold_route_digest "$destination") == "$digest" ]] || die 'Unexpected staged configuration'
    else
      chmod 644 "$scratch/authority.pem"
      chown "$user" "$scratch/service.json" "$scratch/authority.pem" "$scratch"
      sync -f "$scratch"
      mv -T -- "$scratch" "$destination"
      trap - EXIT
      sync -f "$directory/config"
    fi
  fi
  jq --arg hash "$hash" --arg approved "$approve" '.+{plan:$hash,staged:($approved!="")}' <<< "$review"
)

case "$action" in
  registry-stage-emberfold) lock; stage_emberfold_route;;
  registry-provision) placed || exit 0; install -d -m 700 "$directory"; lock; provision;;
  registry-refresh-ingress)
    if jq -e '.kind=="agents"' <<< "$input" >/dev/null; then
      lock; refresh_agent_ingress
    else
      placed || exit 0; lock; refresh_ingress
    fi;;
  registry-start)
    # Starts before the products it records, on this host only.
    placed || exit 0
    lock
    install -d -m 700 "$directory/data"
    owner=$(jq -er .registry.serviceUser <<< "$input")
    [[ -d "$directory/data/$component" ]] || install -d -m 700 -o "${owner%:*}" -g "${owner#*:}" "$directory/data/$component"
    docker compose -f "$(definition)" up -d --no-deps --wait --wait-timeout 120 "$component"
    ;;
  registry-observe) observe;;
  registry-write)
    placed || die 'The registry is not placed on this host'
    lock
    jq -c .registry.body <<< "$input" | client "$(jq -er .registry.method <<< "$input")" "$(jq -er .registry.path <<< "$input")" write
    ;;
  registry-read)
    placed || die 'The registry is not placed on this host'
    client GET "$(jq -er .registry.path <<< "$input")" "$(jq -er '.registry.level // "read"' <<< "$input")"
    ;;
  *) die 'Unknown registry action';;
esac

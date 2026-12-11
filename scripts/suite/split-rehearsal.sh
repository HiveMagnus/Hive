#!/usr/bin/env bash

# A stopped copy can exercise the release's core product migrations before linking the clones.
# The archived bridge Compose file supplies evidence only. Use the freshly rendered candidates.
hive_split_rehearse_stores() (
  set -Eeuo pipefail
  umask 077
  local verified=$1 workspace=$2 plan="$1/plan.json" kind
  python3 "$HIVE_ROOT/scripts/suite/split-archive.py" verify-preparation "$plan" "$workspace" > "$verified/prepared.json"
  workspace=$(realpath -e -- "$workspace")
  [[ ! -L "$workspace/.rehearsal.lock" ]] || hive_die 'Unsafe split rehearsal lock'
  exec 9>"$workspace/.rehearsal.lock"
  flock -xn 9 || hive_die 'This split workspace is already being rehearsed'
  for kind in ops agents; do
    hive_split_render_candidate "$verified/$kind.json" "$workspace" > "$verified/$kind.compose"
    cmp -s "$verified/$kind.compose" "$workspace/$kind/compose.rehearsal.json" ||
      hive_die "The $kind Compose file differs from the verified rehearsal candidate"
    jq '.manifest' "$verified/$kind.json" > "$verified/$kind.manifest"
    hive_split_rehearse_kind "$kind" "$workspace" "$verified" > "$verified/$kind.result"
  done
  python3 "$HIVE_ROOT/scripts/suite/split-archive.py" verify-identity "$plan" "$workspace" > "$verified/identity.json"
  local receipt
  receipt=$(mktemp "$workspace/.storage-rehearsal.XXXXXX")
  jq -n --slurpfile ops "$verified/ops.result" --slurpfile agents "$verified/agents.result" \
    --slurpfile identity "$verified/identity.json" --slurpfile prepared "$verified/prepared.json" '
    {schema:1,stage:"stores-verified",isolated:true,archiveSHA256:$prepared[0].archiveSHA256,sourceBridge:$prepared[0].sourceBridge,
      ops:$ops[0],agents:$agents[0],identity:$identity[0]}
  ' > "$receipt"
  mv -T -- "$receipt" "$workspace/storage-rehearsal.json"
  cat "$workspace/storage-rehearsal.json"
)

hive_split_rehearse_kind() (
  set -Eeuo pipefail
  umask 077
  local kind=$1 workspace=$2 verified=$3 site spec manifest formats candidates service owner path
  site="$workspace/$kind"
  spec="$site/compose.rehearsal.json"
  manifest="$verified/$kind.manifest"
  formats="$workspace/bridge-records/data-formats.json"
  [[ -f "$formats" && ! -L "$formats" ]] || hive_die 'The bridge archive has no recorded product storage formats'
  case "$kind" in
    ops) candidates='["hive-registry","oathweave-redis","oathweave"]';;
    agents) candidates='["emberpath","hivemem-qdrant","hivemem","hiveskills"]';;
  esac
  local -a names=() arguments=() stores=()
  local -a compose=(docker --host unix:///var/run/docker.sock compose -f "$spec")
  mapfile -t names < <(jq -r --argjson selected "$candidates" --slurpfile p "$verified/prepared.json" '
    .services as $services | $selected[] | . as $name |
    select($services[$name]!=null and $p[0].placements[$name]!=null)
  ' "$spec")
  jq -e --argjson selected "$(printf '%s\n' "${names[@]}" | jq -Rsc 'split("\n")|map(select(length>0))')" '
    all(.services|to_entries[]|select(.key as $name|$selected|index($name)!=null);
      all((.value.depends_on // {} | if type=="array" then . else keys end)[]; . as $name | $selected|index($name)!=null))
  ' "$spec" >/dev/null || hive_die 'A restored service needs a dependency outside the rehearsal selection'
  if (("${#names[@]}" == 0)); then jq -nc '{services:[],migrations:[]}'; return; fi
  local running
  running=$("${compose[@]}" ps -q) || hive_die 'The local rehearsal project could not be inspected'
  [[ -z "$running" ]] || hive_die 'The rehearsal project already has running services'
  local -a completed=()
  local storage_from storage_to
  for service in "${names[@]}"; do
    storage_from=$(jq -er --arg service "$service" '.[$service] // "unversioned"' "$formats")
    storage_to=$(jq -er --arg service "$service" '.components[$service].storageFormat // "unversioned"' "$manifest")
    [[ "$storage_from" != "$storage_to" ]] || continue
    [[ "${HIVE_ALLOW_MIGRATIONS:-false}" == true ]] || hive_die 'The signed rehearsal needs --allow-migrations for restored stores'
    jq -e --arg service "$service" --arg from "$storage_from" '
      .components[$service].migration | .from==$from and (.command|type=="array" and length>0 and all(.[];type=="string"))
    ' "$manifest" >/dev/null || hive_die "No signed migration from the archived format of $service"
  done
  for service in "${names[@]}"; do
    owner=$(jq -er --arg service "$service" '.services[$service].user|select(test("^[1-9][0-9]*:[1-9][0-9]*$"))' "$spec")
    while IFS= read -r path; do
      [[ "$path" == "$site/"* && -f "$path" && ! -L "$path" && "$path" == "$(realpath -e -- "$path")" ]] ||
        hive_die 'A restored environment file is missing or outside its workspace'
      (( (8#$(stat -c %a "$path") & 077)==0 )) || hive_die 'Restored environment files must be owner-only'
    done < <(jq -r --arg service "$service" '.services[$service].env_file[]?' "$spec")
    while IFS= read -r path; do
      [[ "$path" == "$site/"* && -d "$path" && ! -L "$path" && "$path" == "$(realpath -e -- "$path")" ]] ||
        hive_die 'A restored service mount is missing or outside its workspace'
      [[ -z $(find "$path" ! -type f ! -type d -print -quit) ]] ||
        hive_die 'A restored service mount contains a link or special file'
      chown -hR -- "$owner" "$path"
    done < <(jq -r --arg service "$service" '
      .services[$service].volumes[]? | select(.target=="/data" or .target=="/config") | .source
    ' "$spec")
  done
  local log="$site/storage-rehearsal.log"
  [[ ! -L "$log" ]] || hive_die 'Unsafe split rehearsal log'
  : > "$log"
  trap '"${compose[@]}" down --timeout 25 >> "$log" 2>&1 || true' EXIT
  for service in "${names[@]}"; do
    storage_from=$(jq -er --arg service "$service" '.[$service] // "unversioned"' "$formats")
    storage_to=$(jq -er --arg service "$service" '.components[$service].storageFormat // "unversioned"' "$manifest")
    [[ "$storage_from" != "$storage_to" ]] || continue
    mapfile -t arguments < <(jq -r --arg service "$service" '.components[$service].migration.command[]' "$manifest")
    mapfile -t stores < <(jq -r --arg service "$service" '
      .components as $components | ($components[$service].requiresLocal // [])[] | select($components[.].kind=="datastore")
    ' "$manifest")
    if (("${#stores[@]}")); then "${compose[@]}" up -d --pull never --wait --wait-timeout 150 "${stores[@]}" >> "$log" 2>&1; fi
    "${compose[@]}" run --pull never --no-deps --rm -T "$service" "${arguments[@]}" < /dev/null >> "$log" 2>&1 ||
      hive_die "Migration of restored $service failed; the protected workspace holds its log"
    completed+=("$service")
  done
  "${compose[@]}" up -d --pull never --wait --wait-timeout 180 "${names[@]}" >> "$log" 2>&1 ||
    hive_die "Restored $kind services failed their health checks; the protected workspace holds their log"
  "${compose[@]}" down --timeout 25 >> "$log" 2>&1
  trap - EXIT
  jq -n --args --argjson migrations "$(printf '%s\n' "${completed[@]}" | jq -Rsc 'split("\n")|map(select(length>0))')"     '{services:$ARGS.positional,$migrations}' "${names[@]}"
)

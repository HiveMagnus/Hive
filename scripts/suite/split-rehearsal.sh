#!/usr/bin/env bash

# Run signed storage migrations for the restored products before linking the clones.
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

hive_split_check_rehearsal_dependencies() { # VERIFIED_COMPOSE SERVICE...
  local spec=$1
  shift
  jq -e --args '
    $ARGS.positional as $selected | .services as $services |
    all($selected[]; $services[.] as $service | $service != null and
      all(($service.depends_on // {} | if type=="array" then . else keys end)[];
        . as $dependency | $selected|index($dependency)!=null))
  ' "$@" < "$spec" >/dev/null
}

hive_split_rehearse_kind() (
  set -Eeuo pipefail
  umask 077
  local kind=$1 workspace=$2 verified=$3 site spec manifest formats candidates migration_names service owner path
  site="$workspace/$kind"
  spec="$verified/$kind.compose"
  manifest="$verified/$kind.manifest"
  formats="$workspace/bridge-records/data-formats.json"
  [[ -f "$formats" && ! -L "$formats" ]] || hive_die 'The bridge archive has no recorded product storage formats'
  case "$kind" in
    ops) candidates='["hive-registry","oathweave-redis","oathweave"]';;
    agents) candidates='["emberpath","hivemem-qdrant","hivemem","hiveskills"]';;
  esac
  local -a names=() migrations=() checked=() arguments=() stores=() startup=()
  mapfile -t names < <(jq -r --argjson selected "$candidates" --slurpfile p "$verified/prepared.json" '
    .services as $services | $selected[] | . as $name |
    select($services[$name]!=null and $p[0].placements[$name]!=null)
  ' "$spec")
  # Optional services may depend on the linked installation. Migrate their stores
  # without adding those services to the isolated health checks.
  migration_names=$(jq -ce --argjson core "$candidates" --slurpfile p "$verified/prepared.json" --slurpfile f "$formats" --slurpfile m "$manifest" '
    select(($f|length)==1 and ($f[0]|type)=="object") |
    .services as $services | [
      ($core + (($services|keys) - $core))[] as $name |
      select($services[$name]!=null and $p[0].placements[$name]!=null and
        ($f[0][$name] // "unversioned") != ($m[0].components[$name].storageFormat // "unversioned")) | $name
    ]
  ' "$spec") || hive_die 'The archived storage formats cannot be used to select signed migrations'
  mapfile -t migrations < <(jq -r '.[]' <<< "$migration_names")
  hive_split_check_rehearsal_dependencies "$spec" "${names[@]}" ||
    hive_die 'A restored service needs a dependency outside the rehearsal selection'
  if (( ${#names[@]} + ${#migrations[@]} == 0 )); then jq -nc '{services:[],migrations:[]}'; return; fi
  local project running
  project=$(hive_split_rehearsal_project "$spec") || hive_die 'Invalid split rehearsal project'
  running=$(hive_split_running_rehearsal "$project") || hive_die 'The local rehearsal project could not be inspected'
  [[ -z "$running" ]] || hive_die 'The rehearsal project already has running services'
  local storage_from studio_agent_server=''
  local -a magnus_verifier=()
  checked=("${names[@]}" "${migrations[@]}")
  startup=("${names[@]}")
  for service in "${migrations[@]}"; do
    storage_from=$(jq -er --arg service "$service" '.[$service] // "unversioned"' "$formats")
    [[ "${HIVE_ALLOW_MIGRATIONS:-false}" == true ]] || hive_die 'The signed rehearsal needs --allow-migrations for restored stores'
    jq -e --arg service "$service" --arg from "$storage_from" '
      .components[$service].migration | .from==$from and (.command|type=="array" and length>0 and all(.[];type=="string"))
    ' "$manifest" >/dev/null || hive_die "No signed migration from the archived format of $service"
    if [[ "$service" == magnus ]]; then
      # Magnus stays stopped in the rehearsal. Verify the exact signed product schema
      # on its private datastores before the promotion can record the new format.
      jq -e '.components.magnus |
        .initialization.image==.image and .initialization.command==.migration.command and
        .initialization.entrypoint==null and .initialization.workingDirectory==null and
        .initialization.verificationCommand==["verify-initialization"]
      ' "$manifest" >/dev/null || hive_die 'The restored Magnus migration needs its signed schema verifier'
      mapfile -t magnus_verifier < <(jq -r '.components.magnus.initialization.verificationCommand[]' "$manifest")
    fi
    if [[ "$service" == ardentstudio ]] && jq -e '.components.ardentstudio.storageFormat=="ardentstudio-schema-18"' "$manifest" >/dev/null; then
      studio_agent_server=$(jq -er 'select(.config.components.hivemem!=null) |
        .config.ops.agentServerId // .config.installation' "$verified/agents.json") ||
        hive_die 'The restored Studio store needs a HiveMem Agent server in the split plan'
    fi
    mapfile -t stores < <(jq -r --arg service "$service" '
      .components as $components | ($components[$service].requiresLocal // [])[] | select($components[.].kind=="datastore")
    ' "$manifest")
    hive_split_check_rehearsal_dependencies "$spec" "${stores[@]}" ||
      hive_die "A migration datastore for $service needs a dependency outside the migration selection"
    checked+=("${stores[@]}")
    startup+=("${stores[@]}")
  done
  mapfile -t checked < <(printf '%s\n' "${checked[@]}" | sort -u)
  for service in "${checked[@]}"; do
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
  # Compose can read every service's env_file before it selects which services to run.
  # The full candidate is verified above. Use just the checked services to execute the
  # rehearsal. Standalone migrations already run with --no-deps.
  local runtime_spec="$verified/$kind.runtime.compose" auto_start
  auto_start=$(jq -cn --args '$ARGS.positional' "${startup[@]}")
  jq -e --argjson autoStart "$auto_start" --args '
    $ARGS.positional as $checked |
    .services |= with_entries(.key as $name |
      select($checked|index($name)!=null) |
      if ($autoStart|index($name))==null then del(.value.depends_on) else . end)
  ' "${checked[@]}" < "$spec" > "$runtime_spec"
  local -a compose=(docker --host unix:///var/run/docker.sock compose --project-name "$project"
    --project-directory "$site" -f "$runtime_spec")
  local log="$site/storage-rehearsal.log"
  [[ ! -L "$log" ]] || hive_die 'Unsafe split rehearsal log'
  : > "$log"
  trap '"${compose[@]}" down --timeout 25 >> "$log" 2>&1 || true' EXIT
  for service in "${migrations[@]}"; do
    mapfile -t arguments < <(jq -r --arg service "$service" '.components[$service].migration.command[]' "$manifest")
    if [[ "$service" == ardentstudio && -n "$studio_agent_server" ]]; then
      arguments+=(--hivemem-agent-server "$studio_agent_server")
    fi
    mapfile -t stores < <(jq -r --arg service "$service" '
      .components as $components | ($components[$service].requiresLocal // [])[] | select($components[.].kind=="datastore")
    ' "$manifest")
    if (("${#stores[@]}")); then "${compose[@]}" up -d --pull never --wait --wait-timeout 150 "${stores[@]}" >> "$log" 2>&1; fi
    "${compose[@]}" run --pull never --no-deps --rm -T "$service" "${arguments[@]}" < /dev/null >> "$log" 2>&1 ||
      hive_die "Migration of restored $service failed; the protected workspace holds its log"
    if [[ "$service" == magnus ]]; then
      "${compose[@]}" run --pull never --no-deps --rm -T "$service" "${magnus_verifier[@]}" < /dev/null >> "$log" 2>&1 ||
        hive_die 'The restored Magnus schema did not pass its signed verifier; the protected workspace holds its log'
    fi
  done
  if (("${#names[@]}" > 0)); then
    "${compose[@]}" up -d --pull never --wait --wait-timeout 180 "${names[@]}" >> "$log" 2>&1 ||
      hive_die "Restored $kind services failed their health checks; the protected workspace holds their log"
  fi
  "${compose[@]}" down --timeout 25 >> "$log" 2>&1
  trap - EXIT
  jq -n --args --argjson migrations "$(printf '%s\n' "${migrations[@]}" | jq -Rsc 'split("\n")|map(select(length>0))')" \
    '{services:$ARGS.positional,$migrations}' "${names[@]}"
)

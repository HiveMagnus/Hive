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

hive_split_cutover() (
  set -Eeuo pipefail
  umask 077
  local operation=$1 verified=$2 workspace=$3 state host source_plan
  host=$(jq -er '.ops.host' "$verified/plan.json")
  # The host journal includes both destinations, even though the hold uses the bridge configuration.
  source_plan=$(jq -c '{bridge,ops,agents}' "$verified/plan.json")
  HIVE_PLAN_DIGEST=$(printf '%s\n' "$source_plan" | sha256sum | cut -d ' ' -f1)
  HIVE_NATIVE_BACKUP_TOOL=$(base64 -w0 "$HIVE_ROOT/scripts/suite/native-backup-coordinator.mjs")
  if [[ "$operation" == rollback ]]; then
    [[ -z "$workspace" ]] || hive_die 'Rollback uses the bridge host transaction instead of a rehearsal workspace'
    hive_action "$host" split-bridge-resume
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

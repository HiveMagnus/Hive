#!/usr/bin/env bash

# The ordinary host runtime holds controller.lock while these functions run.
split_bridge_source() {
  local file
  [[ "$directory" == "$(realpath -e -- "$directory")" ]] || die 'The bridge directory must be canonical'
  for file in installation.json receipt.json compose.json; do
    [[ -f "$directory/$file" && ! -L "$directory/$file" ]] || die 'The bridge installation records must be regular files'
  done
  jq -ce --slurpfile owner "$directory/installation.json" --slurpfile release "$directory/receipt.json" \
    --slurpfile compose "$directory/compose.json" '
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
      (.phase|IN("prepared","quiesced","backed-up","recovery-required","split-resuming"))) |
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
  [[ $(tree_digest "$directory/data") == "$(jq -er .dataSHA256 "$backup/receipt.json")" &&
     $(tree_digest "$directory/config") == "$(jq -er .configSHA256 "$backup/receipt.json")" ]] ||
    die "$1"
}

split_bridge_action() {
  local source state reviewed prefix rehearsed archived qualified=false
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
      if [[ $(jq -r .phase <<< "$state") != split-resuming ]] &&
        { [[ -e "$directory/backups/$archive/receipt.json" || -L "$directory/backups/$archive/receipt.json" ]] ||
          jq -e --arg archive "$archive" '.archive==$archive' "$transaction" >/dev/null; }; then
        split_bridge_verify_archive "$source"
        split_bridge_assert_unchanged 'Bridge files changed after capture; resuming them requires recovery'
      fi;;
  esac
}

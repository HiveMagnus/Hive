#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
source "$(dirname -- "${BASH_SOURCE[0]}")/split-cutover-host.sh"
directory=$(mktemp -d)
trap 'rm -rf -- "$directory"' EXIT
transaction="$directory/transaction.json"
version=3.25.9
plan=$(printf 'b%.0s' {1..64})
source_plan=$(printf 'a%.0s' {1..64})
digest=$(printf 'c%.0s' {1..64})
archive_sha=$(printf 'd%.0s' {1..64})
initial_sha=$(printf 'e%.0s' {1..64})

die() { printf '%s\n' "$*" >&2; exit 1; }
atomic_json() { cat > "$1.tmp"; mv -T -- "$1.tmp" "$1"; }
phase() { jq -r .phase "$transaction" 2>/dev/null || printf 'none\n'; }
closed() { [[ $(phase) == complete || $(phase) == aborted ]]; }
assert_transaction() {
  jq -e --arg plan "$plan" '.plan==$plan and .operation=="migrate-split"' "$transaction" >/dev/null || die 'Other transaction'
}
source <(sed -n '/^assert_stopped() {/,/^}/p' "$(dirname -- "${BASH_SOURCE[0]}")/host-runtime.sh")
compose() {
  [[ "$*" == 'ps --status running -q' && ! -e "$directory/compose-failed" ]] || return 1
  if [[ -e "$directory/serving" ]]; then printf '%s\n' fixture-container; fi
}
verify_archive() { backup="$directory/backups/$archive"; [[ -f "$backup/receipt.json" ]] || die 'Archive missing'; }
tree_digest() { cat "$1/.fixture-digest"; }
refuse() {
  local expected=$1; shift
  if ("$@") > "$directory/refusal" 2>&1; then die "Expected refusal: $expected"; fi
  grep -Fq "$expected" "$directory/refusal" || { cat "$directory/refusal" >&2; exit 1; }
}

printf '%s\n' '{"schema":1,"installation":"fixture-ops","host":"control","uuid":"fixture-uuid"}' > "$directory/installation.json"
jq -n --arg version "$version" --arg digest "$digest" --arg plan "$source_plan" '{$version,$digest,$plan}' > "$directory/receipt.json"
cp "$directory/receipt.json" "$directory/active-release.json"
printf '%s\n' '{"services":{"hive-registry":{}}}' > "$directory/compose.json"
input=$(jq -nc --arg version "$version" --arg digest "$digest" '
  {$version,$digest,operation:"migrate-split",host:"control",installation:"fixture-ops",placements:{"hive-registry":{}}}')
source=$(split_bridge_source)
input=$(jq -c --argjson source "$source" --arg sha "$initial_sha" '.splitCutover={sourceBridge:$source,rehearsalArchiveSHA256:$sha,start:false}' <<< "$input")
refuse 'repeat preflight' split_bridge_action split-bridge-prepare
[[ ! -e "$transaction" ]]
input=$(jq -c '.splitCutover.start=true' <<< "$input")
jq '.plan="changed"' "$directory/active-release.json" > "$directory/receipt.json"
refuse 'matches the signed bridge' split_bridge_action split-bridge-prepare
cp "$directory/active-release.json" "$directory/receipt.json"
first=$(split_bridge_action split-bridge-prepare)
archive=$(jq -er .archive <<< "$first")
input=$(jq -c '.splitCutover.start=false' <<< "$input")
[[ $(split_bridge_action split-bridge-prepare) == "$first" ]]
for action in native-backup-begin quiesce; do split_bridge_validate_operation; done
action=backup refuse 'archive or phase changed' split_bridge_validate_operation
archive=other action=quiesce refuse 'archive or phase changed' split_bridge_validate_operation
wrong_rehearsal=$(jq -c '.splitCutover.rehearsalArchiveSHA256=("1"*64)' <<< "$input")
input=$wrong_rehearsal refuse 'different rehearsal owns' split_bridge_action split-bridge-prepare

jq --arg archive "$archive" '.phase="backed-up" | .archive=$archive' "$transaction" | atomic_json "$transaction"
backup="$directory/backups/$archive"
mkdir -p "$backup" "$directory/data" "$directory/config"
printf '%s' "$digest" > "$directory/data/.fixture-digest"
printf '%s' "$source_plan" > "$directory/config/.fixture-digest"
jq -n --slurpfile release "$directory/receipt.json" --arg sha "$archive_sha" --arg data "$digest" --arg config "$source_plan" '
  {uuid:"fixture-uuid",release:$release[0],sha256:$sha,dataSHA256:$data,configSHA256:$config}
' > "$backup/receipt.json"
split_bridge_action split-bridge-evidence | jq -e --arg archive "$archive" '.stage=="bridge-held" and .archive==$archive and .qualified==null' >/dev/null
jq -e '.split.qualifiedArchiveSHA256==null' "$transaction" >/dev/null
input=$wrong_rehearsal refuse 'does not match the original rehearsal or the exact held archive' split_bridge_action split-bridge-evidence
cp "$backup/receipt.json" "$directory/verified-archive.json"
jq '.release.plan=("f"*64)' "$directory/verified-archive.json" > "$backup/receipt.json"
refuse 'archive belongs to a different installed bridge' split_bridge_action split-bridge-evidence
cp "$directory/verified-archive.json" "$backup/receipt.json"
touch "$directory/serving"
refuse 'All installation containers must be stopped' split_bridge_action split-bridge-evidence
unlink "$directory/serving"
exact=$(jq -c --arg sha "$archive_sha" '.splitCutover.rehearsalArchiveSHA256=$sha' <<< "$input")
touch "$directory/compose-failed"
input=$exact refuse 'Could not verify that installation containers are stopped' split_bridge_action split-bridge-evidence
unlink "$directory/compose-failed"
printf changed > "$directory/data/.fixture-digest"
input=$exact refuse 'Bridge files changed after capture' split_bridge_action split-bridge-evidence
jq -e '.split.qualifiedArchiveSHA256==null' "$transaction" >/dev/null
printf '%s' "$digest" > "$directory/data/.fixture-digest"
qualified=$(input=$exact split_bridge_action split-bridge-evidence)
jq -e --arg sha "$archive_sha" '.stage=="bridge-held" and .archiveSHA256==$sha and .qualified==true' <<< "$qualified" >/dev/null
jq -e --arg sha "$archive_sha" '.split.qualifiedArchiveSHA256==$sha' "$transaction" >/dev/null
[[ $(input=$exact split_bridge_action split-bridge-evidence) == "$qualified" ]]
printf changed > "$directory/data/.fixture-digest"
refuse 'Bridge files changed after capture' split_bridge_action split-bridge-resume
jq '.phase="recovery-required"' "$transaction" | atomic_json "$transaction"
refuse 'Bridge files changed after capture' split_bridge_action split-bridge-resume
jq '.phase="split-resuming"' "$transaction" | atomic_json "$transaction"
split_bridge_action split-bridge-resume
jq '.phase="complete"' "$transaction" | atomic_json "$transaction"
(split_bridge_action split-bridge-resume) | jq -e '.stage=="bridge-resumed"' >/dev/null
printf '%s\n' 'Passed: bridge binding, stable hold, exact stopped archive qualification, and recoverable resume.'

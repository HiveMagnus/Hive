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
digest() { sha256sum -- "$1" | cut -d ' ' -f1; }
tree_digest() { cat "$1/.fixture-digest"; }
tree_digest_matches() { [[ $(tree_digest "$1") == "$2" ]]; }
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
mkdir -p "$directory/payload/"{config,data}
printf '%s' "$archive_sha" > "$directory/payload/config/.fixture-digest"
printf '%s' "$archive_sha" > "$directory/payload/data/.fixture-digest"
printf '%s\n' '{"services":{"hive-registry":{}}}' > "$directory/payload/compose.json"
printf '%s\n' '{"hive-registry":"fixture-v2"}' > "$directory/payload/data-formats.json"
tar -czf "$directory/payload.tar.gz" -C "$directory/payload" config data compose.json data-formats.json
plans=$(jq -nc --arg ops "$source_plan" --arg agents "$digest" '{ops:{planDigest:$ops},agents:{planDigest:$agents}}')
plan=$(printf '%s\n' "$plans" | sha256sum | cut -d ' ' -f1)
jq --arg plan "$plan" '.plan=$plan' "$transaction" | atomic_json "$transaction"
promotion=$(jq -c --argjson plans "$plans" --arg digest "$(digest "$directory/payload.tar.gz")" \
  --arg compose "$(digest "$directory/payload/compose.json")" --arg sha "$archive_sha" --arg plan "$source_plan" '
    .splitCutover |= (. + {$plans,promotion:{schema:1,kind:"ops",sourceBridge,
      planDigest:$plan,archiveSHA256:$sha,storesSHA256:$digest,composeSHA256:$compose}})
  ' <<< "$exact")
bad_promotion=$(jq -c '.splitCutover.promotion.storesSHA256=("a"*64)' <<< "$promotion")
input=$bad_promotion refuse 'restored promotion payload checksum differs' split_bridge_action split-bridge-stage-ops < "$directory/payload.tar.gz"
[[ ! -e "$directory/split-ops.$archive" ]]
staged=$(input=$promotion split_bridge_action split-bridge-stage-ops < "$directory/payload.tar.gz")
jq -e --arg plan "$source_plan" '.stage=="ops-payload-staged" and .planDigest==$plan' <<< "$staged" >/dev/null
[[ $(input=$promotion split_bridge_action split-bridge-stage-ops < "$directory/payload.tar.gz") == "$staged" ]]
printf changed > "$directory/split-ops.$archive/config/.fixture-digest"
input=$promotion refuse 'different staged promotion payload' split_bridge_action split-bridge-stage-ops < "$directory/payload.tar.gz"
printf '%s' "$archive_sha" > "$directory/split-ops.$archive/config/.fixture-digest"
printf '%s\n' '{"hive-registry":"fixture-v1"}' > "$directory/data-formats.json"
tar -czf "$backup/state.tar.gz" -C "$directory" data-formats.json
refuse 'directory switch requires the exact held archive' split_bridge_action split-bridge-switch-ops-files
retained="$directory/bridge-before-ops.$archive"
mkdir -m 700 "$retained"
jq '.phase="ops-switching"' "$transaction" | atomic_json "$transaction"
mv -T -- "$directory/data" "$retained/data"
switched=$(input=$promotion split_bridge_action split-bridge-switch-ops-files)
jq -e '.stage=="ops-files-ready"' <<< "$switched" >/dev/null
[[ $(input=$promotion split_bridge_action split-bridge-switch-ops-files) == "$switched" ]]
[[ $(tree_digest "$directory/data") == "$archive_sha" && $(tree_digest "$retained/data") == "$digest" ]]
jq -e '."hive-registry"=="fixture-v2"' "$directory/data-formats.json" >/dev/null
printf changed > "$directory/data/.fixture-digest"
refuse 'Ops files changed during promotion' split_bridge_action split-bridge-resume
printf '%s' "$archive_sha" > "$directory/data/.fixture-digest"
split_bridge_action split-bridge-resume
[[ $(tree_digest "$directory/data") == "$digest" && $(tree_digest "$directory/config") == "$source_plan" ]]
jq -e '."hive-registry"=="fixture-v1"' "$directory/data-formats.json" >/dev/null
printf changed > "$directory/data/.fixture-digest"
refuse 'Bridge files changed after capture' split_bridge_action split-bridge-resume
jq '.phase="recovery-required"' "$transaction" | atomic_json "$transaction"
refuse 'Bridge files changed after capture' split_bridge_action split-bridge-resume
jq '.phase="split-resuming"' "$transaction" | atomic_json "$transaction"
split_bridge_action split-bridge-resume
jq '.phase="complete"' "$transaction" | atomic_json "$transaction"
(split_bridge_action split-bridge-resume) | jq -e '.stage=="bridge-resumed"' >/dev/null
(
  split_bridge_verify_live_agents() { :; }
  native_backup_finish() { :; }
  compose() {
    case "$1" in
      restart) [[ ! -e "$directory/interrupted-ingress" ]];;
      up) [[ "${*: -1}" == ingress ]];;
      *) exit 1;;
    esac
  }
  fixture_ingress="$directory/config/ingress"
  files="$fixture_ingress/split-compat"
  mkdir -p "$files"
  printf '%s\n' 'fixture route' > "$files/legacy-agents.caddy"
  printf '%s\n' 'fixture authority' > "$files/agent-ca.pem"
  jq --arg config "$fixture_ingress" '.services.ingress.volumes=[{target:"/config",source:$config}]' \
    "$directory/compose.json" | atomic_json "$directory/compose.json"
  jq --arg route "$(digest "$files/legacy-agents.caddy")" --arg ca "$(digest "$files/agent-ca.pem")" '
    .phase="agents-live" | .split.compatibilityStarted=true |
    .split.compatibilitySHA256={"legacy-agents.caddy":$route,"agent-ca.pem":$ca}
  ' "$transaction" | atomic_json "$transaction"
  printf changed > "$files/legacy-agents.caddy"
  refuse 'recorded split compatibility files differ' split_bridge_compatibility finish
  [[ -f "$files/legacy-agents.caddy" && -f "$files/agent-ca.pem" ]]
  printf '%s\n' 'fixture route' > "$files/legacy-agents.caddy"
  touch "$directory/interrupted-ingress"
  if split_bridge_compatibility finish; then die 'Expected the first restart to fail'; fi
  unlink "$directory/interrupted-ingress"
  split_bridge_compatibility finish | jq -e '.stage=="split-complete"' >/dev/null
  [[ ! -e "$files" ]]
  split_bridge_action split-bridge-finish | jq -e '.stage=="split-complete"' >/dev/null
)
if locale -a | grep -iqEx 'en_US\.(utf8|utf-8)'; then
  (
    source <(sed -n '/^tree_lines() {/,/^recovery_image=/ { /^recovery_image=/!p; }' "$(dirname -- "${BASH_SOURCE[0]}")/host-runtime.sh")
    root="$directory/collations"
    mkdir -p "$root/retained" "$root/active"
    for path in Z-record a-record a_b a-b 'a  b'; do
      printf 'bridge %s\n' "$path" > "$root/retained/$path"
      printf 'promoted %s\n' "$path" > "$root/active/$path"
    done
    bridge_sha=$(LC_ALL=en_US.UTF-8 tree_digest "$root/retained")
    promoted_sha=$(LC_ALL=C.UTF-8 tree_digest "$root/active")
    [[ "$(LC_ALL=C.UTF-8 tree_digest "$root/retained")" != "$bridge_sha" ]] || die 'The fixture does not distinguish file collation'
    LC_ALL=en_US.UTF-8 split_bridge_layout_matches "$root/active" "$promoted_sha"
    printf 'changed\n' > "$root/retained/Z-record"
    LC_ALL=C.UTF-8 refuse 'The retained bridge files differ' \
      split_bridge_restore_layout "$root/retained" "$root/active" "$root/staged" "$bridge_sha" "$promoted_sha"
    [[ -d "$root/retained" && -d "$root/active" && ! -e "$root/staged" ]]
    printf 'bridge Z-record\n' > "$root/retained/Z-record"
    mv -T "$root/retained/a-record" "$root/retained/A-record"
    LC_ALL=C.UTF-8 refuse 'The retained bridge files differ' \
      split_bridge_restore_layout "$root/retained" "$root/active" "$root/staged" "$bridge_sha" "$promoted_sha"
    [[ -d "$root/retained" && -d "$root/active" && ! -e "$root/staged" ]]
    mv -T "$root/retained/A-record" "$root/retained/a-record"
    LC_ALL=C.UTF-8 split_bridge_restore_layout "$root/retained" "$root/active" "$root/staged" "$bridge_sha" "$promoted_sha"
    [[ ! -e "$root/retained" && "$(LC_ALL=en_US.UTF-8 tree_digest "$root/active")" == "$bridge_sha" &&
       "$(LC_ALL=C.UTF-8 tree_digest "$root/staged")" == "$promoted_sha" ]]
  )
fi
printf '%s\n' 'Passed: exact bridge qualification, recoverable Ops switching, and repeatable compatibility retirement.'

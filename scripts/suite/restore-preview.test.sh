#!/usr/bin/env bash
# Restore approval is built from held state, never an implicit acknowledgement.
set -Eeuo pipefail
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
temporary=$(mktemp -d)
trap 'rm -rf -- "$temporary"' EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
directory="$temporary/install"
mkdir -p "$directory"/{data,config,releases,backups/example,rehearsals/example} "$temporary/bin"
printf 'original suite state\n' > "$directory/data/state"
printf '{"services":{}}\n' > "$directory/compose.json"
printf '{"installation":"example","host":"control","uuid":"fixture-uuid"}\n' > "$directory/installation.json"
printf '{"version":"0.1.0"}\n' > "$directory/receipt.json"
plan=$(printf '%064d' 1)
jq -nc --arg plan "$plan" '{schema:1,plan:$plan,operation:"restore",phase:"quiesced"}' > "$directory/transaction.json"
cat > "$temporary/bin/docker" <<'DOCKER'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_CALLS"
[[ "${STUB_RUNNING:-false}" != true ]] || printf 'fixture-running-container\n'
DOCKER
chmod 700 "$temporary/bin/docker"
export PATH="$temporary/bin:$PATH" STUB_CALLS="$temporary/calls"
source <(sed -n '/^tree_lines() {/,/^tree_digest()/p' "$ROOT/scripts/suite/host-runtime.sh")
archive() {
  local members=(data config releases compose.json receipt.json installation.json)
  [[ ! -d "$directory/native-profiles" ]] || members+=(native-profiles)
  tar -czf "$directory/backups/example/state.tar.gz" -C "$directory" -- "${members[@]}"
  local sha; sha=$(sha256sum "$directory/backups/example/state.tar.gz" | cut -d ' ' -f1)
  jq -nc --arg sha "$sha" '{schema:1,uuid:"fixture-uuid",installation:"example",host:"control",verified:true,sha256:$sha}' > "$directory/backups/example/receipt.json"
  jq -nc --arg sha "$sha" '{result:"passed",isolated:true,archiveSHA256:$sha}' > "$directory/rehearsals/example/result.json"
}
script=$(cat <<'NATIVE'
native_backup_discover() {
  [[ "${STUB_DISCOVERY_FAIL:-false}" != true ]] || return 1
  jq -nc --argjson present "${STUB_HAS_NATIVE:-false}" '{present:$present}'
}
native_backup_verify() {
  printf 'native-verify\n' >> "$STUB_CALLS"
  [[ $(cat "$1/bundle/state") == 'fixture profile state' ]] || return 1
  printf '{"verified":true,"manifestSHA256":"%064d","profiles":1}\n' 2
}
native_backup_reconciliation() {
  printf 'native-reconciliation\n' >> "$STUB_CALLS"
  jq -nc --arg manifest "$1" --arg current "$(printf '%064d' 3)" '{archiveManifestSHA256:$manifest,currentInventorySHA256:$current}'
}
NATIVE
)
script+=$'\n'
for file in ownership-host.sh integrity-host.sh adapters-host.sh restore-recovery-host.sh host-runtime.sh; do script+=$(cat "$ROOT/scripts/suite/$file")$'\n'; done
run() {
  : > "$STUB_CALLS"
  jq -nc --arg directory "$directory" --arg plan "$plan" --arg action "$1" --arg kind "${kind:-ops}" --arg profile "${profile:-}" \
    '{directory:$directory,installation:"example",host:"control",plan:$plan,kind:$kind,digest:$plan,action:$action,operation:"restore",version:"0.1.0",archive:"example",agents:(if $profile=="" then [] else [{profileDirectory:$profile}] end),inference:[]}' |
    bash <(printf '%s\n' "$script") > "$temporary/result" 2> "$temporary/error"
}
archive
before=$(tree_digest "$directory/data")
run restore-preview-check || fail 'An old rehearsed archive failed preview validation'
run restore-preview || { cat "$temporary/error" >&2; fail 'An old archive could not produce a held-state template'; }
jq -e --arg data "$before" '.hosts.control | .currentDataSHA256==$data and .subsequentWritesReconciled==false and .installationUUID=="fixture-uuid" and (has("nativeProfiles")|not)' "$temporary/result" >/dev/null || fail 'Preview approved writes or omitted exact current data'
[[ $(tree_digest "$directory/data") == "$before" ]] || fail 'Preview replaced live data'
! grep -Eq '(^|[[:space:]])(up|start|restart)([[:space:]]|$)' "$STUB_CALLS" || fail 'Preview activated services'
if STUB_HAS_NATIVE=true run restore-preview-check; then fail 'A suite-only archive could orphan current native profiles'; fi
grep -q 'predates native profile capture' "$temporary/error" || fail 'Missing historical native coverage was not explained'
if STUB_DISCOVERY_FAIL=true run restore-preview-check; then fail 'Unknown current native coverage was treated as empty'; fi
[[ $(tree_digest "$directory/data") == "$before" ]] || fail 'A refused old archive changed current data'

mkdir -p "$directory/native-profiles/bundle"
printf 'fixture profile state\n' > "$directory/native-profiles/bundle/state"
archive
run restore-preview-check || { cat "$temporary/error"; fail 'Native bundle verification was omitted or failed'; }
grep -qx native-verify "$STUB_CALLS" || fail 'Native bundle was not checked before restore preparation'
run restore-preview || fail 'Native preview failed'
jq -e '.hosts.control.nativeProfiles | .archiveManifestSHA256==("0"*63+"2") and .currentInventorySHA256==("0"*63+"3")' "$temporary/result" >/dev/null || fail 'Native approval does not bind the exact bundle and held inventory'
[[ $(tree_digest "$directory/data") == "$before" ]] || fail 'Native preview replaced suite data'

printf 'corrupted profile state\n' > "$directory/native-profiles/bundle/state"
archive
if run restore-preview-check; then fail 'A correctly outer-checksummed but corrupt native bundle was accepted'; fi
grep -q 'Native profile archive verification failed' "$temporary/error" || fail 'Native verification refusal was hidden'
[[ $(tree_digest "$directory/data") == "$before" ]] || fail 'Corrupt native bundle changed suite data'
if STUB_RUNNING=true run restore-preview; then fail 'Preview accepted a running suite'; fi
grep -q 'All installation containers must be stopped' "$temporary/error" || fail 'Preview did not require held services'

# A held upgrade (its transaction still open) is restored from its pre-upgrade archive. The preview
# (--prepare-reconciliation) can prepare over the held transaction without an approval, since it
# only holds services and prints the template; the restore itself still needs the approval.
rm -rf "$directory/native-profiles"; archive
held=$(printf '%064d' 9)
jq -nc --arg plan "$held" '{schema:1,plan:$plan,operation:"upgrade",phase:"migration-started"}' > "$directory/transaction.json"
prepare() { # PREVIEW
  : > "$STUB_CALLS"
  jq -nc --arg directory "$directory" --arg plan "$plan" --argjson preview "$1" \
    '{directory:$directory,installation:"example",host:"control",plan:$plan,action:"prepare",operation:"restore",prepareReconciliation:$preview,version:"0.1.0",archive:"example",agents:[],inference:[]}' |
    bash <(printf '%s\n' "$script") > "$temporary/result" 2> "$temporary/error"
}
if prepare false; then fail 'A restore over a held upgrade was prepared without its approval'; fi
grep -q 'Restore requires installation-bound write reconciliation' "$temporary/error" || { cat "$temporary/error" >&2; fail 'The missing approval was not named'; }
jq -e --arg plan "$held" '.plan==$plan and .phase=="migration-started"' "$directory/transaction.json" >/dev/null || fail 'The refused restore changed the held transaction'
prepare true || { cat "$temporary/error" >&2; fail 'The restore preview could not prepare over a held upgrade'; }
jq -e --arg plan "$plan" '.plan==$plan and .operation=="restore" and .phase=="prepared"' "$directory/transaction.json" >/dev/null || fail 'The preview did not take over the held transaction'
ls "$directory"/recovery-transaction.*.json >/dev/null 2>&1 && jq -e --arg plan "$held" '.plan==$plan and .operation=="upgrade"' "$directory"/recovery-transaction.*.json >/dev/null || fail 'The held upgrade transaction was not retained'
[[ $(tree_digest "$directory/data") == "$before" ]] || fail 'The preview preparation replaced data'
jq -nc --arg plan "$plan" '{schema:1,plan:$plan,operation:"restore",phase:"quiesced"}' > "$directory/transaction.json"
run restore-preview || { cat "$temporary/error" >&2; fail 'The held restore produced no template'; }
jq -e '.hosts.control.subsequentWritesReconciled==false' "$temporary/result" >/dev/null || fail 'The held restore template approved writes'
printf 'Passed: restore preview verifies native bundles before preparation, binds held inventories, never approves writes or replaces data, refuses running services, and prepares its preview over a held upgrade.\n'

# A linked host checks the outbox before stopping services, then binds the
# approval to the held link and native inventory. Only data is replaced.
kind=agents
link=$directory/config/agent-link
counter=$link/outbox/counter.json
marker=$directory/config/.memory-identity-renames.json
review=$directory/reconciliation.$plan.json
mkdir -p "$link/outbox" "$directory/native-profiles/bundle"
chmod 700 "$link" "$link/outbox"
touch "$link/.registry.lock"
printf 'fixture profile state' > "$directory/native-profiles/bundle/state"
printf '{"epoch":2,"revision":3}' > "$counter"
chmod 600 "$counter"
jq -nc --arg plan "$plan" '{digest:$plan,plan:$plan,version:"0.1.0"}' > "$directory/receipt.json"
linked_archive() {
  archive
  local receipt=$directory/backups/example/receipt.json
  jq --arg data "$(tree_digest "$directory/data")" --arg config "$(tree_digest "$directory/config")" \
    '.dataSHA256=$data|.configSHA256=$config' "$receipt" > "$receipt.new"
  mv "$receipt.new" "$receipt"
}
refuse_link() {
  if run "${2:-restore-preview-check}"; then fail "Unexpected acceptance of $1"; fi
  grep -Fq "$1" "$temporary/error" || { cat "$temporary/error" >&2; fail "Missing refusal: $1"; }
}
touch "$link/outbox/desired.json"
linked_archive
rm "$link/outbox/desired.json"
refuse_link 'Pending Agent outbox'
linked_archive
touch "$link/outbox/4-sync.json"
refuse_link 'Pending Agent outbox'
rm "$link/outbox/4-sync.json"
for invalid in '{"epoch":3,"revision":4}' '{"epoch":2,"revision":2}'; do
  printf '%s' "$invalid" > "$counter"
  refuse_link 'epoch differs'
done
printf '{"epoch":2,"revision":-1}' > "$counter"
refuse_link 'Invalid Agent outbox'
printf '{"epoch":2,"revision":6}' > "$counter"
printf '{}' > "$marker"
refuse_link 'Unexpected Agent identity migration'
printf '{"schema":1,"renames":{"hive-router":"emberpath"}}' > "$marker"
touch "$directory/config/unreviewed"
refuse_link 'configuration changed'
rm "$directory/config/unreviewed"
ln -s "$counter" "$directory/config/link"
refuse_link 'link or special file'
rm "$directory/config/link"
printf 'intervening test data' > "$directory/data/state"
run restore-preview-check || { cat "$temporary/error" >&2; fail 'Linked preflight failed'; }
run restore-preview || { cat "$temporary/error" >&2; fail 'Held linked review failed'; }
jq -e '.hosts.control | .nativeProfiles!=null and .subsequentWritesReconciled==false and
  (.linkedAgent | .archivedRevision==3 and .retainedRevision==6 and .epoch==2 and .pendingWrites==0 and .retainedMigrationReceipt)' "$temporary/result" >/dev/null
cp "$temporary/result" "$temporary/template"
jq '.hosts.control.subsequentWritesReconciled=true|del(.hosts.control.linkedAgent)' "$temporary/template" > "$review"
refuse_link 'approval is missing' restore-check
jq '.hosts.control.subsequentWritesReconciled=true' "$temporary/template" > "$review"
printf '{"epoch":2,"revision":7}' > "$counter"
refuse_link 'review the held Agent link' restore-check
run restore-preview
jq '.hosts.control.subsequentWritesReconciled=true' "$temporary/result" > "$review"
run restore-check || { cat "$temporary/error" >&2; fail 'Valid Agent approval was refused'; }
touch "$directory/pre-restore-$plan.receipt.json"
refuse_link 'Retained restore evidence' restore
[[ $(cat "$directory/data/state") == 'intervening test data' && ! -e "$directory/restore.$plan" ]] || fail 'Late collision reached promotion'
rm "$directory/pre-restore-$plan.receipt.json"
touch "$link/outbox/desired.json"
refuse_link 'Pending Agent outbox' restore
rm "$link/outbox/desired.json"
run restore || { cat "$temporary/error" >&2; fail 'Linked Agent restore failed'; }
[[ $(cat "$counter") == '{"epoch":2,"revision":7}' && -f "$marker" && $(cat "$directory/data/state") == 'original suite state' ]] ||
  fail 'Linked recovery lost the high-water mark or failed to restore data'
echo 'Passed: linked recovery preserves the held outbox counter and migration receipt and rejects configuration drift.'

# A completed restore can have the same plan as the next restore. Never
# confuse retained originals with permission to overwrite or discard them.
run resume-current || { cat "$temporary/error" >&2; fail 'Could not complete the first restore'; }
transaction=$(sha256sum "$directory/transaction.json")
jq -e '.phase=="complete"' "$directory/transaction.json" >/dev/null
refuse_link 'Retained restore evidence' restore-preview-check
refuse_link 'Retained restore evidence' restore-destinations
refuse_link 'Retained restore evidence' restore-check
[[ ! -s "$STUB_CALLS" && $(sha256sum "$directory/transaction.json") == "$transaction" ]] ||
  fail 'A repeated restore reached services or touched its transaction'
[[ $(cat "$directory/pre-restore-data.$plan/state") == 'intervening test data' ]] || fail 'A retained original changed'
mkdir -m 700 "$temporary/retained"
mv "$directory/restore.$plan" "$directory"/pre-restore-* "$temporary/retained/"
for artifact in "pre-restore-data.$plan" "pre-restore-agents.$plan" "pre-restore-$plan.compose.json" \
                "pre-restore-$plan.receipt.json" "pre-restore-$plan.data-formats.json"; do
  printf 'retained fixture' > "$directory/$artifact"
  refuse_link 'Retained restore evidence' restore-preview-check
  [[ $(cat "$directory/$artifact") == 'retained fixture' ]] || fail 'Preflight overwrote retained evidence'
  rm "$directory/$artifact"
done
for suffix in restore pre-restore; do
  mkdir "$temporary/profile.$suffix-$plan"
  profile="$temporary/profile" refuse_link 'Retained restore evidence' restore-destinations
done
ln -s "$temporary/nonexistent" "$directory/restore.$plan"
refuse_link 'Retained restore evidence' restore-preview-check
unlink "$directory/restore.$plan"
run restore-preview-check || { cat "$temporary/error" >&2; fail 'Moving prior evidence did not unblock review'; }
echo 'Passed: a repeated restore refuses retained evidence before stopping writers.'

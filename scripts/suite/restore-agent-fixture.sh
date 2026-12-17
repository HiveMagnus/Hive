#!/usr/bin/env bash
# Called only by the disposable Agent upgrade round trip, after a successful
# rehearsal and review. Never use a live installation as this test's output.
# Only for original controllers without linked restore review (before 4.0.15):
# later controllers take the Registry lock themselves and refuse while it is held.
set -Eeuo pipefail
umask 077
output=$1 config=$2 archive=$3 from=$4
directory=$(jq -er '.hosts.control.directory' "$config")
[[ "$directory.json" == "$config" && "$(dirname "$config")" == "$output" ]]
[[ "$archive" =~ ^pre-upgrade-[0-9]{14}-[a-f0-9]{8}$ ]]
state=$directory/config/agent-link
exec 9>"$state/.registry.lock"
flock -w 90 -x 9
counter=$state/outbox/counter.json
test "$(ls -A "$state/outbox")" = counter.json
[[ -f "$counter" && ! -L "$counter" && ! -e "$counter.pending" && ! -L "$counter.pending" ]]
file="$directory/backups/$archive/state.tar.gz"
# A sync advances the outbox even without product writes. Preserve that high
# water mark across the original controller's exact configuration check.
tar -xOzf "$file" config/agent-link/outbox/counter.json > "$output/counter.before"
jq -e --slurpfile before "$output/counter.before" '
  keys==["epoch","revision"] and .epoch==$before[0].epoch and .revision>=$before[0].revision
' "$counter" >/dev/null
cp -p "$counter" "$output/counter.after"
# The first upgrade can record the completed legacy memory identity rename.
# Retain the receipt separately only when the fresh archive predates it.
renames=$directory/config/.memory-identity-renames.json
tar -tzf "$file" > "$output/archive-members"
if [[ -f "$renames" ]] && ! grep -Fxq config/.memory-identity-renames.json "$output/archive-members"; then
  [[ ! -L "$renames" ]]
  jq -e '.=={schema:1,renames:{"hive-router":"emberpath"}}' "$renames" >/dev/null
  mv "$renames" "$output/renames.after"
fi
restore_counter() {
  cp -p "$output/counter.after" "$counter.pending"
  mv -T "$counter.pending" "$counter"
}
trap restore_counter EXIT
cp "$output/counter.before" "$counter.pending"
mv -T "$counter.pending" "$counter"
# Any other drift, including changed secrets, still fails the release's
# verification. Only the pre-upgrade signed controller performs the restore.
HIVE_SETUP_LOCAL=no "$output/previous/controller/hive.sh" restore --archive "$archive" --release "$from" \
  --config "$config" --non-interactive --yes --reconciliation "$output/restore-review.json"

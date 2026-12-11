#!/usr/bin/env bash
set +x +v
set -Eeuo pipefail
umask 077
read -r input
directory=$(jq -er .directory <<< "$input")
die() { printf 'Hive Ops Agent servers: %s\n' "$*" >&2; exit 1; }
[[ "$directory" == "$(realpath -m -- "$directory")" && -f "$directory/compose.json" && ! -L "$directory/compose.json" ]] ||
  die 'An active Ops installation is required'
jq -e '.kind=="ops" and .placements.oathweave!=null and .placements["hive-registry"]!=null' <<< "$input" >/dev/null ||
  die 'Oathweave and the Registry must be on this Ops host'
[[ ! -L "$directory/controller.lock" ]] || die 'Unsafe controller lock'
exec 9>"$directory/controller.lock"
flock -n 9 || die 'Another controller holds this host'
compose=(docker compose -f "$directory/compose.json" exec -T)
ops_result=$(jq -c '.secret | del(.client)' <<< "$input" | "${compose[@]}" oathweave node --input-type=module --eval "$(jq -er .secret.client <<< "$input" | base64 --decode)") ||
  die 'Oathweave did not confirm the requested action'
jq -e '.records | type=="array"' <<< "$ops_result" >/dev/null || die 'Oathweave returned an incomplete record list'
while IFS= read -r record; do
  id=$(jq -er '.id | select(test("^[a-z][a-z0-9-]{0,47}$"))' <<< "$record") || die 'Oathweave returned an invalid record ID'
  current=$("${compose[@]}" hive-registry node /app/dist/cli.js request GET "/v1/agent-servers/$id/installation" write 2>/dev/null || printf 'null')
  jq -c --argjson current "$current" '
    .record | if $current.origin==.origin and $current.link.status!="left" then . + {backupKey:$current.link.backupKey} else . end
  ' <<< "$record" | "${compose[@]}" hive-registry node /app/dist/cli.js request PUT "/v1/agent-servers/$id" write >/dev/null ||
    die 'Ops changed or confirmed the link; run agent-servers reconcile to finish updating the Registry'
done < <(jq -c '.records[]' <<< "$ops_result")
jq -ec '.output' <<< "$ops_result"

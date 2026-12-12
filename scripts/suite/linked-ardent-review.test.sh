#!/usr/bin/env bash
set -euo pipefail
HIVE_ROOT=$(cd "$(dirname "$0")/../.." && pwd)
source "$HIVE_ROOT/scripts/suite/magnus-agent.sh"
temp=$(mktemp -d)
trap 'rm -rf -- "$temp"' EXIT
HIVE_CONFIG=$temp/ops.json
echo '{"origin":"https://ops.example.com","components":{"magnus":{}}}' > "$HIVE_CONFIG"
HIVE_AGENT_TARGET=operator@agent.example.com HIVE_AGENT_HOST=fleet-agent HIVE_MAGNUS_HOST=control
hive_die() { echo "$*" >&2; exit 1; }
hive_magnus_agent_confirm() { [[ $approval == yes ]]; }
hive_magnus_agent_action() {
  [[ "$HIVE_HOST_REMOTE_SUDO" == true ]] || exit 1
  echo "$1:$2" >> "$temp/requests"
  if [[ $1 == fleet-agent ]]; then
    jq -e 'keys==["configurationDirectory","nodeId","opsOrigin","serverId"]' <<< "$3" >/dev/null || exit 1
    jq -c --arg server "$server_reply" '{linked:{nodeId,serverId:$server,opsOrigin},reviewScript:"bad",compose:"bad",mode:"apply"}' <<< "$3"
  else
    jq -e '.compose=="/ops/compose.json" and .reviewScript!="bad"' <<< "$3" >/dev/null || exit 1
    if jq -e '.mode=="inspect"' <<< "$3" >/dev/null; then
      jq -nc '{state:"review",reviewSHA256:("a"*64)}'
    else
      jq -e '.mode=="apply" and .reviewSHA256==("a"*64)' <<< "$3" >/dev/null || exit 1
      echo '{"state":"active"}'
    fi
  fi
}
run_review() ( hive_linked_ardent_review node agents /opt/agents /ops >/dev/null )
approval=no server_reply=agents
if run_review 2>"$temp/error"; then exit 1; fi
grep -q 'Review declined' "$temp/error"
[[ $(wc -l < "$temp/requests") == 2 ]]
approval=yes server_reply=other
if run_review 2>"$temp/error"; then exit 1; fi
grep -q 'does not match' "$temp/error"
[[ $(wc -l < "$temp/requests") == 3 ]]
server_reply=agents
run_review
[[ $(wc -l < "$temp/requests") == 7 ]]
echo 'Passed linked review isolation, refusal, binding and repeated owner inspection.'
